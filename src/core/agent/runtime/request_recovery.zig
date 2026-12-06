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

const support = @import("tests/support.zig");

fn statusTexts(fake: *const support.FakeAgentRuntimeDeps, buf: [][]const u8) [][]const u8 {
    var count: usize = 0;
    for (fake.route_recovery_statuses.items) |*status| {
        if (count == buf.len) break;
        buf[count] = status.text.slice();
        count += 1;
    }
    return buf[0..count];
}

test "a transient failure waits with the module's status, then resends" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_statuses.items.len);

    _ = try request.failed(.{ .kind = .dropped });
    const waiting = fake.route_recovery_statuses.items[0];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.waiting, waiting.kind);
    try std.testing.expectEqualStrings("Connection lost · retrying in 1s (try 2)", waiting.text.slice());
    try std.testing.expectEqual(@as(usize, 1), waiting.attempt);

    const send = (try request.waitForSend()).?;
    try std.testing.expectEqual(Send{}, send);
    try std.testing.expectEqual(@as(u16, 2), request.attempt());
    const retrying = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.retrying, retrying.kind);
    try std.testing.expect(std.mem.startsWith(u8, retrying.text.slice(), "Connection lost · retrying (try 2)"));
}

test "a custom connection's longest words for a first response that ran out fit the status line" {
    const configured_provider = @import("../../config/configured_provider.zig");
    const text_utils = @import("../../shared/text_utils.zig");
    var buf: [max_cause_text_bytes]u8 = undefined;
    const longest = agent_stream_provider.expiredWaitCause(&buf, .{
        .wait = .awaiting_head,
        .connection = text_utils.repeat("a", configured_provider.max_id_bytes),
        .bound_ms = configured_provider.max_timeout_ms - 1,
    }) orelse return error.TestExpectedNamedWait;
    try std.testing.expectEqual(@as(usize, 147), longest.len);
}

test "the first output clears the status and success reports the recovery" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .server });
    _ = (try request.waitForSend()).?;
    const shown = fake.route_recovery_statuses.items.len;

    request.responding();
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_clear_count);
    request.responding();
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_clear_count);

    try request.succeeded();
    try std.testing.expectEqual(shown + 1, fake.route_recovery_statuses.items.len);
    const recovered = fake.route_recovery_statuses.items[shown];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.recovered, recovered.kind);
    try std.testing.expectEqual(@as(usize, 2), recovered.attempt);
    try std.testing.expectEqual(@as(usize, 0), recovered.text.len);
}

test "the recovered status names the failure its last send had, and a healthy request names none" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .rate_limited });
    const waiting = fake.route_recovery_statuses.items[0];
    try std.testing.expectEqual(@as(?Failure.Kind, .rate_limited), waiting.failure);
    _ = (try request.waitForSend()).?;
    request.responding();
    try request.succeeded();
    const recovered = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.recovered, recovered.kind);
    try std.testing.expectEqual(@as(?Failure.Kind, .rate_limited), recovered.failure);

    const pushed = fake.route_recovery_statuses.items.len;
    var healthy_cancel = std.atomic.Value(bool).init(false);
    var healthy = RequestRecovery.init(&deps, &healthy_cancel, .{});
    defer healthy.deinit();
    _ = try healthy.start(true, null);
    healthy.responding();
    try healthy.succeeded();
    try std.testing.expectEqual(pushed, fake.route_recovery_statuses.items.len);
    for (fake.route_recovery_statuses.items[pushed..]) |status| {
        try std.testing.expectEqual(@as(?Failure.Kind, null), status.failure);
    }
}

test "the session log gets each status once per kind and attempt, and the outcome" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .rate_limited, .retry_after_ms = 3_000 });
    _ = (try request.waitForSend()).?;
    request.responding();
    try request.succeeded();

    const pushed = fake.route_recovery_statuses.items;
    const saved = fake.saved_route_recovery_statuses.items;
    try std.testing.expect(pushed.len > saved.len);
    try std.testing.expectEqual(@as(usize, 3), saved.len);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.waiting, saved[0].kind);
    try std.testing.expectEqual(@as(usize, 1), saved[0].attempt);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.retrying, saved[1].kind);
    try std.testing.expectEqual(@as(usize, 2), saved[1].attempt);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.recovered, saved[2].kind);
    try std.testing.expectEqual(@as(usize, 2), saved[2].attempt);
    for (saved, 0..) |status, i| {
        try std.testing.expectEqual(@as(?Failure.Kind, .rate_limited), status.failure);
        if (i == 0) continue;
        const before = saved[i - 1];
        try std.testing.expect(before.kind != status.kind or before.attempt != status.attempt);
    }
}

test "responding from two threads at once delivers one responding" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    for (0..50) |_| {
        _ = try request.failed(.{ .kind = .dropped });
        _ = (try request.waitForSend()).?;
        const clears = fake.route_recovery_clear_count;
        const racer = try std.Thread.spawn(.{}, RequestRecovery.responding, .{&request});
        request.responding();
        racer.join();
        try std.testing.expectEqual(clears + 1, fake.route_recovery_clear_count);
    }
}

