const std = @import("std");
const builtin = @import("builtin");
const recovery = @import("../../recovery/recovery.zig");
const types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const close_latch = @import("../../shared/close_latch.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const runtime_deps = @import("deps.zig");

pub const Failure = recovery.Failure;
pub const Send = recovery.Send;
pub const max_cause_text_bytes = recovery.max_cause_text_bytes;

const tick_ms: u64 = 1_000;
const wait_tick_ms: u64 = 100;
const cancel_poll_ms: u64 = 25;
const sign_in_check_ms: u64 = 1_000;
const ticker_interval_ns: i96 = if (builtin.is_test) 5 * std.time.ns_per_ms else tick_ms * std.time.ns_per_ms;
const test_epoch_ms: u64 = 1_000_000;

pub fn failureKind(cause: types.ModelRecoveryCause) ?Failure.Kind {
    return switch (cause) {
        .connectivity_lost => .offline,
        .network_interrupted, .response_interrupted, .provider_stream_timeout => .dropped,
        .provider_unavailable => .server,
        .rate_limited => .rate_limited,
        .authentication, .request_limit_reached, .compaction_prepared => null,
    };
}

const max_unreadable_replies = 3;

const max_unnamed_os_errors = 3;

const SignInRenewed = struct {
    ctx: *anyopaque,
    check: *const fn (ctx: *anyopaque) bool,
};

pub const FailureNoted = struct {
    ctx: *anyopaque,
    noted: *const fn (ctx: *anyopaque, retries_on_its_own: bool) void,
};

pub const RequestRecovery = struct {
    deps: *const runtime_deps.AgentRuntimeDeps,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    continue_flag: ?*std.atomic.Value(bool) = null,
    retry_budget_ms: ?u64 = null,
    sign_in_closed_flag: ?*std.atomic.Value(bool) = null,
    sign_in_renewed: ?SignInRenewed = null,
    failure_noted: ?FailureNoted = null,
    ticker_enabled: bool = !builtin.is_test,
    unreadable_replies: u8 = 0,
    unnamed_os_errors: u8 = 0,
    registry_node: std.DoublyLinkedList.Node = .{},
    registered: bool = false,
    stopped_by_crash_loop: bool = false,

    mutex: std.Io.Mutex = .init,
    state: recovery.State = .{},
    attempts: u16 = 0,
    latest_try: u16 = 0,
    send: Send = .{},
    recovery_shown: bool = false,
    responded: bool = false,
    host_showing: bool = false,
    own_resend: ?types.OwnResend = null,
    last_failure: ?Failure.Kind = null,
    saved: ?struct { kind: types.RouteRecoveryStatus.Kind, attempt: usize } = null,
    ticker: ?std.Thread = null,
    ticker_stop: bool = false,
    ticker_wake: std.Io.Condition = .init,
    inner_pulse: ?agent_stream_provider.CooperativePulse = null,
    record: ?recovery.Record = null,
    record_own_resend: ?types.OwnResend = null,
    record_written: bool = false,
    record_live: bool = false,
    closed: bool = false,
    before_yield: ?BeforeYield = null,
    budget_exhausted: bool = false,
    next_beat_ms: u64 = 0,
    virtual_now_ms: std.atomic.Value(u64) = .init(test_epoch_ms),

    pub fn init(
        deps: *const runtime_deps.AgentRuntimeDeps,
        cancel_flag: *std.atomic.Value(bool),
        trace_ctx: debug_trace.TraceContext,
    ) RequestRecovery {
        return .{ .deps = deps, .cancel_flag = cancel_flag, .trace_ctx = trace_ctx };
    }

    pub fn deinit(self: *RequestRecovery) void {
        unregister(self);
        self.endSend();
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.clearShownLocked();
    }

    pub const Resume = types.RecoveryResume;

    const BeforeYield = struct { state: recovery.State, record: ?recovery.Record, record_own_resend: ?types.OwnResend };

    pub fn start(self: *RequestRecovery, fast: bool, resumed: ?Resume) !?Send {
        if (self.deps.begin_route_recovery_request) |begin| begin(self.deps.ctx);
        if (self.deps.save_recovery_record != null) register(self);
        if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=user_continue origin=start reason=nothing_waits_for_it", .{});
        };
        if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=sign_in_closed origin=start reason=nothing_waits_for_it", .{});
        };
        const from = resumed orelse Resume{};
        return self.event(.{ .start = .{
            .fast = fast,
            .resume_from = from.record,
            .crashes = from.crashes,
            .continues = from.continues,
            .retry_budget_ms = self.retry_budget_ms,
        } });
    }

    pub fn stoppedByCrashLoop(self: *const RequestRecovery) bool {
        return self.stopped_by_crash_loop;
    }

    pub fn sendRecord(self: *RequestRecovery) types.RecoveryRecordWrite {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed or self.deps.save_recovery_record == null or self.record_written) return .keep;
        const record = self.record orelse return .keep;
        self.record_written = true;
        self.record_live = true;
        return .{ .save = .{ .record = record, .own_resend = self.record_own_resend } };
    }

    pub fn responseRecord(self: *RequestRecovery, complete: bool) types.RecoveryRecordWrite {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!complete or self.closed or !self.record_live) return .keep;
        self.record_live = false;
        return .clear;
    }

    pub fn flushRecord(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.writeRecordLocked();
    }

    pub fn closeActive() usize {
        const io = io_mod.getIo();
        close_latch.close();
        if (!io_mod.lockWithin(&registry_mutex, io_mod.close_wait_ms)) {
            debug_trace.logf("recovery", "closing skipped every request reason=registry_busy", .{});
            return 0;
        }
        defer registry_mutex.unlock(io);
        var written: usize = 0;
        var node = registry.first;
        while (node) |current| : (node = current.next) {
            const request: *RequestRecovery = @fieldParentPtr("registry_node", current);
            if (request.close()) written += 1;
        }
        return written;
    }

    fn lockForReopen(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        while (true) {
            if (builtin.is_test) _ = reopen_locks_for_test.fetchAdd(1, .seq_cst);
            self.mutex.lockUncancelable(io);
            if (!close_latch.isClosing()) return;
            self.mutex.unlock(io);
            close_latch.holdWhileClosing("request_reopen");
        }
    }

    pub fn resetClosingForTest() void {
        if (comptime !builtin.is_test) @compileError("resetClosingForTest is test-only");
        close_latch.resetForTest();
        reopen_locks_for_test.store(0, .seq_cst);
    }

    fn reopenLocksForTest() u32 {
        if (comptime !builtin.is_test) @compileError("reopenLocksForTest is test-only");
        return reopen_locks_for_test.load(.seq_cst);
    }

    pub fn heldTurnsForTest() u32 {
        if (comptime !builtin.is_test) @compileError("heldTurnsForTest is test-only");
        return close_latch.heldForTest();
    }

    fn close(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, io_mod.close_wait_ms)) {
            debug_trace.eventf("recovery", "closing_skipped", self.trace_ctx, "reason=request_busy", .{});
            return false;
        }
        defer self.mutex.unlock(io);
        if (self.closed) return false;
        if (self.deps.cancel_intent) |flag| if (flag.load(.seq_cst)) {
            self.closed = true;
            debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written=false reason=cancelled", .{});
            return false;
        };
        _ = self.stepLocked(.closing) catch |err| {
            debug_trace.logf("recovery", "closing status publication failed err={s}", .{@errorName(err)});
        };
        const written = self.record_written;
        self.closed = true;
        debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written={}", .{written});
        return written;
    }

    pub fn closeForYield(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, io_mod.close_wait_ms)) {
            debug_trace.eventf("recovery", "closing_skipped", self.trace_ctx, "reason=request_busy", .{});
            return false;
        }
        defer self.mutex.unlock(io);
        if (self.closed) return false;
        const state_before = self.state;
        const record_before = self.record;
        const own_resend_before = self.record_own_resend;
        const written_before = self.record_written;
        _ = self.stepLocked(.closing) catch |err| {
            debug_trace.logf("recovery", "closing status publication failed err={s}", .{@errorName(err)});
        };
        if (!self.record_written) {
            self.state = state_before;
            self.record = record_before;
            self.record_own_resend = own_resend_before;
            self.record_written = written_before;
            debug_trace.eventf("recovery", "yield_close_failed", self.trace_ctx, "reason=clean_record_not_saved", .{});
            return false;
        }
        self.before_yield = .{ .state = state_before, .record = record_before, .record_own_resend = own_resend_before };
        self.closed = true;
        debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written=true", .{});
        return true;
    }

    pub const ReopenError = error{ NotYielded, RecordNotSaved };

    pub fn reopenAfterYield(self: *RequestRecovery) ReopenError!void {
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return error.NotYielded;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.record_own_resend = before.record_own_resend;
        self.record_written = false;
        self.closed = false;
        self.writeRecordLocked();
        if (!self.record_written) {
            self.closed = true;
            debug_trace.eventf("recovery", "yield_reopen_failed", self.trace_ctx, "reason=send_record_not_saved", .{});
            return error.RecordNotSaved;
        }
        debug_trace.eventf("recovery", "reopened", self.trace_ctx, "reason=restart_cancelled", .{});
    }

    pub fn reopenForRebuild(self: *RequestRecovery) ReopenError!void {
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return error.NotYielded;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.record_written = false;
        self.closed = false;
        debug_trace.eventf("recovery", "reopened", self.trace_ctx, "reason=restart_cancelled_rebuild", .{});
    }

    pub fn reopenToCancel(self: *RequestRecovery) void {
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.closed = false;
    }

    pub fn recordSaved(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return !self.closed and self.record_live;
    }

    pub fn isClosed(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.closed;
    }

    pub fn failed(self: *RequestRecovery, failure: Failure) !?Send {
        if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
            _ = try self.deliverAnswer(.user_continue, "failed_send");
        };
        if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=sign_in_closed origin=failed_send reason=the_failed_send_tried_the_saved_login", .{});
        };
        const send = try self.event(.{ .failed = failure });
        if (send) |planned| if (planned.compact_first) return send;
        if (self.failure_noted) |hook| hook.noted(hook.ctx, self.nextAutomaticTry() != null);
        return send;
    }

    fn nextAutomaticTry(self: *RequestRecovery) ?u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.budget_exhausted) return null;
        return recovery.nextAutomaticTry(&self.state);
    }

    pub fn canAskUser(self: *const RequestRecovery) bool {
        return self.continue_flag != null;
    }

    pub fn userContinue(self: *RequestRecovery) !?Send {
        return self.deliverAnswer(.user_continue, "host");
    }

    pub fn budgetExhausted(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.budget_exhausted;
    }

    pub fn waitForSend(self: *RequestRecovery) !?Send {
        var next_tick_ms = self.nowMs() +| wait_tick_ms;
        var next_sign_in_check_ms = self.nowMs() +| sign_in_check_ms;
        while (true) {
            if (self.cancel_flag.load(.seq_cst)) return null;
            if (self.budgetExhausted()) return null;
            if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
                if (try self.deliverAnswer(.user_continue, "wait")) |send| return send;
            };
            if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
                if (try self.deliverAnswer(.sign_in_closed, "wait")) |send| return send;
            };
            const now_ms = self.nowMs();
            if (self.sign_in_renewed) |renewed| if (now_ms >= next_sign_in_check_ms) {
                next_sign_in_check_ms = now_ms +| sign_in_check_ms;
                if (renewed.check(renewed.ctx)) {
                    if (try self.deliverAnswer(.user_continue, "stored_sign_in")) |send| {
                        if (self.deps.stored_sign_in_resumed) |resumed| resumed(self.deps.ctx);
                        return send;
                    }
                }
            };
            if (now_ms < next_tick_ms) {
                self.sleepMs(@min(cancel_poll_ms, next_tick_ms - now_ms));
                continue;
            }
            next_tick_ms = now_ms +| wait_tick_ms;
            if (try self.event(.tick)) |send| return send;
        }
    }

    pub fn responding(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.responded) return;
        self.responded = true;
        _ = self.stepLocked(.responding) catch |err| {
            debug_trace.logf("recovery", "responding status publication failed err={s}", .{@errorName(err)});
        };
    }

    pub fn succeeded(self: *RequestRecovery) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = try self.stepLocked(.succeeded);
        if (!self.recovery_shown) return;
        self.recovery_shown = false;
        self.host_showing = false;
        const recovered: types.RouteRecoveryStatus = .{
            .kind = .recovered,
            .attempt = self.latest_try,
            .failure = self.last_failure,
        };
        defer self.saveStatusLocked(recovered);
        try self.deps.push_route_recovery_status(self.deps.ctx, recovered);
    }

    pub fn cancel(self: *RequestRecovery) !void {
        _ = try self.event(.user_cancel);
    }

    pub fn replaceStatus(self: *RequestRecovery, status: types.RouteRecoveryStatus) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.host_showing = false;
        self.recovery_shown = false;
        var shown = status;
        if (shown.failure == null) shown.failure = self.last_failure;
        defer self.saveStatusLocked(shown);
        try self.deps.push_route_recovery_status(self.deps.ctx, shown);
    }

    pub fn endWithError(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.recovery_shown) return self.clearShownLocked();
        self.recovery_shown = false;
        self.host_showing = false;
        const failed_status: types.RouteRecoveryStatus = .{
            .kind = .failed,
            .attempt = self.latest_try,
            .failure = self.last_failure,
        };
        self.deps.push_route_recovery_status(self.deps.ctx, failed_status) catch |err| {
            debug_trace.logf("recovery", "failed status publication failed err={s}", .{@errorName(err)});
        };
        self.saveStatusLocked(failed_status);
    }

    fn saveStatusLocked(self: *RequestRecovery, status: types.RouteRecoveryStatus) void {
        const save = self.deps.save_route_recovery_status orelse return;
        if (self.saved) |last| if (last.kind == status.kind and last.attempt == status.attempt) return;
        self.saved = .{ .kind = status.kind, .attempt = status.attempt };
        save(self.deps.ctx, status) catch |err| {
            debug_trace.logf("recovery", "status save failed err={s} kind={s}", .{ @errorName(err), @tagName(status.kind) });
        };
    }

    fn clearShownLocked(self: *RequestRecovery) void {
        if (!self.host_showing) return;
        self.host_showing = false;
        self.deps.push_event(self.deps.ctx, .clear_route_recovery_status) catch |err| {
            debug_trace.logf("recovery", "stale status clear failed err={s}", .{@errorName(err)});
        };
    }

    pub fn unreadableReplyEndsRequest(self: *RequestRecovery) bool {
        self.unreadable_replies +|= 1;
        return self.unreadable_replies >= max_unreadable_replies;
    }

    pub fn unnamedOsErrorEndsRequest(self: *RequestRecovery) bool {
        self.unnamed_os_errors +|= 1;
        return self.unnamed_os_errors >= max_unnamed_os_errors;
    }

    pub fn ownResendTry(self: *RequestRecovery) ?u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const resend = self.own_resend orelse return null;
        return resend.try_number;
    }

    pub fn takeOwnResend(self: *RequestRecovery) ?types.OwnResend {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const taken = self.own_resend;
        self.own_resend = null;
        return taken;
    }

    pub fn tryNumber(self: *RequestRecovery) u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return recovery.currentTry(&self.state);
    }

    pub fn attempt(self: *RequestRecovery) u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.attempts;
    }

    pub fn beginSend(self: *RequestRecovery) void {
        if (comptime builtin.single_threaded) {
            self.next_beat_ms = self.nowMs() +| tick_ms;
            return;
        }
        if (!self.ticker_enabled or self.ticker != null) return;
        self.ticker_stop = false;
        self.ticker = std.Thread.spawn(.{}, tickerMain, .{self}) catch |err| {
            debug_trace.logf("recovery", "status ticker unavailable err={s}", .{@errorName(err)});
            return;
        };
    }

    pub fn endSend(self: *RequestRecovery) void {
        const thread = self.ticker orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.ticker_stop = true;
        self.ticker_wake.signal(io);
        self.mutex.unlock(io);
        thread.join();
        self.ticker = null;
    }

    pub fn cooperativePulse(
        self: *RequestRecovery,
        inner: ?agent_stream_provider.CooperativePulse,
    ) ?agent_stream_provider.CooperativePulse {
        if (comptime !builtin.single_threaded) return inner;
        self.inner_pulse = inner;
        return .{ .ctx = self, .run = pulseBeat };
    }

    fn pulseBeat(raw: *anyopaque) anyerror!void {
        const self: *RequestRecovery = @ptrCast(@alignCast(raw));
        const now_ms = self.nowMs();
        if (now_ms >= self.next_beat_ms) {
            self.next_beat_ms = now_ms +| tick_ms;
            _ = self.event(.tick) catch |err| {
                debug_trace.logf("recovery", "status tick publication failed err={s}", .{@errorName(err)});
            };
        }
        if (self.inner_pulse) |inner| try inner.pulse();
    }

    fn tickerMain(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.ticker_stop) {
            self.ticker_wake.waitTimeout(io, &self.mutex, .{ .duration = .{
                .raw = .fromNanoseconds(ticker_interval_ns),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
            if (self.ticker_stop) return;
            _ = self.stepLocked(.tick) catch |err| {
                debug_trace.logf("recovery", "status tick publication failed err={s}", .{@errorName(err)});
            };
        }
    }

    fn event(self: *RequestRecovery, value: recovery.Event) !?Send {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.stepLocked(value);
    }

    fn deliverAnswer(self: *RequestRecovery, value: recovery.Event, origin: []const u8) !?Send {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!recovery.usesAnswer(&self.state, value)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event={s} origin={s} reason=nothing_waits_for_it", .{ @tagName(value), origin });
        }
        return self.stepLocked(value);
    }

    fn stepLocked(self: *RequestRecovery, value: recovery.Event) !?Send {
        switch (value) {
            .start => self.budget_exhausted = false,
            .failed => |failure| self.last_failure = failure.kind,
            else => {},
        }
        if (self.closed) return null;
        const now_ms = self.nowMs();
        const plan = recovery.step(&self.state, value, now_ms);
        switch (value) {
            .failed, .succeeded, .user_cancel => self.own_resend = null,
            else => {},
        }
        if (plan.send != null or value == .start) self.latest_try = recovery.currentTry(&self.state);
        if (plan.send) |send| {
            self.attempts +|= 1;
            self.send = send;
            self.responded = false;
            self.own_resend = switch (value) {
                .tick, .failed => types.OwnResend.of(&self.state),
                else => null,
            };
        }
        if (plan.send != null or plan.status != null or plan.finish != null) {
            debug_trace.eventf("recovery", "step", self.trace_ctx, "event={s} now_ms={d} attempt={d} try={d} send={s} no_fast={} no_effort_updates={} status={s} finish={s}", .{
                @tagName(value),
                now_ms,
                self.attempts,
                self.latest_try,
                if (plan.send != null) "true" else "false",
                self.send.no_fast,
                self.send.no_effort_updates,
                if (plan.status) |status| @tagName(status.kind) else "none",
                if (plan.finish) |finish| @tagName(finish) else "none",
            });
        }
        if (plan.save) |record| {
            self.record = record;
            self.record_own_resend = if (plan.send != null) self.own_resend else null;
            self.record_written = false;
            if (plan.send == null) self.writeRecordLocked();
        }
        if (plan.status) |status| try self.showLocked(status);
        if (plan.finish) |finish| switch (finish) {
            .succeeded => if (self.record_live) {
                _ = self.saveLocked(.clear);
            },
            .cancelled => self.recovery_shown = false,
            .crash_loop => {
                self.recovery_shown = false;
                self.stopped_by_crash_loop = true;
            },
            .failed => {
                if (self.record_live) {
                    debug_trace.eventf("recovery", "record_dropped", self.trace_ctx, "reason=retry_budget_exhausted cause={s} attempt={d} try={d}", .{
                        if (self.last_failure) |cause| @tagName(cause) else "none",
                        self.attempts,
                        self.latest_try,
                    });
                    _ = self.saveLocked(.clear);
                }
                self.recovery_shown = true;
                self.budget_exhausted = true;
                debug_trace.eventf("recovery", "retry_budget_exhausted", self.trace_ctx, "cause={s} attempt={d} try={d} budget_ms={d}", .{
                    if (self.last_failure) |cause| @tagName(cause) else "none",
                    self.attempts,
                    self.latest_try,
                    self.retry_budget_ms orelse 0,
                });
            },
        };
        return plan.send;
    }

    fn writeRecordLocked(self: *RequestRecovery) void {
        if (self.record_written) return;
        const record = self.record orelse return;
        if (self.saveLocked(.{ .save = .{ .record = record, .own_resend = self.record_own_resend } })) {
            self.record_written = true;
            self.record_live = true;
        }
    }

    fn saveLocked(self: *RequestRecovery, write: types.RecoveryRecordWrite) bool {
        const save = self.deps.save_recovery_record orelse return false;
        const written = save(self.deps.ctx, write) catch |err| {
            debug_trace.logf("recovery", "record {s} failed err={s}", .{ @tagName(write), @errorName(err) });
            return false;
        };
        if (written and write == .clear) self.record_live = false;
        return written;
    }

    fn showLocked(self: *RequestRecovery, status: recovery.Status) !void {
        if (status.need == .content_filter and !self.canAskUser()) {
            debug_trace.eventf("recovery", "status_not_shown", self.trace_ctx, "need=content_filter reason=host_cannot_ask", .{});
            return;
        }
        if (types.RouteRecoveryStatus.fromRecovery(status, recovery.currentTry(&self.state))) |converted| {
            var shown = converted;
            shown.failure = self.last_failure;
            self.recovery_shown = true;
            self.host_showing = true;
            defer self.saveStatusLocked(shown);
            try self.deps.push_route_recovery_status(self.deps.ctx, shown);
        } else {
            self.host_showing = false;
            try self.deps.push_event(self.deps.ctx, .clear_route_recovery_status);
        }
    }

    fn nowMs(self: *RequestRecovery) u64 {
        if (comptime builtin.is_test) return self.virtual_now_ms.load(.seq_cst);
        const ns = std.Io.Clock.Timestamp.now(io_mod.getIo(), .boot).raw.toNanoseconds();
        return if (ns <= 0) 0 else @intCast(@divTrunc(ns, std.time.ns_per_ms));
    }

    fn sleepMs(self: *RequestRecovery, ms: u64) void {
        if (comptime builtin.is_test) {
            _ = self.virtual_now_ms.fetchAdd(ms, .seq_cst);
            return;
        }
        if (comptime builtin.single_threaded) {
            if (self.inner_pulse) |inner| inner.pulse() catch |err| {
                debug_trace.logf("recovery", "wait pulse failed err={s}", .{@errorName(err)});
            };
        }
        io_mod.getIo().sleep(.fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .awake) catch {};
    }
};