test "a host that cannot ask resends a blocked reply at once and never shows the question" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    for (0..3) |_| {
        try std.testing.expectEqual(Send{}, (try request.failed(.{ .kind = .content_filter })).?);
    }
    try std.testing.expectEqual(@as(u16, 4), request.attempt());
    try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .content_filter }));
    const statuses = fake.route_recovery_statuses.items;
    try std.testing.expectEqual(@as(usize, 3), statuses.len);
    for (statuses) |status| try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.retrying, status.kind);
    try std.testing.expectEqualStrings("Blocked by the content filter · retrying (3/3)", statuses[2].text.slice());
}

test "a host that can ask resends a blocked reply at once, then shows the question" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    for (0..3) |_| {
        try std.testing.expectEqual(Send{}, (try request.failed(.{ .kind = .content_filter })).?);
    }
    try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .content_filter }));
    const statuses = fake.route_recovery_statuses.items;
    try std.testing.expectEqual(@as(usize, 4), statuses.len);
    try std.testing.expectEqualStrings("Blocked by the content filter · retrying (3/3)", statuses[2].text.slice());
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.need_user, statuses[3].kind);
    continue_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 5), request.attempt());
}

test "a healthy request shows nothing and reports no recovery" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(true, null);
    request.responding();
    try request.succeeded();
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_clear_count);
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

test "a request waiting for a sign-in resends once another fx process saves a login" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var deps = fake.deps();
    const Host = struct {
        var resumed: usize = 0;
        fn storedSignInResumed(_: *anyopaque) void {
            resumed += 1;
        }
    };
    Host.resumed = 0;
    deps.stored_sign_in_resumed = Host.storedSignInResumed;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();
    var probe = StoredSignInProbe{ .found_after = 2 };
    request.sign_in_renewed = .{ .ctx = &probe, .check = StoredSignInProbe.check };

    _ = try request.start(false, null);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) == null);
    const waited_from_ms = request.nowMs();
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(usize, 3), probe.checks);
    try std.testing.expectEqual(@as(usize, 1), Host.resumed);
    try std.testing.expectEqual(@as(u16, 2), request.attempt());
    const waited_ms = request.nowMs() - waited_from_ms;
    try std.testing.expect(waited_ms >= 3 * sign_in_check_ms);
    try std.testing.expect(waited_ms < 60 * 1000);
}

test "a sign-in that finishes while a sign-in resend is on the wire sends again when that resend fails" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) == null);
    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 2), request.attempt());
    try std.testing.expect(!closed_flag.load(.seq_cst));
    continue_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.failed(.{ .kind = .sign_in })).?);
    try std.testing.expectEqual(@as(u16, 3), request.attempt());
    try std.testing.expect(!continue_flag.load(.seq_cst));
}

test "a sign-in during a sign-in resend that then fails on the way waits briefly, then resends" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) == null);
    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    continue_flag.store(true, .seq_cst);
    try std.testing.expect(try request.failed(.{ .kind = .dropped }) == null);
    try std.testing.expect(!continue_flag.load(.seq_cst));
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 3), request.attempt());
}

test "a continue or a closed sign-in before an ordinary failure answers nothing" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    continue_flag.store(true, .seq_cst);
    closed_flag.store(true, .seq_cst);
    try std.testing.expect(try request.failed(.{ .kind = .dropped }) == null);
    try std.testing.expect(!continue_flag.load(.seq_cst));
    try std.testing.expect(!closed_flag.load(.seq_cst));
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(u16, 2), request.attempt());
}

test "Esc during a wait stops waiting and cancel clears the status" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var cancel_flag = std.atomic.Value(bool).init(false);
    fake.cancel_on_auto_retry_status = &cancel_flag;
    const deps = fake.deps();
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .rate_limited, .retry_after_ms = 20_000 });
    try std.testing.expect(cancel_flag.load(.seq_cst));
    try std.testing.expect(try request.waitForSend() == null);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());

    try request.cancel();
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_clear_count);
    try request.succeeded();
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_statuses.items.len);
}

test "three server errors in a row with Fast on resend without Fast" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(true, null);
    for (0..2) |_| {
        _ = try request.failed(.{ .kind = .server });
        try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    }
    _ = try request.failed(.{ .kind = .server });
    const send = (try request.waitForSend()).?;
    try std.testing.expect(send.no_fast);
    try std.testing.expect(request.send.no_fast);
    const retrying = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expect(std.mem.startsWith(u8, retrying.text.slice(), "Gateway error · retrying without Fast (try 4)"));

    _ = try request.failed(.{ .kind = .dropped });
    try std.testing.expect((try request.waitForSend()).?.no_fast);
}

test "a server's Retry-After is honored up to the 30 second ceiling" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 3_000 });
    try std.testing.expectEqualStrings("Gateway error · retrying in 3s (try 2)", fake.route_recovery_statuses.items[0].text.slice());
    var started_ms = request.nowMs();
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(u64, 3_000), request.nowMs() - started_ms);

    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 120_000 });
    try std.testing.expect(std.mem.startsWith(u8, fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1].text.slice(), "Gateway error · retrying in 30s (try 3)"));
    started_ms = request.nowMs();
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(u64, 30_000), request.nowMs() - started_ms);
}

test "the countdown refreshes once a second while waiting" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .rate_limited, .retry_after_ms = 3_000 });
    _ = (try request.waitForSend()).?;
    var buf: [8][]const u8 = undefined;
    const texts = statusTexts(&fake, &buf);
    try std.testing.expectEqual(@as(usize, 4), texts.len);
    try std.testing.expectEqualStrings("Rate limited · retrying in 3s (try 2)", texts[0]);
    try std.testing.expectEqualStrings("Rate limited · retrying in 2s (try 2)", texts[1]);
    try std.testing.expectEqualStrings("Rate limited · retrying in 1s (try 2)", texts[2]);
    try std.testing.expectEqualStrings("Rate limited · retrying (try 2)", texts[3]);
}

test "a silent resend keeps its retry status on the host through a minute of ticks" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    const clears_before = fake.route_recovery_clear_count;
    var second: usize = 0;
    while (second < 60) : (second += 1) {
        _ = request.virtual_now_ms.fetchAdd(1_000, .seq_cst);
        try std.testing.expect(try request.event(.tick) == null);
    }

    try std.testing.expectEqual(clears_before, fake.route_recovery_clear_count);
    const shown = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqualStrings("Connection lost · retrying (try 2)", shown.text.slice());
}

test "a failure tells its hook whether fx sends the request again on its own" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    const Hook = struct {
        answers: [4]bool = @splat(false),
        count: usize = 0,
        fn noted(raw: *anyopaque, retries_on_its_own: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.answers[self.count] = retries_on_its_own;
            self.count += 1;
        }
    };
    var hook: Hook = .{};
    request.failure_noted = .{ .ctx = &hook, .noted = Hook.noted };

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    _ = try request.failed(.{ .kind = .server });
    _ = (try request.waitForSend()).?;
    _ = try request.failed(.{ .kind = .quota });

    try std.testing.expectEqual(@as(usize, 3), hook.count);
    try std.testing.expectEqualSlices(bool, &.{ true, true, false }, hook.answers[0..3]);
}

test "a too long request's hook hears only the answer after the repeated report" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    const Hook = struct {
        count: usize = 0,
        retries_on_its_own: bool = true,
        fn noted(raw: *anyopaque, retries_on_its_own: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
            self.retries_on_its_own = retries_on_its_own;
        }
    };
    var hook: Hook = .{};
    request.failure_noted = .{ .ctx = &hook, .noted = Hook.noted };

    _ = try request.start(false, null);
    try std.testing.expect((try request.failed(.{ .kind = .too_long })).?.compact_first);
    try std.testing.expectEqual(@as(usize, 0), hook.count);
    try std.testing.expect(try request.failed(.{ .kind = .too_long }) == null);
    try std.testing.expectEqual(@as(usize, 1), hook.count);
    try std.testing.expect(!hook.retries_on_its_own);
}

fn tryOf(resend: ?types.OwnResend) ?u16 {
    const value = resend orelse return null;
    return value.try_number;
}

test "fx's own resend keeps the status row's cause, as it was when the module sent it" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
    _ = (try request.waitForSend()).?;
    const saved = request.sendRecord().save.own_resend.?;
    try std.testing.expectEqual(@as(u16, 2), saved.try_number);
    try std.testing.expectEqualStrings("Gateway error", saved.recordCause().?);
    const taken = request.takeOwnResend().?;
    try std.testing.expect(try request.failed(.{ .kind = .content_filter }) != null);
    try std.testing.expectEqualStrings("Gateway error", taken.recordCause().?);
    const blocked = request.takeOwnResend().?;
    try std.testing.expectEqual(@as(u16, 3), blocked.try_number);
    try std.testing.expectEqualStrings("Blocked by the content filter", blocked.recordCause().?);
    try std.testing.expect(try request.failed(.{ .kind = .rejected, .updates_refused = true }) != null);
    const refused = request.takeOwnResend().?;
    try std.testing.expectEqual(@as(u16, 4), refused.try_number);
    try std.testing.expectEqual(@as(?[]const u8, null), refused.recordCause());
}

test "only a send the module makes on its own after a failure counts as its own resend, once" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    _ = try request.failed(.{ .kind = .dropped });
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(?u16, 2), request.ownResendTry());
    try std.testing.expectEqual(@as(?u16, 2), tryOf(request.takeOwnResend()));
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    try std.testing.expect(try request.failed(.{ .kind = .content_filter }) != null);
    try std.testing.expectEqual(@as(?u16, 3), tryOf(request.takeOwnResend()));
    _ = try request.failed(.{ .kind = .rejected });
    _ = (try request.userContinue()).?;
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    _ = try request.failed(.{ .kind = .sign_in });
    _ = request.virtual_now_ms.fetchAdd(181_000, .seq_cst);
    try std.testing.expect(try request.event(.tick) != null);
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
}