var reopen_locks_for_test = std.atomic.Value(u32).init(0);

var registry_mutex: std.Io.Mutex = .init;
var registry: std.DoublyLinkedList = .{};

fn register(request: *RequestRecovery) void {
    const io = io_mod.getIo();
    {
        registry_mutex.lockUncancelable(io);
        defer registry_mutex.unlock(io);
        if (!close_latch.isClosing()) {
            if (request.registered) return;
            registry.append(&request.registry_node);
            request.registered = true;
            return;
        }
    }
    close_latch.holdWhileClosing("request_record");
}

fn unregister(request: *RequestRecovery) void {
    const io = io_mod.getIo();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    if (!request.registered) return;
    registry.remove(&request.registry_node);
    request.registry_node = .{};
    request.registered = false;
}

const StoredSignInProbe = struct {
    found_after: usize,
    checks: usize = 0,

    fn check(raw: *anyopaque) bool {
        const self: *StoredSignInProbe = @ptrCast(@alignCast(raw));
        self.checks += 1;
        return self.checks > self.found_after;
    }
};

const HeldReopen = struct {
    request: *RequestRecovery,
    kind: enum { after_yield, rebuild, cancel },
    done: std.atomic.Value(bool) = .init(false),
    result: RequestRecovery.ReopenError!void = {},

    fn run(self: *HeldReopen) void {
        switch (self.kind) {
            .after_yield => self.result = self.request.reopenAfterYield(),
            .rebuild => self.result = self.request.reopenForRebuild(),
            .cancel => self.request.reopenToCancel(),
        }
        self.done.store(true, .seq_cst);
    }

    fn heldWhileClosing(self: *HeldReopen) !bool {
        const thread = try std.Thread.spawn(.{}, HeldReopen.run, .{self});
        return self.endHold(thread);
    }

    fn heldWhenCloseComesFirst(self: *HeldReopen) !bool {
        const io = io_mod.getIo();
        self.request.mutex.lockUncancelable(io);
        const locks_before = RequestRecovery.reopenLocksForTest();
        const thread = std.Thread.spawn(.{}, HeldReopen.run, .{self}) catch |err| {
            self.request.mutex.unlock(io);
            return err;
        };
        const deadline_ms = io_mod.milliTimestamp() + 5000;
        while (RequestRecovery.reopenLocksForTest() == locks_before and io_mod.milliTimestamp() < deadline_ms) {
            std.Thread.yield() catch {};
        }
        const began_to_lock = RequestRecovery.reopenLocksForTest() > locks_before;
        const written = RequestRecovery.closeActive();
        self.request.mutex.unlock(io);
        const held = try self.endHold(thread);
        return began_to_lock and held and written == 0;
    }

    fn endHold(self: *HeldReopen, thread: std.Thread) !bool {
        const deadline_ms = io_mod.milliTimestamp() + 5000;
        while (RequestRecovery.heldTurnsForTest() == 0 and !self.done.load(.seq_cst) and io_mod.milliTimestamp() < deadline_ms) {
            std.Thread.yield() catch {};
        }
        const held = RequestRecovery.heldTurnsForTest() == 1 and !self.done.load(.seq_cst);
        const still_closed = self.request.isClosed();
        RequestRecovery.resetClosingForTest();
        thread.join();
        return held and still_closed;
    }
};