test "no resend of fx's own outlives the send it was for" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expect((try request.failed(.{ .kind = .too_long })).?.compact_first);
    try std.testing.expect(try request.failed(.{ .kind = .too_long }) == null);
    try std.testing.expectEqual(@as(?u16, null), request.ownResendTry());
    _ = (try request.userContinue()).?;
    try std.testing.expect(try request.failed(.{ .kind = .content_filter }) != null);
    try request.cancel();
    try std.testing.expectEqual(@as(?u16, null), request.ownResendTry());
}

test "a resend after a sign-in that finished on the wire is the user's, not fx's own" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .sign_in });
    _ = request.virtual_now_ms.fetchAdd(181_000, .seq_cst);
    try std.testing.expect(try request.event(.tick) != null);
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    continue_flag.store(true, .seq_cst);
    try std.testing.expect(try request.failed(.{ .kind = .sign_in }) != null);
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
}

test "a resumed request names its tries from the try that was cut off" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var first: recovery.State = .{};
    const on_the_wire = recovery.step(&first, .{ .start = .{} }, 1_000).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    try std.testing.expect(try request.start(false, .{ .record = on_the_wire }) != null);
    try std.testing.expectEqual(@as(u16, 2), request.tryNumber());
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.takeOwnResend()));
    _ = try request.failed(.{ .kind = .server });
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(u16, 3), request.tryNumber());
    try std.testing.expectEqual(@as(?u16, 3), tryOf(request.takeOwnResend()));
}

fn namedTry(text: []const u8) ?usize {
    const open = "(try ";
    const start = (std.mem.find(u8, text, open) orelse return null) + open.len;
    const end = std.mem.findScalarPos(u8, text, start, ')') orelse return null;
    return std.fmt.parseInt(usize, text[start..end], 10) catch null;
}

test "a resumed request reports the try its status names" {
    const Ending = enum { succeeds, fails, passes_budget };
    for ([_]Ending{ .succeeds, .fails, .passes_budget }) |ending| {
        var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
        defer fake.deinit();
        const deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var first: recovery.State = .{};
        const on_the_wire = recovery.step(&first, .{ .start = .{} }, 1_000).save.?;
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        if (ending == .passes_budget) request.retry_budget_ms = recovery.min_test_retry_budget_ms;

        _ = try request.start(false, .{ .record = on_the_wire });
        switch (ending) {
            .succeeds, .fails => {
                _ = try request.failed(.{ .kind = .server });
                _ = (try request.waitForSend()).?;
                if (ending == .succeeds) try request.succeeded() else request.endWithError();
            },
            .passes_budget => {
                _ = try request.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
                try std.testing.expect(request.budgetExhausted());
                request.endWithError();
            },
        }

        const statuses = fake.route_recovery_statuses.items;
        try std.testing.expectEqualStrings("Resuming the interrupted request (try 2)", statuses[0].text.slice());
        for (statuses[0 .. statuses.len - 1]) |status| {
            const named = namedTry(status.text.slice()) orelse return error.TestUnexpectedResult;
            const expected = if (status.kind == .waiting) named - 1 else named;
            std.testing.expectEqual(expected, status.attempt) catch |err| {
                std.debug.print("ending={s} status={s} attempt={d}\n", .{ @tagName(ending), status.text.slice(), status.attempt });
                return err;
            };
        }
        const last = statuses[statuses.len - 1];
        const last_try: usize = if (ending == .passes_budget) 2 else 3;
        try std.testing.expectEqual(@as(types.RouteRecoveryStatus.Kind, if (ending == .succeeds) .recovered else .failed), last.kind);
        try std.testing.expectEqual(last_try, last.attempt);
    }
}

test "a resumed request traces this process's sends beside the try its reports name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    fake.enable_recovery_record = true;
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var first: recovery.State = .{};
    const on_the_wire = recovery.step(&first, .{ .start = .{} }, 1_000).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    request.retry_budget_ms = recovery.min_test_retry_budget_ms;

    _ = try request.start(false, .{ .record = on_the_wire });
    try std.testing.expect(request.sendRecord() == .save);
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
    try std.testing.expect(request.budgetExhausted());

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    const trace = try reader.interface.allocRemaining(alloc, std.Io.Limit.limited(64 * 1024));
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=start now_ms=") != null);
    try std.testing.expect(std.mem.find(u8, trace, " attempt=1 try=2 send=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, " attempt=1 try=2 send=false") != null);
    try std.testing.expect(std.mem.find(u8, trace, "cause=server attempt=1 try=2 budget_ms=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=retry_budget_exhausted cause=server attempt=1 try=2") != null);
}

test "a failure past the retry budget makes no try of its own" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.retry_budget_ms = recovery.min_test_retry_budget_ms;
    defer request.deinit();
    const Hook = struct {
        retries_on_its_own: bool = true,
        fn noted(raw: *anyopaque, retries_on_its_own: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.retries_on_its_own = retries_on_its_own;
        }
    };
    var hook: Hook = .{};
    request.failure_noted = .{ .ctx = &hook, .noted = Hook.noted };

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .server, .retry_after_ms = 1_000 });
    try std.testing.expect(request.budgetExhausted());
    try std.testing.expect(!hook.retries_on_its_own);
}

test "start tells the host a new request begins" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var deps = fake.deps();
    const Host = struct {
        var begun: usize = 0;
        fn begin(_: *anyopaque) void {
            begun += 1;
        }
    };
    Host.begun = 0;
    deps.begin_route_recovery_request = Host.begin;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = try request.start(false, null);
    try std.testing.expectEqual(@as(usize, 1), Host.begun);
}

test "an error after a status reports failed and every exit clears the status" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);

    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = try request.start(false, null);
        _ = try request.failed(.{ .kind = .server });
        _ = (try request.waitForSend()).?;
        request.endWithError();
        const last = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
        try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, last.kind);
        try std.testing.expectEqual(@as(usize, 2), last.attempt);
    }
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_clear_count);

    const shown = fake.route_recovery_statuses.items.len;
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = try request.start(false, null);
        _ = try request.failed(.{ .kind = .dropped });
        try request.replaceStatus(.{ .kind = .terminal_provider_error, .attempt = 1 });
        request.endWithError();
    }
    try std.testing.expectEqual(shown + 2, fake.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.route_recovery_clear_count);

    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = try request.start(false, null);
        _ = try request.failed(.{ .kind = .dropped });
    }
    try std.testing.expectEqual(@as(usize, 1), fake.route_recovery_clear_count);
}

fn recordingFake() support.FakeAgentRuntimeDeps {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    fake.enable_recovery_record = true;
    return fake;
}

test "a send's save travels with its write, and a wait's is written at once" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    try std.testing.expectEqual(@as(usize, 0), fake.recovery_record_writes);
    const first = request.sendRecord();
    try std.testing.expect(first == .save);
    try std.testing.expect(request.sendRecord() == .keep);

    try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .dropped }));
    try std.testing.expectEqual(@as(usize, 1), fake.recovery_record_writes);
    try std.testing.expect(!std.mem.eql(u8, &first.save.record, &fake.recovery_record.?));

    _ = (try request.waitForSend()).?;
    try std.testing.expect(request.sendRecord() == .save);
    try std.testing.expect(request.responseRecord(true) == .clear);
    try request.succeeded();
    try std.testing.expectEqual(@as(usize, 0), fake.recovery_record_clears);
}

test "only the record that goes before fx's own resend names its try" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.sendRecord().save.own_resend));
    _ = try request.failed(.{ .kind = .dropped });
    try std.testing.expectEqual(@as(?u16, null), tryOf(fake.recovery_own_resend));
    _ = (try request.waitForSend()).?;
    try std.testing.expectEqual(@as(?u16, 2), tryOf(request.sendRecord().save.own_resend));
    _ = request.takeOwnResend();
    try std.testing.expect(try request.failed(.{ .kind = .content_filter }) != null);
    request.flushRecord();
    try std.testing.expectEqual(@as(?u16, 3), tryOf(fake.recovery_own_resend));
    _ = request.takeOwnResend();
    _ = try request.failed(.{ .kind = .rejected });
    _ = (try request.userContinue()).?;
    try std.testing.expectEqual(@as(?u16, null), tryOf(request.sendRecord().save.own_resend));
}

test "a success whose response write never ran clears through the host" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    _ = request.sendRecord();
    try std.testing.expect(request.responseRecord(false) == .keep);
    try request.succeeded();
    try std.testing.expectEqual(@as(usize, 1), fake.recovery_record_clears);
}

test "closing saves a clean record that resumes without a death, and nothing replaces it" {
    defer RequestRecovery.resetClosingForTest();
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = (try request.start(false, null)).?;
        _ = request.sendRecord();
        try std.testing.expectEqual(@as(usize, 1), RequestRecovery.closeActive());
        const saved = fake.recovery_record.?;
        try std.testing.expectEqual(@as(?Send, null), try request.failed(.{ .kind = .dropped }));
        try std.testing.expectEqual(saved, fake.recovery_record.?);
        try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());
    }
    try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());

    var probe: recovery.State = .{};
    const plan = recovery.step(&probe, .{ .start = .{ .resume_from = fake.recovery_record.? } }, 0);
    try std.testing.expect(plan.send != null);
}

test "closing a request of a turn the person cancelled saves no clean record, and nothing after it does (D108)" {
    defer RequestRecovery.resetClosingForTest();
    var fake = recordingFake();
    defer fake.deinit();
    var deps = fake.deps();
    var cancelled = std.atomic.Value(bool).init(true);
    deps.cancel_intent = &cancelled;
    var cancel_flag = std.atomic.Value(bool).init(true);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = (try request.start(false, null)).?;
        _ = request.sendRecord();
        try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());
        try std.testing.expectEqual(@as(?recovery.Record, null), fake.recovery_record);
        _ = try request.failed(.{ .kind = .dropped });
        try std.testing.expectEqual(@as(?recovery.Record, null), fake.recovery_record);
        try std.testing.expect(request.sendRecord() == .keep);
    }
}

test "a yield saves a clean record that resumes without a death" {
    defer RequestRecovery.resetClosingForTest();
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = (try request.start(false, null)).?;
        try std.testing.expect(request.sendRecord() == .save);
        try std.testing.expect(request.closeForYield());
        const saved = fake.recovery_record.?;
        try std.testing.expect(!request.closeForYield());
        try std.testing.expect(request.sendRecord() == .keep);
        try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());
        try std.testing.expectEqual(saved, fake.recovery_record.?);
    }
    var probe: recovery.State = .{};
    const plan = recovery.step(&probe, .{ .start = .{ .resume_from = fake.recovery_record.? } }, 0);
    try std.testing.expect(plan.send != null);
}

test "a request reports its record saved from its send until it is closed" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    {
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        _ = (try request.start(false, null)).?;
        try std.testing.expect(!request.recordSaved());
        try std.testing.expect(request.sendRecord() == .save);
        try std.testing.expect(request.recordSaved());
        try std.testing.expect(request.closeForYield());
        try std.testing.expect(!request.recordSaved());
    }

    var no_record = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer no_record.deinit();
    const no_record_deps = no_record.deps();
    var no_record_request = RequestRecovery.init(&no_record_deps, &cancel_flag, .{});
    defer no_record_request.deinit();
    _ = (try no_record_request.start(false, null)).?;
    try std.testing.expect(no_record_request.sendRecord() == .keep);
    try std.testing.expect(!no_record_request.recordSaved());
}

test "a yield whose clean record does not land leaves the request open with its send's record" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    const send_write = request.sendRecord();
    try std.testing.expect(send_write == .save);
    const sent = send_write.save.record;
    fake.recovery_record = sent;
    fake.recovery_record_save_failures = 1;

    try std.testing.expect(!request.closeForYield());
    try std.testing.expect(request.recordSaved());
    try std.testing.expectEqual(sent, fake.recovery_record.?);

    try std.testing.expect(request.closeForYield());
    try std.testing.expect(!request.recordSaved());

    var probe: recovery.State = .{};
    const plan = recovery.step(&probe, .{ .start = .{ .resume_from = fake.recovery_record.? } }, 0);
    try std.testing.expect(plan.send != null);
}

test "a cancelled restart reopens the request and saves its send's record again" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    const send_write = request.sendRecord();
    try std.testing.expect(send_write == .save);
    const sent = send_write.save.record;
    fake.recovery_record = sent;
    try std.testing.expect(request.closeForYield());
    const clean = fake.recovery_record.?;

    try request.reopenAfterYield();
    try std.testing.expect(!std.mem.eql(u8, &clean, &fake.recovery_record.?));
    try std.testing.expectEqual(sent, fake.recovery_record.?);
    try std.testing.expect(request.recordSaved());
}

test "a reopen whose send record does not land fails and keeps the request closed" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    const send_write = request.sendRecord();
    try std.testing.expect(send_write == .save);
    fake.recovery_record = send_write.save.record;
    try std.testing.expect(request.closeForYield());
    const clean = fake.recovery_record.?;

    fake.recovery_record_save_failures = 1;
    try std.testing.expectError(error.RecordNotSaved, request.reopenAfterYield());
    try std.testing.expect(!request.recordSaved());
    try std.testing.expectEqual(clean, fake.recovery_record.?);
}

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

fn yieldedRequest(request: *RequestRecovery) !void {
    _ = (try request.start(false, null)).?;
    try std.testing.expect(request.sendRecord() == .save);
    try std.testing.expect(request.closeForYield());
}

test "each reopen of a held restart while fx closes reopens nothing until the close ends" {
    defer RequestRecovery.resetClosingForTest();
    for ([_]@FieldType(HeldReopen, "kind"){ .after_yield, .rebuild, .cancel }) |kind| {
        var fake = recordingFake();
        defer fake.deinit();
        const deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        try yieldedRequest(&request);
        const clean = fake.recovery_record.?;
        try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());

        var reopen: HeldReopen = .{ .request = &request, .kind = kind };
        try std.testing.expect(try reopen.heldWhileClosing());
        try reopen.result;
        if (kind != .after_yield) try std.testing.expectEqual(clean, fake.recovery_record.?);
    }
}

test "each reopen of a held restart holds when the close comes after it began to take the request's lock" {
    defer RequestRecovery.resetClosingForTest();
    for ([_]@FieldType(HeldReopen, "kind"){ .after_yield, .rebuild, .cancel }) |kind| {
        var fake = recordingFake();
        defer fake.deinit();
        const deps = fake.deps();
        var cancel_flag = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        try yieldedRequest(&request);
        const clean = fake.recovery_record.?;

        var reopen: HeldReopen = .{ .request = &request, .kind = kind };
        try std.testing.expect(try reopen.heldWhenCloseComesFirst());
        try reopen.result;
        if (kind != .after_yield) try std.testing.expectEqual(clean, fake.recovery_record.?);
    }
}

test "a steer that joins a held restart reopens the request and writes nothing" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    try yieldedRequest(&request);
    const clean = fake.recovery_record.?;

    try request.reopenForRebuild();
    try std.testing.expect(!request.isClosed());
    try std.testing.expectEqual(clean, fake.recovery_record.?);
    try std.testing.expect(request.sendRecord() == .save);
}

test "a request that never yielded cannot be reopened" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    _ = (try request.start(false, null)).?;
    try std.testing.expectError(error.NotYielded, request.reopenAfterYield());
    try std.testing.expectError(error.NotYielded, request.reopenForRebuild());
}

test "closing saves a clean record for every request in flight" {
    defer RequestRecovery.resetClosingForTest();
    var main_fake = recordingFake();
    defer main_fake.deinit();
    var subagent_fake = recordingFake();
    defer subagent_fake.deinit();
    var ended_fake = recordingFake();
    defer ended_fake.deinit();
    const main_deps = main_fake.deps();
    const subagent_deps = subagent_fake.deps();
    const ended_deps = ended_fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);

    var main_request = RequestRecovery.init(&main_deps, &cancel_flag, .{});
    defer main_request.deinit();
    _ = (try main_request.start(false, null)).?;
    _ = main_request.sendRecord();
    {
        var ended = RequestRecovery.init(&ended_deps, &cancel_flag, .{});
        defer ended.deinit();
        _ = (try ended.start(false, null)).?;
        _ = ended.sendRecord();
    }
    var subagent_request = RequestRecovery.init(&subagent_deps, &cancel_flag, .{});
    defer subagent_request.deinit();
    _ = (try subagent_request.start(false, null)).?;
    _ = subagent_request.sendRecord();

    try std.testing.expectEqual(@as(usize, 2), RequestRecovery.closeActive());
    for ([_]*const support.FakeAgentRuntimeDeps{ &main_fake, &subagent_fake }) |fake| {
        var probe: recovery.State = .{};
        const plan = recovery.step(&probe, .{ .start = .{ .resume_from = fake.recovery_record.? } }, 0);
        try std.testing.expect(plan.send != null);
    }
    try std.testing.expectEqual(@as(usize, 0), RequestRecovery.closeActive());
}

test "a resumed start at the crash-loop guard sends nothing and ends the request" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);

    var probe: recovery.State = .{};
    const record = recovery.step(&probe, .{ .start = .{} }, 0).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = record, .crashes = 3 }));
    try std.testing.expect(request.stoppedByCrashLoop());
}

test "a request that resumes below the crash-loop guard is not ended as one" {
    var fake = recordingFake();
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);

    var probe: recovery.State = .{};
    const record = recovery.step(&probe, .{ .start = .{} }, 0).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    try std.testing.expectEqual(Send{}, (try request.start(false, .{ .record = record, .crashes = 2 })).?);
    try std.testing.expect(!request.stoppedByCrashLoop());
}

fn quotaRecord() recovery.Record {
    var probe: recovery.State = .{};
    _ = recovery.step(&probe, .{ .start = .{} }, 0);
    return recovery.step(&probe, .{ .failed = .{ .kind = .quota } }, 0).save.?;
}

test "a continue from before a request does not answer the question it starts with" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var continue_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();

    continue_flag.store(true, .seq_cst);
    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = quotaRecord() }));
    try std.testing.expect(!continue_flag.load(.seq_cst));
    try std.testing.expect(recovery.usesAnswer(&request.state, .user_continue));
    try std.testing.expectEqual(@as(u16, 0), request.attempt());
    continue_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
}

test "an Enter as soon as a request's first question shows answers it" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var continue_flag = std.atomic.Value(bool).init(false);
    fake.continue_on_need_user = &continue_flag;
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.continue_flag = &continue_flag;
    defer request.deinit();

    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = quotaRecord() }));
    try std.testing.expect(continue_flag.load(.seq_cst));
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
}

test "a resume that opens on a question reports the try that was cut off" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var probe: recovery.State = .{};
    _ = recovery.step(&probe, .{ .start = .{} }, 0);
    _ = recovery.step(&probe, .{ .failed = .{ .kind = .server } }, 0);
    try std.testing.expect(recovery.step(&probe, .tick, 60_000).send != null);
    const record = recovery.step(&probe, .{ .failed = .{ .kind = .quota } }, 60_000).save.?;
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();

    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = record }));
    try std.testing.expectEqual(@as(u16, 0), request.attempt());
    const asked = fake.route_recovery_statuses.items[0];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.need_user, asked.kind);
    try std.testing.expectEqual(@as(usize, 2), asked.attempt);
    request.endWithError();
    const last = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, last.kind);
    try std.testing.expectEqual(@as(usize, 2), last.attempt);
}

fn signInWaitRecord() recovery.Record {
    var probe: recovery.State = .{};
    _ = recovery.step(&probe, .{ .start = .{} }, 0);
    return recovery.step(&probe, .{ .failed = .{ .kind = .sign_in } }, 0).save.?;
}

test "a sign-in closed before a request does not end the sign-in wait it resumes" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var closed_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = signInWaitRecord() }));
    try std.testing.expect(!closed_flag.load(.seq_cst));
    try std.testing.expect(recovery.usesAnswer(&request.state, .sign_in_closed));
    try std.testing.expectEqual(@as(u16, 0), request.attempt());
    closed_flag.store(true, .seq_cst);
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
}

test "a sign-in that closes as soon as a resumed sign-in wait shows ends that wait" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    var closed_flag = std.atomic.Value(bool).init(false);
    fake.sign_in_closed_on_sign_in_wait = &closed_flag;
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.sign_in_closed_flag = &closed_flag;
    defer request.deinit();

    try std.testing.expectEqual(@as(?Send, null), try request.start(false, .{ .record = signInWaitRecord() }));
    try std.testing.expect(closed_flag.load(.seq_cst));
    try std.testing.expectEqual(Send{}, (try request.waitForSend()).?);
    try std.testing.expectEqual(@as(u16, 1), request.attempt());
}

test "a resend leaves within one wait tick of its jittered deadline" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var below: usize = 0;
    var seed: u64 = 0;
    while (seed < 40) : (seed += 1) {
        var cancel_flag = std.atomic.Value(bool).init(false);
        var request = RequestRecovery.init(&deps, &cancel_flag, .{});
        defer request.deinit();
        request.virtual_now_ms.store(test_epoch_ms + seed * 7_919, .seq_cst);
        _ = try request.start(false, null);
        _ = try request.failed(.{ .kind = .server });
        const failed_at = request.virtual_now_ms.load(.seq_cst);
        _ = (try request.waitForSend()).?;
        const waited = request.virtual_now_ms.load(.seq_cst) - failed_at;
        try std.testing.expect(waited >= 800 and waited <= 1_000 + wait_tick_ms);
        if (waited <= 950) below += 1;
        _ = try request.cancel();
    }
    try std.testing.expect(below >= 10);
}

test "ten thousand failures in a row keep every wait within its cap and never stop retrying" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    defer request.deinit();
    request.virtual_now_ms.store(test_epoch_ms, .seq_cst);
    _ = try request.start(false, null);
    var longest: u64 = 0;
    for (0..10_000) |_| {
        _ = try request.failed(.{ .kind = .server });
        const failed_at = request.virtual_now_ms.load(.seq_cst);
        _ = (try request.waitForSend()) orelse return error.TestExpectedSend;
        const waited = request.virtual_now_ms.load(.seq_cst) - failed_at;
        longest = @max(longest, waited);
        try std.testing.expect(waited <= 30_000 + wait_tick_ms);
    }
    try std.testing.expect(longest >= 24_000);
    _ = try request.cancel();
}

test "a retry budget ends transient retries and emits failed status even on the first failure" {
    var fake = support.FakeAgentRuntimeDeps.init(std.testing.allocator);
    defer fake.deinit();
    const deps = fake.deps();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var request = RequestRecovery.init(&deps, &cancel_flag, .{});
    request.retry_budget_ms = 1_500;
    defer request.deinit();

    _ = try request.start(false, null);
    _ = try request.failed(.{ .kind = .server });
    try std.testing.expect(!request.budgetExhausted());
    _ = (try request.waitForSend()) orelse return error.TestExpectedSend;
    _ = try request.failed(.{ .kind = .server });
    try std.testing.expect(request.budgetExhausted());
    try std.testing.expectEqual(@as(?Send, null), try request.waitForSend());
    request.endWithError();
    const last = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, last.kind);
    try std.testing.expectEqual(@as(?Failure.Kind, .server), last.failure);

    var immediate = RequestRecovery.init(&deps, &cancel_flag, .{});
    immediate.retry_budget_ms = 300_000;
    defer immediate.deinit();
    _ = try immediate.start(false, null);
    _ = try immediate.failed(.{ .kind = .rate_limited, .retry_after_ms = 300_001 });
    try std.testing.expect(immediate.budgetExhausted());
    immediate.endWithError();
    const ended = fake.route_recovery_statuses.items[fake.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.failed, ended.kind);
    try std.testing.expectEqual(@as(?Failure.Kind, .rate_limited), ended.failure);
    try std.testing.expectEqual(@as(usize, 1), ended.attempt);
}
