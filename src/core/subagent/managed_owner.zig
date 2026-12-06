const std = @import("std");
const builtin = @import("builtin");
const testing_allocator = @import("../shared/testing_allocator.zig");
const approval_registry = @import("approval_registry.zig");
const reports = @import("reports.zig");
const authority = @import("authority.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const live_metrics = @import("live_metrics.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const end_test_controls = @import("end_test_controls.zig");
const start_test_controls = @import("start_test_controls.zig");
const publish_test_controls = @import("publish_test_controls.zig");
const permission_request = @import("../permissions/permission_request.zig");
const session_adapter = @import("../session/session_adapter.zig");
const session_codec = @import("../session/session_codec.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const StartResult = enum { started, already_running };
pub const StartError = error{ OutOfMemory, OwnerClosed, ChildUnavailable, ThreadSpawnFailed };
pub const WaitError = error{ OutOfMemory, ChildUnavailable, StateUnavailable };
pub const CancelError = error{ChildUnavailable};

pub const Observation = struct {
    phase: child_state.Phase,
    outcome: ?child_state.Outcome = null,
    failure: ?types.ModelFailureDiagnostic = null,
    metrics: live_metrics.Snapshot = .{},
};

const Slot = struct {
    owner: *Owner,
    child_id: []u8,
    metrics: live_metrics.LiveMetrics = .{},
    cancel: std.atomic.Value(bool) = .init(false),
    shutdown: std.atomic.Value(bool) = .init(false),
    stopped_by_parent: bool = false,
    stopped_by_user: bool = false,
    closed_by_user: bool = false,
    ended: bool = false,
    unstarted: usize = 0,
    begun_messages: usize = 0,
    turn_begun: bool = false,
    ending: bool = false,
    leftovers: std.ArrayList(child_state.ActiveWork) = .empty,
    leftovers_counted: usize = 0,
    leftovers_lost: usize = 0,
    kept_dropped: bool = false,
    continues_yielded: bool = false,
    worker: ?*worker_runtime.WorkerRuntime = null,
    hosted: bool = false,
    work_id: ?[]const u8 = null,
    route_refs: std.atomic.Value(usize) = .init(0),
    route_closed: std.atomic.Value(bool) = .init(false),
    waiters: usize = 0,
    route_changed: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    completion: union(enum) { running, published: Observation, unpublished } = .running,
    done: std.Io.Event = .unset,
};

pub const max_unread_feedback = 64;

pub const FeedbackResult = union(enum) {
    receipt: types.SteeringDelivery,
    waiting,
    stopping,
    starting,
    restarting,
    unavailable,
    cancelled,
    conflict,
    capacity,
};

const Feedback = struct {
    child_id: []u8,
    operation_id: []u8,
    fingerprint: [32]u8,
    receipt: worker_runtime.SteeringReceipt = .{},

    fn create(alloc: Allocator, child_id: []const u8, operation_id: []const u8, fingerprint: [32]u8) !*Feedback {
        const item = try alloc.create(Feedback);
        errdefer alloc.destroy(item);
        const child = try alloc.dupe(u8, child_id);
        errdefer alloc.free(child);
        const operation = try alloc.dupe(u8, operation_id);
        item.* = .{ .child_id = child, .operation_id = operation, .fingerprint = fingerprint, .receipt = .{ .operation_id = operation } };
        return item;
    }

    fn deinit(self: *Feedback, alloc: Allocator) void {
        alloc.free(self.child_id);
        alloc.free(self.operation_id);
        alloc.destroy(self);
    }
};

pub const WorkEnd = struct {
    child_id: []const u8,
    work_id: []const u8,
    outcome: child_state.Outcome,
    failure: ?types.ModelFailureDiagnostic = null,
    report_owed: bool,
    reply: ?[]const u8 = null,
    end: child_state.EndFacts = .{},
    leftovers: []const child_state.ActiveWork = &.{},
    dropped_by_user: usize = 0,
    closed_by_user: bool = false,
    start_held: bool = false,

    pub fn startFailure(self: *const WorkEnd) ?[]const u8 {
        const failure = if (self.failure) |*value| value.view() else return null;
        const prefix = start_failed_code ++ ": ";
        if (!std.mem.startsWith(u8, failure, prefix)) return null;
        return failure[prefix.len..];
    }

    pub fn startMessages(self: *const WorkEnd) usize {
        return self.end.unrun_messages orelse 1;
    }
};

pub const start_failed_code = "start_failed";

pub const EndHook = struct {
    context: *anyopaque,
    end_fn: *const fn (*anyopaque, WorkEnd) bool,
};

pub const ChildCall = struct {
    child_id: []const u8,
    call: live_metrics.Call,
};

pub const Owner = struct {
    alloc: Allocator,
    children: *child_state.V2Children,
    state_store: child_state.Store,
    services: execution.Services,
    authority_resolver: *authority.Resolver,
    approvals: *approval_registry.Registry,
    approval_note: ?struct {
        context: *anyopaque,
        note_fn: *const fn (*anyopaque, []const u8, []const u8, []const u8) bool,
    } = null,
    max_history_turns: usize = 8,
    mutex: std.Io.Mutex = .init,
    waiters_changed: std.Io.Condition = .init,
    start_changes: std.atomic.Value(u32) = .init(0),
    slots: std.ArrayList(*Slot) = .empty,
    feedback: std.ArrayList(*Feedback) = .empty,
    closed: bool = false,
    tree_closed: bool = false,
    quitting: std.atomic.Value(bool) = .init(false),
    on_end: ?EndHook = null,

    fn feedbackReplayLocked(self: *Owner, operation_id: []const u8, fingerprint: [32]u8) ?FeedbackResult {
        for (self.feedback.items) |item| {
            if (!std.mem.eql(u8, item.operation_id, operation_id)) continue;
            return if (std.mem.eql(u8, &item.fingerprint, &fingerprint))
                .{ .receipt = item.receipt.state.load(.seq_cst) }
            else
                .conflict;
        }
        return null;
    }

    pub fn feedbackReplay(self: *Owner, operation_id: []const u8, fingerprint: [32]u8) ?FeedbackResult {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.feedbackReplayLocked(operation_id, fingerprint);
    }

    fn unreadFeedbackLocked(self: *const Owner, child_id: []const u8) usize {
        var count: usize = 0;
        for (self.feedback.items) |item| {
            if (std.mem.eql(u8, item.child_id, child_id) and item.receipt.state.load(.seq_cst) == .queued) count += 1;
        }
        return count;
    }

    fn dropSettledFeedbackLocked(self: *Owner, child_id: []const u8) void {
        var index: usize = 0;
        var dropped: usize = 0;
        while (index < self.feedback.items.len) {
            const item = self.feedback.items[index];
            if (std.mem.eql(u8, item.child_id, child_id) and item.receipt.state.load(.seq_cst) != .queued) {
                _ = self.feedback.swapRemove(index);
                item.deinit(self.alloc);
                dropped += 1;
            } else index += 1;
        }
        if (dropped > 0) debug_trace.eventf("subagent", "feedback_settled_dropped", .{}, "child_id={s} count={d}", .{ child_id, dropped });
    }

    pub fn forgetFeedback(self: *Owner, child_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var index: usize = 0;
        var forgotten: usize = 0;
        while (index < self.feedback.items.len) {
            const item = self.feedback.items[index];
            if (std.mem.eql(u8, item.child_id, child_id)) {
                _ = self.feedback.swapRemove(index);
                item.deinit(self.alloc);
                forgotten += 1;
            } else index += 1;
        }
        if (forgotten > 0) debug_trace.eventf("subagent", "feedback_forgotten", .{}, "child_id={s} count={d}", .{ child_id, forgotten });
    }

    pub fn startChanges(self: *const Owner) u32 {
        return self.start_changes.load(.acquire);
    }

    pub fn noteStartChange(self: *Owner) void {
        _ = self.start_changes.fetchAdd(1, .release);
        io_mod.getIo().futexWake(u32, &self.start_changes.raw, std.math.maxInt(u32));
    }

    pub fn awaitStartChange(self: *Owner, seen: u32, timeout: std.Io.Timeout) void {
        io_mod.getIo().futexWaitTimeout(u32, &self.start_changes.raw, seen, timeout) catch |err| switch (err) {
            error.Canceled => {},
        };
    }

    pub fn steer(
        self: *Owner,
        child_id: []const u8,
        work_id: []const u8,
        operation_id: []const u8,
        fingerprint: [32]u8,
        text: []const u8,
    ) Allocator.Error!FeedbackResult {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return .unavailable;
        if (self.feedbackReplayLocked(operation_id, fingerprint)) |replay| return replay;
        var target: ?*Slot = null;
        for (self.slots.items) |slot| {
            if (std.mem.eql(u8, slot.child_id, child_id)) {
                target = slot;
                break;
            }
        }
        const slot = target orelse {
            const observation = self.observe(child_id) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => .unavailable,
            };
            return if (observation.phase == .running or observation.phase == .awaiting_approval) .unavailable else .waiting;
        };
        if (slot.shutdown.load(.seq_cst) or slot.closed_by_user) return .cancelled;
        if (slot.completion != .running) return if (slot.completion == .published) .waiting else .unavailable;
        if (slot.stopped_by_parent or slot.stopped_by_user) return .stopping;
        if (slot.cancel.load(.seq_cst)) return .cancelled;
        const attached = slot.work_id orelse return .starting;
        if (!std.mem.eql(u8, attached, work_id)) return .waiting;
        const worker = slot.worker orelse return .waiting;
        if (!worker.isProcessing()) return .starting;
        if (self.unreadFeedbackLocked(child_id) >= max_unread_feedback) return .capacity;
        try self.feedback.ensureUnusedCapacity(self.alloc, 1);
        const item = try Feedback.create(self.alloc, child_id, operation_id, fingerprint);
        var accepted = false;
        defer if (!accepted) item.deinit(self.alloc);
        const prompt = worker_runtime.QueuedPrompt{
            .prompt = try self.alloc.dupe(u8, text),
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = .ask,
            .history = &.{},
            .grants = &.{},
            .steering_receipt = &item.receipt,
            .author = .parent,
        };
        defer if (!accepted) {
            item.receipt.state.store(.not_applied, .seq_cst);
            worker_runtime.freeQueuedPrompt(self.alloc, prompt);
        };
        accepted = worker.admitActiveSteering(self.alloc, prompt) catch |err| switch (err) {
            error.ReceiverRestarting => {
                debug_trace.logf("subagent", "event=steer_refused reason=upgrade_restart child_id={s} work_id={s}", .{ child_id, work_id });
                return .restarting;
            },
            else => |other| return other,
        };
        if (!accepted) return .waiting;
        if (worker.parent_may_continue.swap(false, .seq_cst)) worker.requestRecoveryContinue();
        self.feedback.appendAssumeCapacity(item);
        debug_trace.eventf("subagent", "feedback_queued", .{}, "child_id={s} work_id={s} operation={s}", .{ child_id, work_id, operation_id });
        return .{ .receipt = .queued };
    }

    pub fn hasRunningChild(self: *Owner, child_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (std.mem.eql(u8, slot.child_id, child_id)) return slot.completion == .running;
        }
        return false;
    }

    pub fn currentCalls(self: *Owner, alloc: Allocator) ![]const ChildCall {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var calls: std.ArrayList(ChildCall) = .empty;
        for (self.slots.items) |slot| {
            if (slot.completion != .running) continue;
            const call = slot.metrics.currentCall() orelse continue;
            try calls.append(alloc, .{ .child_id = try alloc.dupe(u8, slot.child_id), .call = call });
        }
        return calls.items;
    }

    pub fn noteCall(self: *Owner, child_id: []const u8, call_id: []const u8, label: ?[]const u8, now_ms: i64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion != .running) return;
            if (label) |text| slot.metrics.callStarted(call_id, text, now_ms) else slot.metrics.callEnded(call_id);
            return;
        }
    }

    pub const UserWaiting = struct {
        child_id: []const u8,
        wait: worker_runtime.WorkerRuntime.UserWait,
    };

    pub fn userWaits(self: *Owner, alloc: Allocator) Allocator.Error![]const UserWaiting {
        var waits: std.ArrayList(UserWaiting) = .empty;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            const worker = slot.worker orelse continue;
            const waiting_for = worker.userWait() orelse continue;
            try waits.append(alloc, .{ .child_id = try alloc.dupe(u8, slot.child_id), .wait = waiting_for });
        }
        return waits.items;
    }

    pub fn start(self: *Owner, child_id: []const u8, unstarted: usize) StartError!StartResult {
        return self.startSlot(child_id, unstarted, false);
    }

    pub fn startContinue(self: *Owner, child_id: []const u8) StartError!StartResult {
        return self.startSlot(child_id, 0, true);
    }

    fn startSlot(
        self: *Owner,
        child_id: []const u8,
        unstarted: usize,
        continues_yielded: bool,
    ) StartError!StartResult {
        if (comptime builtin.single_threaded) return error.ThreadSpawnFailed;
        start_attempt: while (true) {
            const finished = blk: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                if (self.closed) return error.OwnerClosed;
                for (self.slots.items, 0..) |slot, index| {
                    if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
                    if (slot.completion == .running and slot.ending) {
                        self.waiters_changed.waitUncancelable(io_mod.getIo(), &self.mutex);
                        continue :start_attempt;
                    }
                    if (slot.completion == .running) return .already_running;
                    if (slot.waiters != 0) {
                        self.waiters_changed.waitUncancelable(io_mod.getIo(), &self.mutex);
                        continue :start_attempt;
                    }
                    break :blk self.slots.swapRemove(index);
                }
                self.dropSettledFeedbackLocked(child_id);
                const slot = try self.alloc.create(Slot);
                errdefer self.alloc.destroy(slot);
                slot.* = .{
                    .owner = self,
                    .child_id = try self.alloc.dupe(u8, child_id),
                    .unstarted = unstarted,
                    .continues_yielded = continues_yielded,
                };
                errdefer self.alloc.free(slot.child_id);
                try self.slots.append(self.alloc, slot);
                errdefer _ = self.slots.pop();
                if (start_test_controls.spawnFails()) return error.ThreadSpawnFailed;
                slot.thread = std.Thread.spawn(.{}, slotMain, .{slot}) catch
                    return error.ThreadSpawnFailed;
                return .started;
            };
            destroySlot(self, finished);
        }
    }

    pub fn wait(
        self: *Owner,
        child_id: []const u8,
        duration: std.Io.Clock.Duration,
    ) WaitError!Observation {
        self.mutex.lockUncancelable(io_mod.getIo());
        var slot: ?*Slot = null;
        for (self.slots.items) |candidate| {
            if (std.mem.eql(u8, candidate.child_id, child_id)) {
                slot = candidate;
                break;
            }
        }
        const active = slot orelse {
            self.mutex.unlock(io_mod.getIo());
            return self.observe(child_id);
        };
        active.waiters += 1;
        self.mutex.unlock(io_mod.getIo());
        active.done.waitTimeout(io_mod.getIo(), .{ .duration = duration }) catch |err| switch (err) {
            error.Timeout, error.Canceled => {},
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        const unpublished = active.completion == .unpublished;
        var observation: WaitError!Observation = switch (active.completion) {
            .published => |completed| completed,
            .unpublished => error.StateUnavailable,
            .running => self.observe(child_id),
        };
        if (observation) |*observed| observed.metrics = active.metrics.snapshot() else |_| {}
        active.waiters -= 1;
        self.waiters_changed.broadcast(io_mod.getIo());
        const reaped = !self.closed and self.takeCompletedSlotLocked(active);
        self.mutex.unlock(io_mod.getIo());
        if (reaped) destroySlot(self, active);
        if (unpublished) return error.StateUnavailable;
        return observation;
    }

    pub fn markNext(self: *Owner, child_id: []const u8, messages: usize) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id) or slot.completion != .running) continue;
            self.dropSettledFeedbackLocked(slot.child_id);
            slot.cancel.store(false, .seq_cst);
            slot.stopped_by_parent = false;
            slot.stopped_by_user = false;
            slot.closed_by_user = false;
            slot.continues_yielded = false;
            slot.ended = false;
            slot.unstarted = messages;
            slot.turn_begun = false;
        }
    }

    pub fn startInFlight(self: *Owner) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (slot.completion == .running and !slot.ended and !slot.turn_begun) return true;
        }
        return false;
    }

    pub fn markEnding(self: *Owner, child_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (std.mem.eql(u8, slot.child_id, child_id) and slot.completion == .running) slot.ending = true;
        }
    }

    pub fn closeTree(self: *Owner) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.tree_closed = true;
    }

    pub fn treeClosed(self: *Owner) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.tree_closed;
    }

    pub fn hostsTurns(self: *const Owner) bool {
        return self.services.bind_fn != null;
    }

    pub const TurnWorkEnd = struct { report_owed: bool, end: child_state.EndFacts };

    pub const StoppedBy = enum { none, parent, user };

    pub fn finishTurnWork(
        self: *Owner,
        child_id: []const u8,
        work_id: []const u8,
        outcome: child_state.Outcome,
        started_by: reports.StartedBy,
        stopped_by: StoppedBy,
    ) TurnWorkEnd {
        const cause: ?child_state.Cause = if (stopped_by == .parent) null else self.cancelCause(outcome, stopped_by == .user) orelse
            if (outcome == .cancelled and started_by == .user) .user_stop else null;
        const end: child_state.EndFacts = .{ .started_by = started_by, .cause = cause };
        return .{ .report_owed = self.finish(child_id, work_id, outcome, null, stopped_by == .parent, end).report_owed, .end = end };
    }

    pub const UnstartedEnd = struct {
        work_id: []u8,
        report_owed: bool,
        end: child_state.EndFacts,

        pub fn deinit(self: UnstartedEnd, alloc: Allocator) void {
            alloc.free(self.work_id);
        }
    };

    pub fn endUnstarted(
        self: *Owner,
        child_id: []const u8,
        expected_work_id: ?[]const u8,
        err: anyerror,
        owes_report: bool,
        messages: usize,
    ) ?UnstartedEnd {
        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = self.state_store.load(self.alloc) catch |load_err| {
            unstartedFailure(child_id, expected_work_id, "state_load", load_err);
            return null;
        };
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse {
            unstartedFailure(child_id, expected_work_id, "child_missing", error.ChildUnavailable);
            return null;
        };
        const active = child.active orelse {
            unstartedFailure(child_id, expected_work_id, "no_active_work", error.StaleWork);
            return null;
        };
        if (expected_work_id) |expected| if (!std.mem.eql(u8, expected, active.id)) {
            unstartedFailure(child_id, expected_work_id, "other_active_work", error.StaleWork);
            return null;
        };
        const work_id = self.alloc.dupe(u8, active.id) catch |alloc_err| {
            unstartedFailure(child_id, expected_work_id orelse active.id, "work_id", alloc_err);
            return null;
        };
        const owed = owes_report and !self.tree_closed and reports.reportable(child.report_rule, active.started_by, .failed, false);
        const end: child_state.EndFacts = if (owed) .{ .started_by = active.started_by, .unrun_messages = messages } else .{};
        registry.finishWithReport(self.alloc, child_id, work_id, .failed, execution.failureDiagnosticValue(start_failed_code, @errorName(err)), owed, end) catch |finish_err| {
            unstartedFailure(child_id, work_id, "state_finish", finish_err);
            self.alloc.free(work_id);
            return null;
        };
        self.state_store.save(self.alloc, registry) catch |save_err| {
            unstartedFailure(child_id, work_id, "state_save", save_err);
            self.alloc.free(work_id);
            return null;
        };
        return .{ .work_id = work_id, .report_owed = owed, .end = end };
    }

    pub fn noteUserStop(self: *Owner, child_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion == .running) {
                slot.stopped_by_user = true;
                self.noteStartChange();
            }
            return;
        }
    }

    pub fn noteQuitting(self: *Owner) void {
        self.quitting.store(true, .seq_cst);
    }

    fn cancelCause(self: *const Owner, outcome: child_state.Outcome, stopped_by_user: bool) ?child_state.Cause {
        if (outcome != .cancelled) return null;
        if (stopped_by_user) return .user_stop;
        if (self.quitting.load(.seq_cst)) return .fx_quit;
        return null;
    }

    pub fn closeByUser(self: *Owner, child_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion != .running) return false;
            if (slot.ended) return false;
            slot.stopped_by_user = true;
            slot.closed_by_user = true;
            slot.cancel.store(true, .seq_cst);
            stopTurn(slot, .cancel);
            return true;
        }
        return false;
    }

    pub fn stop(self: *Owner, child_id: []const u8) ?usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion != .running) return null;
            if (slot.ended) return null;
            slot.stopped_by_parent = true;
            slot.cancel.store(true, .seq_cst);
            stopTurn(slot, .cancel);
            const unread: usize = if (slot.worker) |worker| worker.dropParentSteering(self.alloc) else 0;
            const held = slot.unstarted + takeKeptLocked(slot);
            slot.unstarted = 0;
            return unread + held;
        }
        return null;
    }

    pub fn takeDropped(self: *Owner, child_id: []const u8) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id) or slot.completion != .running) continue;
            return takeKeptLocked(slot);
        }
        return 0;
    }

    pub fn handOverLeftovers(self: *Owner, child_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id) or slot.completion != .running) continue;
            if (slot.kept_dropped) return false;
            slot.leftovers_counted = slot.leftovers.items.len;
            return true;
        }
        return true;
    }

    pub fn takeLostLeftovers(self: *Owner, child_id: []const u8) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id) or slot.completion != .running) continue;
            const lost = slot.leftovers_lost;
            slot.leftovers_lost = 0;
            return lost;
        }
        return 0;
    }

    pub fn cancel(self: *Owner, child_id: []const u8) CancelError!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
            if (slot.completion != .running) return;
            slot.cancel.store(true, .seq_cst);
            stopTurn(slot, .cancel);
            return;
        }
        return error.ChildUnavailable;
    }

    pub fn cancelAndJoin(self: *Owner, child_id: []const u8) void {
        self.stopAndJoin(child_id, .cancelled);
    }

    pub fn interruptApprovalWaits(self: *Owner) usize {
        var waiting: std.ArrayList([]u8) = .empty;
        defer {
            for (waiting.items) |child_id| self.alloc.free(child_id);
            waiting.deinit(self.alloc);
        }
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            for (self.slots.items) |slot| {
                if (slot.completion != .running) continue;
                const worker = slot.worker orelse continue;
                if (!worker.permissionWaiting()) continue;
                const child_id = self.alloc.dupe(u8, slot.child_id) catch continue;
                waiting.append(self.alloc, child_id) catch {
                    self.alloc.free(child_id);
                    continue;
                };
            }
        }
        for (waiting.items) |child_id| self.stopAndJoin(child_id, .interrupted);
        return waiting.items.len;
    }

    fn stopAndJoin(self: *Owner, child_id: []const u8, end: enum { cancelled, interrupted }) void {
        const slot = blk: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            for (self.slots.items) |candidate| {
                if (!std.mem.eql(u8, candidate.child_id, child_id)) continue;
                if (candidate.completion == .running) {
                    candidate.cancel.store(true, .seq_cst);
                    if (end == .interrupted) candidate.shutdown.store(true, .seq_cst);
                    stopTurn(candidate, .shutdown);
                }
                candidate.waiters += 1;
                break :blk candidate;
            }
            return;
        };
        debug_trace.eventf("subagent", "steering_child_join_started", .{}, "child_id={s}", .{child_id});
        if (slot.thread) |thread| {
            thread.join();
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        slot.thread = null;
        slot.waiters -= 1;
        self.waiters_changed.broadcast(io_mod.getIo());
        const unpublished = slot.completion == .unpublished;
        const reaped = self.takeCompletedSlotLocked(slot);
        self.mutex.unlock(io_mod.getIo());
        if (reaped) destroySlot(self, slot);
        if (unpublished) debugFailure(child_id, "cancel_join", error.StateUnavailable);
        debug_trace.eventf("subagent", "steering_child_join_finished", .{}, "child_id={s}", .{child_id});
    }

    pub fn recoverInterrupted(self: *Owner) !void {
        var observed = try self.state_store.load(self.alloc);
        defer observed.deinit(self.alloc);
        if (observed.children.len == 0) return;

        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = try self.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const generation = registry.generation;
        registry.interruptActive(self.alloc);
        if (registry.generation != generation) try self.state_store.save(self.alloc, registry);
    }

    pub fn deinit(self: *Owner) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.closed = true;
        self.noteStartChange();
        for (self.slots.items) |slot| {
            slot.shutdown.store(true, .seq_cst);
            slot.cancel.store(true, .seq_cst);
            stopTurn(slot, .shutdown);
        }
        self.mutex.unlock(io_mod.getIo());

        for (self.slots.items) |slot| {
            joinSlot(self, slot);
        }
        for (self.slots.items) |slot| {
            destroySlot(self, slot);
        }
        self.slots.deinit(self.alloc);
        for (self.feedback.items) |item| item.deinit(self.alloc);
        self.feedback.deinit(self.alloc);
        self.* = undefined;
    }

    fn takeCompletedSlotLocked(self: *Owner, slot: *Slot) bool {
        for (self.slots.items, 0..) |candidate, candidate_index| {
            if (candidate == slot and candidate.completion != .running and candidate.waiters == 0) {
                _ = self.slots.swapRemove(candidate_index);
                return true;
            }
        }
        return false;
    }

    fn observe(self: *Owner, child_id: []const u8) WaitError!Observation {
        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = self.state_store.load(self.alloc) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StateUnavailable,
        };
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        return .{ .phase = child.phase, .outcome = child.last_outcome, .failure = child.last_failure };
    }

    fn phaseTransition(
        raw: *anyopaque,
        child_id: []const u8,
        work_id: []const u8,
        phase: child_state.Phase,
    ) !void {
        const self: *Owner = @ptrCast(@alignCast(raw));
        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = try self.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        const active = child.active orelse return error.StaleWork;
        if (!std.mem.eql(u8, active.id, work_id)) return error.StaleWork;
        child.phase = phase;
        registry.generation +|= 1;
        try self.state_store.save(self.alloc, registry);
    }

    const Finished = struct { observation: ?Observation, report_owed: bool };

    fn finish(
        self: *Owner,
        child_id: []const u8,
        work_id: []const u8,
        outcome: child_state.Outcome,
        failure: ?types.ModelFailureDiagnostic,
        stopped_by_parent: bool,
        end: child_state.EndFacts,
    ) Finished {
        var lock = self.state_store.acquireLock();
        defer lock.release();
        var registry = self.state_store.load(self.alloc) catch |err| {
            debugFailure(child_id, "state_load", err);
            return .{ .observation = null, .report_owed = false };
        };
        defer registry.deinit(self.alloc);
        const rule = if (registry.findById(child_id)) |child| child.report_rule else .final;
        const owed = !self.tree_closed and reports.reportable(rule, end.started_by, outcome, stopped_by_parent);
        registry.finishWithReport(self.alloc, child_id, work_id, outcome, failure, owed, end) catch |err| {
            debugFailure(child_id, "state_finish", err);
            return .{ .observation = null, .report_owed = false };
        };
        self.state_store.save(self.alloc, registry) catch |err| {
            debugFailure(child_id, "state_save", err);
            return .{ .observation = null, .report_owed = false };
        };
        const child = registry.findById(child_id) orelse return .{ .observation = null, .report_owed = owed };
        return .{ .observation = .{ .phase = child.phase, .outcome = child.last_outcome, .failure = child.last_failure }, .report_owed = owed };
    }
};

fn joinSlot(owner: *Owner, slot: *Slot) void {
    const thread = slot.thread orelse return;
    thread.join();
    owner.mutex.lockUncancelable(io_mod.getIo());
    slot.thread = null;
    owner.mutex.unlock(io_mod.getIo());
}

fn destroySlot(owner: *Owner, slot: *Slot) void {
    joinSlot(owner, slot);
    owner.mutex.lockUncancelable(io_mod.getIo());
    while (slot.waiters != 0) owner.waiters_changed.waitUncancelable(io_mod.getIo(), &owner.mutex);
    owner.mutex.unlock(io_mod.getIo());
    std.debug.assert(slot.route_refs.load(.seq_cst) == 0);
    freeLeftovers(owner.alloc, slot);
    owner.alloc.free(slot.child_id);
    owner.alloc.destroy(slot);
}

const SlotFreeWatch = struct {
    backing: Allocator,
    mutex: std.Io.Mutex = .init,
    freed: [4]usize = @splat(0),
    freed_count: usize = 0,
    first_freed: std.Io.Event = .unset,

    fn allocator(self: *SlotFreeWatch) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SlotFreeWatch = @ptrCast(@alignCast(raw));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SlotFreeWatch = @ptrCast(@alignCast(raw));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SlotFreeWatch = @ptrCast(@alignCast(raw));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SlotFreeWatch = @ptrCast(@alignCast(raw));
        if (memory.len == @sizeOf(Slot)) {
            self.mutex.lockUncancelable(io_mod.getIo());
            if (self.freed_count < self.freed.len) {
                self.freed[self.freed_count] = @intFromPtr(memory.ptr);
                self.freed_count += 1;
            }
            self.mutex.unlock(io_mod.getIo());
            self.first_freed.set(io_mod.getIo());
        }
        self.backing.rawFree(memory, alignment, ret_addr);
    }

    fn wasFreed(self: *SlotFreeWatch, slot: *const Slot) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.freed[0..self.freed_count]) |address| {
            if (address == @intFromPtr(slot)) return true;
        }
        return false;
    }
};

const TeardownTest = struct {
    watch: *SlotFreeWatch,
    checks: std.atomic.Value(usize) = .init(0),
    listed_freed: std.atomic.Value(usize) = .init(0),

    fn slotMain(self: *TeardownTest, slot: *Slot, last: bool) void {
        const owner = slot.owner;
        while (!slot.cancel.load(.seq_cst)) io_mod.sleep(std.time.ns_per_ms);
        if (last) self.countListedFreed(owner);
        owner.markEnding(slot.child_id);
        owner.mutex.lockUncancelable(io_mod.getIo());
        slot.completion = .unpublished;
        slot.done.set(io_mod.getIo());
        owner.waiters_changed.broadcast(io_mod.getIo());
        owner.noteStartChange();
        owner.mutex.unlock(io_mod.getIo());
    }

    fn countListedFreed(self: *TeardownTest, owner: *Owner) void {
        self.watch.first_freed.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(50) } }) catch {};
        owner.mutex.lockUncancelable(io_mod.getIo());
        defer owner.mutex.unlock(io_mod.getIo());
        for (owner.slots.items) |slot| {
            if (self.watch.wasFreed(slot)) _ = self.listed_freed.fetchAdd(1, .seq_cst);
        }
        _ = self.checks.fetchAdd(1, .seq_cst);
    }
};

test "closing the owner frees no slot that another slot's thread can still reach" {
    _ = io_mod.getIo();
    var watch = SlotFreeWatch{ .backing = std.testing.allocator };
    const alloc = watch.allocator();
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    var fixture = TeardownTest{ .watch = &watch };
    var closed = false;
    defer if (!closed) owner.deinit();
    for ([_][]const u8{ "child-1", "child-2" }, 0..) |name, index| {
        const slot = try alloc.create(Slot);
        slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, name) };
        try owner.slots.append(alloc, slot);
        slot.thread = try std.Thread.spawn(.{}, TeardownTest.slotMain, .{ &fixture, slot, index == 1 });
    }

    closed = true;
    owner.deinit();
    try std.testing.expectEqual(@as(usize, 1), fixture.checks.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), fixture.listed_freed.load(.seq_cst));
}

test "a cancelled work's cause is the user's stop, else fx's quit, else unknown" {
    var owner = Owner{ .alloc = std.testing.allocator, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const none: ?child_state.Cause = null;
    try std.testing.expectEqual(none, owner.cancelCause(.cancelled, false));
    try std.testing.expectEqual(@as(?child_state.Cause, .user_stop), owner.cancelCause(.cancelled, true));
    try std.testing.expectEqual(none, owner.cancelCause(.completed, true));
    owner.noteQuitting();
    try std.testing.expectEqual(@as(?child_state.Cause, .fx_quit), owner.cancelCause(.cancelled, false));
    try std.testing.expectEqual(@as(?child_state.Cause, .user_stop), owner.cancelCause(.cancelled, true));
    try std.testing.expectEqual(none, owner.cancelCause(.interrupted, false));
}

test "child feedback deduplicates operations and bounds queued receipts" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);
    defer {
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(worker.beginDirectProcessing(7));
    const fingerprint: [32]u8 = @splat(1);
    try std.testing.expect((try owner.steer("child", "previous-work", "first", fingerprint, "same text")) == .waiting);
    try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
    try std.testing.expect(owner.feedbackReplay("first", fingerprint) == null);
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "first", fingerprint, "same text")).receipt);
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "first", fingerprint, "same text")).receipt);
    try std.testing.expect((try owner.steer("child", "work", "first", @as([32]u8, @splat(2)), "different")) == .conflict);
    try std.testing.expectEqual(@as(usize, 1), worker.queuedPromptCount());
    for (1..64) |index| {
        const id = try alloc.print("feedback-{d}", .{index});
        defer alloc.free(id);
        try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", id, fingerprint, "same text")).receipt);
    }
    try std.testing.expect((try owner.steer("child", "work", "overflow", fingerprint, "same text")) == .capacity);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const result = try worker.takeSteeringBoundaryInto(alloc, arena.allocator(), 7, .model);
    try std.testing.expectEqual(@as(usize, 64), result.continue_turn.len);
    for (result.continue_turn) |message| try std.testing.expectEqual(worker_runtime.MessageAuthor.parent, message.author);
    try std.testing.expectEqual(types.SteeringDelivery.applied, owner.feedbackReplay("first", fingerprint).?.receipt);
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "after-read", fingerprint, "same text")).receipt);
    try std.testing.expectEqual(types.SteeringDelivery.applied, owner.feedbackReplay("feedback-63", fingerprint).?.receipt);
}

test "child feedback counts each child's unread messages alone, and a close forgets them" {
    const alloc = std.testing.allocator;
    var first_worker = worker_runtime.WorkerRuntime{};
    var second_worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    for ([_][]const u8{ "first", "second" }, [_]*worker_runtime.WorkerRuntime{ &first_worker, &second_worker }) |child_id, worker| {
        const slot = try alloc.create(Slot);
        slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, child_id), .worker = worker, .work_id = "work" };
        try owner.slots.append(alloc, slot);
    }
    defer {
        for (owner.slots.items) |slot| slot.worker = null;
        first_worker.deinit(alloc);
        second_worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(first_worker.beginDirectProcessing(1));
    try std.testing.expect(second_worker.beginDirectProcessing(2));
    const fingerprint: [32]u8 = @splat(1);
    for (0..max_unread_feedback) |index| {
        const id = try alloc.print("first-{d}", .{index});
        defer alloc.free(id);
        try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("first", "work", id, fingerprint, "text")).receipt);
    }
    try std.testing.expect((try owner.steer("first", "work", "first-full", fingerprint, "text")) == .capacity);
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("second", "work", "second-0", fingerprint, "text")).receipt);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    _ = try first_worker.takeSteeringBoundaryInto(alloc, arena.allocator(), 1, .model);
    owner.slots.items[0].worker = null;
    owner.forgetFeedback("first");
    try std.testing.expect(owner.feedbackReplay("first-0", fingerprint) == null);
    try std.testing.expectEqual(@as(usize, 1), owner.feedback.items.len);
    try std.testing.expect(owner.feedbackReplay("second-0", fingerprint) != null);
}

test "a work whose turn has not begun answers starting until its worker processes the turn" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = null, .work_id = null };
    try owner.slots.append(alloc, slot);
    defer {
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    const fingerprint: [32]u8 = @splat(1);

    try std.testing.expect((try owner.steer("child", "work", "before-attach", fingerprint, "text")) == .starting);
    slot.work_id = "work";
    slot.worker = &worker;
    try std.testing.expect((try owner.steer("child", "work", "before-begin", fingerprint, "text")) == .starting);
    try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());

    try std.testing.expect(worker.beginDirectProcessing(1));
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "after-begin", fingerprint, "text")).receipt);

    slot.worker = null;
    try std.testing.expect((try owner.steer("child", "work", "no-worker", fingerprint, "text")) == .waiting);
    slot.worker = &worker;

    slot.completion = .{ .published = .{ .phase = .finished, .outcome = .cancelled } };
    try std.testing.expect((try owner.steer("child", "work", "after-end", fingerprint, "text")) == .waiting);
}

test "a turn that begins on a starting work's worker wakes a message waiting for it at once" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);
    worker.watchTurnBegins(&owner.start_changes);
    defer {
        worker.watchTurnBegins(null);
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    const fingerprint: [32]u8 = @splat(1);
    const limit_ms = 5_000;

    const seen = owner.startChanges();
    try std.testing.expect((try owner.steer("child", "work", "before-begin", fingerprint, "text")) == .starting);
    const Begin = struct {
        fn run(on: *worker_runtime.WorkerRuntime) void {
            _ = on.beginDirectProcessing(1);
        }
    };
    const thread = try std.Thread.spawn(.{}, Begin.run, .{&worker});
    defer thread.join();
    const asked_ms = io_mod.milliTimestamp();
    owner.awaitStartChange(seen, .{ .duration = .{ .raw = .fromMilliseconds(limit_ms), .clock = .awake } });
    const waited_ms = io_mod.milliTimestamp() - asked_ms;
    if (waited_ms >= limit_ms / 2) {
        std.debug.print("the wait for the turn's begin took {d} ms: nothing signalled it\n", .{waited_ms});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "after-begin", fingerprint, "text")).receipt);
}

test "a work's start is in flight from the host's choice until its turn begins or its end is saved" {
    const alloc = std.testing.allocator;
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .unstarted = 1 };
    try owner.slots.append(alloc, slot);
    defer owner.deinit();

    try std.testing.expect(owner.startInFlight());
    try std.testing.expect(hostedTurnBegins(slot));
    try std.testing.expect(owner.startInFlight());
    hostedTurnTaken(slot);
    try std.testing.expect(!owner.startInFlight());

    slot.ended = true;
    try std.testing.expect(!owner.startInFlight());
    owner.markNext("child", 1);
    try std.testing.expect(owner.startInFlight());
    slot.cancel.store(true, .seq_cst);
    try std.testing.expect(!hostedTurnBegins(slot));
    try std.testing.expect(owner.startInFlight());
    slot.ended = true;
    try std.testing.expect(!owner.startInFlight());
}

test "a steer into a child whose restart was asked is refused and never queued" {
    const alloc = std.testing.allocator;
    var phase: worker_runtime.RestartPhase = .{};
    var worker = worker_runtime.WorkerRuntime{ .restart_phase = &phase };
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);
    defer {
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    const fingerprint: [32]u8 = @splat(1);
    try std.testing.expect(worker.beginDirectProcessing(1));

    phase.ask();
    worker.noteRestartAsked();
    try std.testing.expect((try owner.steer("child", "work", "during-restart", fingerprint, "steer text")) == .restarting);
    try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
    try std.testing.expectEqual(@as(usize, 0), owner.feedback.items.len);

    _ = phase.takeBack();
    worker.noteRestartCancelled();
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("child", "work", "after-cancel", fingerprint, "steer text")).receipt);
}

test "a stopped turn that is still ending takes no message, and its stop counts the unread ones once" {
    const alloc = std.testing.allocator;
    var parent_worker = worker_runtime.WorkerRuntime{};
    var user_worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    for ([_][]const u8{ "parent-stopped", "user-stopped" }, [_]*worker_runtime.WorkerRuntime{ &parent_worker, &user_worker }) |child_id, worker| {
        const slot = try alloc.create(Slot);
        slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, child_id), .worker = worker, .work_id = "work" };
        try owner.slots.append(alloc, slot);
    }
    defer {
        for (owner.slots.items) |slot| slot.worker = null;
        parent_worker.deinit(alloc);
        user_worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(parent_worker.beginDirectProcessing(1));
    try std.testing.expect(user_worker.beginDirectProcessing(2));
    const fingerprint: [32]u8 = @splat(1);

    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer("parent-stopped", "work", "unread", fingerprint, "text")).receipt);
    try std.testing.expectEqual(@as(?usize, 1), owner.stop("parent-stopped"));
    try std.testing.expectEqual(@as(?usize, 0), owner.stop("parent-stopped"));
    try std.testing.expect((try owner.steer("parent-stopped", "work", "after-stop", fingerprint, "text")) == .stopping);
    try std.testing.expectEqual(@as(usize, 0), parent_worker.queuedPromptCount());

    owner.noteUserStop("user-stopped");
    try std.testing.expect((try owner.steer("user-stopped", "work", "after-user-stop", fingerprint, "text")) == .stopping);
    try std.testing.expectEqual(@as(usize, 0), user_worker.queuedPromptCount());

    owner.slots.items[0].completion = .{ .published = .{ .phase = .finished, .outcome = .cancelled } };
    try std.testing.expect((try owner.steer("parent-stopped", "work", "after-end", fingerprint, "text")) == .waiting);
    try std.testing.expectEqual(@as(?usize, null), owner.stop("parent-stopped"));
}

test "a stop counts a message the owner lost before it kept it" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
    try owner.slots.append(alloc, slot);
    defer {
        for (owner.slots.items) |item| item.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(worker.beginDirectProcessing(1));
    slot.leftovers_lost = 1;
    try std.testing.expectEqual(@as(?usize, 1), owner.stop("child"));
    try std.testing.expectEqual(@as(usize, 0), slot.leftovers_lost);
}

fn checkFeedbackAllocation(alloc: Allocator) !void {
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer {
        for (owner.slots.items) |slot| slot.worker = null;
        worker.deinit(alloc);
    }
    {
        const slot = try alloc.create(Slot);
        errdefer alloc.destroy(slot);
        slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = "work" };
        errdefer alloc.free(slot.child_id);
        try owner.slots.append(alloc, slot);
    }
    try std.testing.expect(worker.beginDirectProcessing(1));
    const result = try owner.steer("child", "work", "message", @as([32]u8, @splat(1)), "feedback");
    try std.testing.expectEqual(types.SteeringDelivery.queued, result.receipt);
}

test "child feedback allocation failure preserves ownership" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkFeedbackAllocation, .{});
}

fn slotMain(slot: *Slot) void {
    const owner = slot.owner;
    while (true) {
        const outcome = runOne(slot);
        defer outcome.deinit(owner.alloc);
        if (end_test_controls.runArmed()) end_test_controls.holdAfterRun(slot.child_id, false);
        if (end_test_controls.armed()) {
            const stopped_by: ?[]const u8 = blk: {
                owner.mutex.lockUncancelable(io_mod.getIo());
                defer owner.mutex.unlock(io_mod.getIo());
                break :blk if (slot.stopped_by_parent) "parent" else if (slot.stopped_by_user) "user" else null;
            };
            if (stopped_by) |by| end_test_controls.holdStoppedEnd(slot.child_id, by);
        }
        owner.mutex.lockUncancelable(io_mod.getIo());
        slot.continues_yielded = false;
        const end: child_state.EndFacts = .{
            .started_by = outcome.started_by,
            .unrun_messages = outcome.unrun_messages,
            .cause = if (slot.closed_by_user and (outcome.outcome == .cancelled or outcome.outcome == .completed))
                .user_close
            else
                owner.cancelCause(outcome.outcome, slot.stopped_by_user),
        };
        const finished = owner.finish(slot.child_id, outcome.work_id, outcome.outcome, outcome.failure, slot.stopped_by_parent, end);
        slot.ended = true;
        slot.unstarted = 0;
        const closing = owner.closed or slot.shutdown.load(.seq_cst);
        const closed_by_user = slot.closed_by_user;
        var dropped_by_user: usize = 0;
        if (slot.stopped_by_parent or slot.stopped_by_user or closing or owner.tree_closed or owner.quitting.load(.seq_cst)) {
            if (slot.stopped_by_user) dropped_by_user = slot.leftovers.items.len - slot.leftovers_counted + slot.leftovers_lost;
            if (slot.leftovers_lost > 0 and !slot.stopped_by_user) debug_trace.logf("mailbox", "lost messages uncounted child={s} count={d}: the stopped work's end dropped them", .{ slot.child_id, slot.leftovers_lost });
            slot.leftovers_lost = 0;
            dropLeftovers(owner.alloc, slot, "stopped");
        }
        owner.mutex.unlock(io_mod.getIo());
        if (end_test_controls.runArmed()) end_test_controls.holdAfterRun(slot.child_id, true);
        const next = if (owner.on_end) |hook| hook.end_fn(hook.context, .{
            .child_id = slot.child_id,
            .work_id = outcome.work_id,
            .outcome = outcome.outcome,
            .failure = outcome.failure,
            .report_owed = finished.report_owed,
            .end = end,
            .leftovers = slot.leftovers.items,
            .dropped_by_user = dropped_by_user,
            .closed_by_user = closed_by_user,
        }) else false;
        publish_test_controls.holdPublish(slot.child_id);
        owner.mutex.lockUncancelable(io_mod.getIo());
        freeLeftovers(owner.alloc, slot);
        if (next and !closing and !owner.closed and !slot.shutdown.load(.seq_cst)) {
            std.debug.assert(!slot.ended);
            slot.metrics.reset();
            owner.mutex.unlock(io_mod.getIo());
            continue;
        }
        slot.completion = if (finished.observation) |value| .{ .published = value } else .unpublished;
        slot.done.set(io_mod.getIo());
        owner.waiters_changed.broadcast(io_mod.getIo());
        owner.noteStartChange();
        owner.mutex.unlock(io_mod.getIo());
        return;
    }
}

const OneOutcome = struct {
    work_id: []u8,
    started_by: reports.StartedBy = .parent,
    outcome: child_state.Outcome,
    failure: ?types.ModelFailureDiagnostic = null,
    unrun_messages: ?usize = null,

    fn deinit(self: OneOutcome, alloc: Allocator) void {
        alloc.free(self.work_id);
    }
};

fn runOne(slot: *Slot) OneOutcome {
    const owner = slot.owner;
    var snapshot = loadRunSnapshot(owner, slot.child_id) catch |err| {
        debugFailure(slot.child_id, "run_snapshot", err);
        return fallbackOutcome(owner.alloc, "unknown", .failed);
    };
    defer snapshot.deinit(owner.alloc);
    const work_id = owner.alloc.dupe(u8, snapshot.active.id) catch
        return fallbackOutcome(owner.alloc, "unknown", .failed);
    var result = runOneSnapshot(slot, &snapshot, work_id);
    result.started_by = snapshot.active.started_by;
    return result;
}

fn runOneSnapshot(slot: *Slot, snapshot: *const RunSnapshot, work_id: []u8) OneOutcome {
    const owner = slot.owner;
    const continues_yielded = blk: {
        owner.mutex.lockUncancelable(io_mod.getIo());
        defer owner.mutex.unlock(io_mod.getIo());
        break :blk slot.continues_yielded;
    };

    const hosted = owner.hostsTurns();
    var child: ?OpenChild = if (hosted) null else OpenChild.open(owner, slot.child_id, snapshot.instructions) catch |err|
        return failedOutcome(work_id, "session_resume", err);
    defer if (child) |*value| value.close(owner.alloc);
    var turn = if (child) |*value| value.turn(owner.alloc, owner.max_history_turns) catch |err|
        return failedOutcome(work_id, "turn_initialization", err) else execution.TurnContext.initHosted(owner.alloc, owner.max_history_turns);
    defer turn.deinit();
    var hosted_preferences: ?session_codec.DurableSessionPreferences = if (child == null)
        readChildPreferences(owner, slot.child_id) catch |err| return failedOutcome(work_id, "preferences", err)
    else
        null;
    defer if (hosted_preferences) |*value| value.deinit(owner.alloc);
    turn.live_authority = owner.authority_resolver;
    turn.approval_registry = owner.approvals;
    turn.child_id = slot.child_id;
    turn.child_name = if (snapshot.name.len > 0) snapshot.name else null;
    turn.child_purpose = if (snapshot.purpose.len > 0) snapshot.purpose else null;
    turn.active_work_id = snapshot.active.id;
    turn.phase_context = owner;
    turn.phase_fn = Owner.phaseTransition;
    turn.begin_context = slot;
    turn.begin_fn = hostedTurnBegins;
    turn.taken_fn = hostedTurnTaken;
    if (snapshot.active.started_by == .parent) {
        if (owner.approval_note) |hook| {
            turn.approval_note_context = hook.context;
            turn.approval_note_fn = hook.note_fn;
        }
    }
    turn.live_metrics = &slot.metrics;
    owner.services.bind(&turn, &slot.cancel) catch |err| return if (err == error.Cancelled) .{
        .work_id = work_id,
        .outcome = .cancelled,
    } else failedOutcome(work_id, "hosted_agent", err);
    if (start_test_controls.armed()) start_test_controls.holdStart(slot.child_id, &slot.cancel);
    owner.mutex.lockUncancelable(io_mod.getIo());
    turn.workerRuntime().watchTurnBegins(&owner.start_changes);
    slot.worker = turn.workerRuntime();
    slot.route_closed.store(false, .seq_cst);
    slot.hosted = turn.hosted_worker != null;
    if (!slot.hosted) {
        slot.unstarted = 0;
        slot.turn_begun = true;
    }
    slot.begun_messages = 0;
    slot.work_id = turn.active_work_id;
    owner.noteStartChange();
    if (slot.cancel.load(.seq_cst)) stopTurn(slot, .shutdown);
    owner.mutex.unlock(io_mod.getIo());
    turn.approval_worker_route = workerRoute(slot);
    defer detachWorker(slot, &snapshot.active);

    var work_for_message = snapshot.active;
    if (continues_yielded) work_for_message.message = @constCast("");
    var message = work_for_message.queuedMessage(
        owner.alloc,
        owner.state_store.parent_id,
        if (child) |*value| value.session.childInstructions() else snapshot.instructions,
    ) catch |err| return failedOutcome(work_id, "message_preparation", err);
    if (continues_yielded) message.continues_yielded = true;
    defer message.deinit(owner.alloc);
    const admission = owner.services.capture(owner.alloc, .{
        .child_id = slot.child_id,
        .parent_id = owner.state_store.parent_id,
        .source_id = owner.state_store.parent_id,
        .preferences = turnPreferencesForDurable(if (child) |*value| value.preferences else hosted_preferences.?),
    }) catch |err| return if (err == error.Cancelled) .{
        .work_id = work_id,
        .outcome = .cancelled,
    } else admissionFailure(owner, work_id, slot.child_id, err);
    @import("../shared/debug_trace.zig").logf(
        "subagent",
        "child turn admitted child_id={s} work_id={s} provider={s} model={s} effort={s}",
        .{
            slot.child_id,
            work_id,
            @tagName(admission.provider),
            admission.model,
            admission.effort.label(),
        },
    );
    var owned_admission = admission;
    defer owned_admission.deinit(owner.alloc);
    const result = owner.services.run(
        &turn,
        message,
        admission,
        &slot.cancel,
    ) catch |err| {
        if (err == error.ReceiverRestarting) return refusedStart(slot, work_id, err);
        const outcome: child_state.Outcome = if (interruptedByTeardown(slot))
            .interrupted
        else if (slot.cancel.load(.seq_cst) or err == error.Cancelled)
            .cancelled
        else
            .failed;
        return .{
            .work_id = work_id,
            .outcome = outcome,
            .failure = if (outcome == .failed)
                turn.failureDiagnostic() orelse execution.failureDiagnosticValue("agent_execution", @errorName(err))
            else
                null,
        };
    };
    if (interruptedByTeardown(slot)) return .{
        .work_id = work_id,
        .outcome = .interrupted,
    };
    if (slot.cancel.load(.seq_cst)) return .{
        .work_id = work_id,
        .outcome = .cancelled,
    };
    return .{
        .work_id = work_id,
        .outcome = switch (result) {
            .completed => .completed,
            .awaiting_approval, .paused => .interrupted,
        },
    };
}

fn interruptedByTeardown(slot: *Slot) bool {
    if (!slot.shutdown.load(.seq_cst)) return false;
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    return !owner.tree_closed;
}

pub fn readChildPreferences(owner: *Owner, child_id: []const u8) !session_codec.DurableSessionPreferences {
    const children = owner.children;
    return children.parent.store.childPreferences(owner.alloc, child_id) catch |err| switch (err) {
        error.NotFound => (try newChildSeed(owner, children, child_id)).preferences,
        else => return err,
    };
}

fn newChildSeed(owner: *Owner, children: *child_state.V2Children, child_id: []const u8) !child_state.V2Children.ChildSeed {
    return (try children.seedFor(owner.alloc, child_id)) orelse blk: {
        debug_trace.logf("subagent", "child seed unavailable child_id={s} using=parent_preferences", .{child_id});
        break :blk .{
            .preferences = try children.parent.currentPreferences(owner.alloc),
            .language = types.ConversationLanguage.default(),
        };
    };
}

pub fn openChildForAgent(owner: *Owner, child_id: []const u8) !*session_adapter.Session {
    const instructions = try childInstructions(owner, child_id);
    defer if (instructions.len > 0) owner.alloc.free(instructions);
    var opened = try OpenChild.open(owner, child_id, instructions);
    opened.preferences.deinit(owner.alloc);
    return opened.session;
}

fn childInstructions(owner: *Owner, child_id: []const u8) ![]u8 {
    var lock = owner.state_store.acquireLock();
    defer lock.release();
    var registry = try owner.state_store.load(owner.alloc);
    defer registry.deinit(owner.alloc);
    const child = registry.findById(child_id) orelse return error.ChildUnavailable;
    return if (child.instructions().len == 0) &.{} else try owner.alloc.dupe(u8, child.instructions());
}

const OpenChild = struct {
    session: *session_adapter.Session,
    preferences: session_codec.DurableSessionPreferences,

    fn open(owner: *Owner, child_id: []const u8, instructions: []const u8) !OpenChild {
        const children = owner.children;
        var seed = try newChildSeed(owner, children, child_id);
        defer seed.preferences.deinit(owner.alloc);
        const session = try session_adapter.Session.openChild(
            owner.alloc,
            children.parent.store,
            children.parent.id(),
            child_id,
            children.workspace,
            .{
                .preferences = seed.preferences,
                .language = seed.language,
                .permission_state = .{},
                .instructions = instructions,
            },
        );
        errdefer session.close();
        return .{ .session = session, .preferences = try session.currentPreferences(owner.alloc) };
    }

    fn close(self: *OpenChild, alloc: Allocator) void {
        self.preferences.deinit(alloc);
        self.session.close();
    }

    fn turn(self: *OpenChild, alloc: Allocator, max_history_turns: usize) !execution.TurnContext {
        return execution.TurnContext.init(alloc, self.session, max_history_turns);
    }
};

fn workerRoute(slot: *Slot) approval_registry.WorkerRoute {
    return .{
        .context = slot,
        .submit_fn = submitWorkerApproval,
        .cancel_fn = cancelWorkerApproval,
        .pin_fn = pinWorkerRoute,
        .release_fn = releaseWorkerRoute,
    };
}

fn submitWorkerApproval(
    raw: *anyopaque,
    request_id: u64,
    response: permission_request.OwnedPermissionResponse,
    commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    const worker = slot.worker orelse {
        var owned = response;
        owned.deinit();
        return .no_pending;
    };
    return worker.submitPermissionResponseAfterCommit(
        request_id,
        response,
        commit,
    );
}

fn cancelWorkerApproval(raw: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    if (slot.worker) |worker| worker.cancelApprovalTurn();
}

fn pinWorkerRoute(raw: *anyopaque) bool {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    if (slot.route_closed.load(.seq_cst)) return false;
    _ = slot.route_refs.fetchAdd(1, .seq_cst);
    return true;
}

fn releaseWorkerRoute(raw: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    std.debug.assert(slot.route_refs.load(.seq_cst) > 0);
    if (slot.route_refs.fetchSub(1, .seq_cst) == 1) slot.route_changed.broadcast(io_mod.getIo());
}

fn keepLeftovers(alloc: Allocator, slot: *Slot, worker: *worker_runtime.WorkerRuntime, active: *const child_state.ActiveWork) void {
    const taken = worker.takeLeftoverMessages(alloc);
    slot.leftovers_lost += worker.takeLostSteering();
    defer {
        for (taken) |item| item.deinit(alloc);
        alloc.free(taken);
    }
    for (taken) |item| {
        var work = leftoverWork(alloc, active, item) catch {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=out_of_memory", .{ slot.child_id, item.operation_id });
            slot.leftovers_lost += 1;
            continue;
        };
        slot.leftovers.append(alloc, work) catch {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=out_of_memory", .{ slot.child_id, item.operation_id });
            slot.leftovers_lost += 1;
            work.deinit(alloc);
        };
    }
}

fn leftoverWork(alloc: Allocator, active: *const child_state.ActiveWork, item: worker_runtime.WorkerRuntime.LeftoverMessage) !child_state.ActiveWork {
    var work = try active.clone(alloc);
    errdefer work.deinit(alloc);
    const id = try alloc.dupe(u8, item.operation_id);
    errdefer alloc.free(id);
    const message = try alloc.dupe(u8, item.text);
    alloc.free(work.id);
    alloc.free(work.message);
    work.id = id;
    work.message = message;
    work.request_fingerprint = @splat(0);
    work.created_at_ms = io_mod.milliTimestamp();
    return work;
}

fn dropLeftovers(alloc: Allocator, slot: *Slot, reason: []const u8) void {
    if (debug_trace.isScopeEnabled("mailbox")) {
        for (slot.leftovers.items) |work| {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ slot.child_id, work.id, reason });
        }
    }
    freeLeftovers(alloc, slot);
}

fn takeKeptLocked(slot: *Slot) usize {
    const kept = slot.leftovers.items.len - slot.leftovers_counted;
    const lost = slot.leftovers_lost;
    slot.leftovers_lost = 0;
    if (kept > 0) {
        slot.leftovers_counted = slot.leftovers.items.len;
        slot.kept_dropped = true;
    }
    return kept + lost;
}

fn freeLeftovers(alloc: Allocator, slot: *Slot) void {
    if (slot.leftovers_lost > 0) debug_trace.logf("mailbox", "lost messages unreported child={s} count={d}: nothing took the count", .{ slot.child_id, slot.leftovers_lost });
    slot.leftovers_lost = 0;
    for (slot.leftovers.items) |*work| work.deinit(alloc);
    slot.leftovers.clearAndFree(alloc);
    slot.leftovers_counted = 0;
    slot.kept_dropped = false;
}

fn detachWorker(slot: *Slot, active: *const child_state.ActiveWork) void {
    const owner = slot.owner;
    slot.route_closed.store(true, .seq_cst);
    const dropped = owner.approvals.invalidateChild(slot.child_id) catch |err| blk: {
        debugFailure(slot.child_id, "approval_invalidate", err);
        break :blk 0;
    };
    if (dropped > 0) debug_trace.logf("subagent", "approval requests dropped child={s} count={d} reason=worker_detached", .{ slot.child_id, dropped });
    owner.mutex.lockUncancelable(io_mod.getIo());
    while (slot.route_refs.load(.seq_cst) > 0) {
        slot.route_changed.waitUncancelable(io_mod.getIo(), &owner.mutex);
    }
    if (slot.worker) |worker| {
        keepLeftovers(owner.alloc, slot, worker, active);
        worker.watchTurnBegins(null);
    }
    slot.worker = null;
    slot.hosted = false;
    slot.work_id = null;
    owner.noteStartChange();
    owner.mutex.unlock(io_mod.getIo());
}

fn hostedTurnBegins(raw: *anyopaque) bool {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    if (slot.cancel.load(.seq_cst)) return false;
    slot.begun_messages = slot.unstarted;
    slot.unstarted = 0;
    return true;
}

fn hostedTurnTaken(raw: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    slot.turn_begun = true;
}

fn stopTurn(slot: *Slot, how: enum { cancel, shutdown }) void {
    slot.owner.noteStartChange();
    const worker = slot.worker orelse return;
    if (slot.hosted) return worker.requestTurnCancel();
    switch (how) {
        .cancel => worker.requestCancel(),
        .shutdown => worker.requestShutdown(),
    }
}

const RunSnapshot = struct {
    active: child_state.ActiveWork,
    instructions: []u8,
    name: []u8,
    purpose: []u8,

    fn deinit(self: *RunSnapshot, alloc: Allocator) void {
        self.active.deinit(alloc);
        if (self.instructions.len > 0) alloc.free(self.instructions);
        if (self.name.len > 0) alloc.free(self.name);
        if (self.purpose.len > 0) alloc.free(self.purpose);
        self.* = undefined;
    }
};

fn loadRunSnapshot(owner: *Owner, child_id: []const u8) !RunSnapshot {
    var lock = owner.state_store.acquireLock();
    defer lock.release();
    var registry = try owner.state_store.load(owner.alloc);
    defer registry.deinit(owner.alloc);
    const child = registry.findById(child_id) orelse return error.ChildUnavailable;
    const active = child.active orelse return error.ChildUnavailable;
    const owned_active = try active.clone(owner.alloc);
    errdefer {
        var value = owned_active;
        value.deinit(owner.alloc);
    }
    const instructions: []u8 = if (child.instructions().len == 0)
        &.{}
    else
        try owner.alloc.dupe(u8, child.instructions());
    errdefer if (instructions.len > 0) owner.alloc.free(instructions);
    const name: []u8 = if (child.agentName()) |value| try owner.alloc.dupe(u8, value) else &.{};
    errdefer if (name.len > 0) owner.alloc.free(name);
    const purpose: []u8 = if (child.purpose) |value| try owner.alloc.dupe(u8, value) else &.{};
    return .{
        .active = owned_active,
        .instructions = instructions,
        .name = name,
        .purpose = purpose,
    };
}

pub fn turnPreferencesForDurable(
    preferences: session_codec.DurableSessionPreferences,
) execution.TurnPreferences {
    return .{
        .provider = preferences.provider,
        .model = preferences.model,
        .effort = preferences.effort,
        .ultrafast_mode = preferences.ultrafast_mode,
    };
}

test "resumed child turn preferences preserve explicit ultrafast disable" {
    const enabled = turnPreferencesForDurable(.{
        .model = @constCast("child"),
        .effort = .auto,
        .fast_mode = false,
        .ultrafast_mode = true,
    });
    const disabled = turnPreferencesForDurable(.{
        .model = @constCast("child"),
        .effort = .auto,
        .fast_mode = false,
        .ultrafast_mode = false,
    });
    try std.testing.expect(enabled.ultrafast_mode);
    try std.testing.expect(!disabled.ultrafast_mode);
}

fn refusedStart(slot: *Slot, work_id: []u8, err: anyerror) OneOutcome {
    const messages = blk: {
        slot.owner.mutex.lockUncancelable(io_mod.getIo());
        defer slot.owner.mutex.unlock(io_mod.getIo());
        break :blk slot.begun_messages;
    };
    debug_trace.eventf("mailbox", "start_refused", .{}, "child={s} work_id={s} messages={d} error={s}", .{ slot.child_id, work_id, messages, @errorName(err) });
    return .{
        .work_id = work_id,
        .outcome = .failed,
        .failure = execution.failureDiagnosticValue(start_failed_code, @errorName(err)),
        .unrun_messages = messages,
    };
}

fn fallbackOutcome(alloc: Allocator, work_id: []const u8, outcome: child_state.Outcome) OneOutcome {
    return .{
        .work_id = alloc.dupe(u8, work_id) catch &.{},
        .outcome = outcome,
    };
}

pub const profile_unavailable_code = "profile_unavailable";

const profile_next_step = "Restore the profile, or close this subagent and start a new one, which loses its conversation";

fn admissionFailure(owner: *Owner, work_id: []u8, child_id: []const u8, err: anyerror) OneOutcome {
    const found = owner.authority_resolver.profileFailure(owner.alloc, child_id) catch null;
    const message = found orelse return failedOutcome(work_id, "admission", err);
    defer owner.alloc.free(message);
    return .{
        .work_id = work_id,
        .outcome = .failed,
        .failure = profileUnavailableFailure(message),
    };
}

fn profileUnavailableFailure(reason: []const u8) types.ModelFailureDiagnostic {
    var buffer: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
    const room = buffer.len -| profile_unavailable_code.len -| 4 -| profile_next_step.len;
    const cut = text_utils.utf8PrefixByBytes(reason, room);
    const why = if (text_utils.isTerminalSafe(cut)) cut else "its profile could not be loaded";
    const detail = std.mem.print(&buffer, "{s}; {s}", .{ why, profile_next_step }) catch profile_next_step;
    return execution.failureDiagnosticValue(profile_unavailable_code, detail);
}

fn failedOutcome(work_id: []u8, stage: []const u8, err: anyerror) OneOutcome {
    return .{
        .work_id = work_id,
        .outcome = .failed,
        .failure = execution.failureDiagnosticValue(stage, @errorName(err)),
    };
}

fn unstartedFailure(child_id: []const u8, work_id: ?[]const u8, stage: []const u8, err: anyerror) void {
    debug_trace.logf(
        "subagent",
        "failed start could not be ended child_id={s} work_id={s} stage={s} err={s}: the work may still be marked running in the registry, and the child may refuse messages until fx restarts",
        .{ child_id, work_id orelse "unknown", stage, @errorName(err) },
    );
}

test "an admission that failed for the child's profile names the profile, and any other names only its stage" {
    const alloc = std.testing.allocator;
    var cache: authority.ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
    defer cache.deinit();
    try std.testing.expectError(error.HostAuthorityUnavailable, cache.get("kid", "reviewer", null));
    var resolver: authority.Resolver = .{ .children = undefined, .host = undefined, .profiles = &cache };
    var owner = Owner{ .alloc = alloc, .children = undefined, .state_store = undefined, .services = undefined, .authority_resolver = &resolver, .approvals = undefined };

    const named = admissionFailure(&owner, try alloc.dupe(u8, "work-1"), "kid", error.AdmissionFailed);
    defer named.deinit(alloc);
    try std.testing.expectEqual(child_state.Outcome.failed, named.outcome);
    try std.testing.expectEqualStrings(
        "profile_unavailable: no profile named 'reviewer'. Profiles: agent, main; Restore the profile, or close this subagent and start a new one, which loses its conversation",
        named.failure.?.view(),
    );
    try std.testing.expect(!std.mem.endsWith(u8, named.failure.?.view(), "."));

    const plain = admissionFailure(&owner, try alloc.dupe(u8, "work-2"), "other", error.AdmissionFailed);
    defer plain.deinit(alloc);
    try std.testing.expectEqualStrings("admission: AdmissionFailed", plain.failure.?.view());
}

fn debugFailure(child_id: []const u8, stage: []const u8, err: anyerror) void {
    @import("../shared/debug_trace.zig").logf(
        "subagent",
        "managed child state update failed child_id={s} stage={s} err={s}",
        .{ child_id, stage, @errorName(err) },
    );
}

test "managed owner cancellation join wakes pending permission" {
    try testCancellationJoin(.pending, .cancel);
}

test "managed owner cancellation join stops late permission registration" {
    try testCancellationJoin(.before_permission, .cancel);
}

test "managed owner cancellation join reaches worker attached after cancellation" {
    try testCancellationJoin(.before_attachment, .cancel);
}

test "managed owner interrupts a turn that waits on an approval, which ends the work interrupted" {
    try testCancellationJoin(.pending, .interrupt);
}

const JoinEnd = enum { cancel, interrupt };

const CancellationJoinTest = struct {
    owner: *Owner,
    slot: *Slot,
    start: std.Io.Event = .unset,
    entered: std.Io.Event = .unset,
    permission: std.Io.Event = .unset,
    registered: std.Io.Event = .unset,
    returned: std.Io.Event = .unset,
    finish: std.Io.Event = .unset,
    turn: ?*execution.TurnContext = null,
    request_id: u64 = 0,
    decision: ?types.ToolPermissionDecision = null,
    effects: usize = 0,
    commits: usize = 0,
    end: JoinEnd = .cancel,
    interrupted: usize = 0,

    fn childMain(self: *@This()) void {
        self.start.waitUncancelable(io_mod.getIo());
        slotMain(self.slot);
    }

    fn joinMain(self: *@This()) void {
        switch (self.end) {
            .cancel => self.owner.cancelAndJoin("child"),
            .interrupt => self.interrupted = self.owner.interruptApprovalWaits(),
        }
    }

    fn capture(_: ?*anyopaque, alloc: Allocator, request: execution.CaptureRequest) execution.ServiceError!domain.AdmissionSnapshot {
        return domain.captureAdmission(alloc, .{
            .parent_id = request.parent_id,
            .source_id = request.source_id,
            .model = request.preferences.model,
            .effort = request.preferences.effort,
        }) catch return error.AdmissionFailed;
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, _: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.turn = turn;
        defer {
            self.returned.set(io_mod.getIo());
            self.finish.waitUncancelable(io_mod.getIo());
        }
        const worker = turn.workerRuntime();
        worker.worker_mutex.lockUncancelable(io_mod.getIo());
        worker.worker_processing = true;
        worker.worker_mutex.unlock(io_mod.getIo());
        self.entered.set(io_mod.getIo());
        self.permission.waitUncancelable(io_mod.getIo());
        var response = worker.requestPermissionBlockingObserved(
            turn.alloc,
            .{ .label = "review child action" },
            null,
            .{ .context = self, .observe_fn = observe },
        ) catch return error.ProviderFailed;
        defer response.deinit();
        self.decision = response.decision;
        if (cancel.load(.seq_cst) or worker.isCancelRequested()) return error.Cancelled;
        self.effects += 1;
        return .completed;
    }

    fn observe(raw: *anyopaque, _: *worker_runtime.WorkerRuntime, request: permission_request.PermissionRequest) error{ OutOfMemory, PermissionRegistrationFailed, PermissionCapacityExceeded }!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const turn = self.turn.?;
        Owner.phaseTransition(self.owner, "child", "work", .awaiting_approval) catch
            return error.PermissionRegistrationFailed;
        self.owner.approvals.registerTool("approval", "child", "parent", "work", request, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, &.{}, turn.approval_worker_route.?, 1) catch
            return error.PermissionRegistrationFailed;
        self.request_id = request.id;
        self.registered.set(io_mod.getIo());
    }

    fn commit(raw: *anyopaque) worker_runtime.WorkerRuntime.PermissionCommitError!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.commits += 1;
    }

    fn rescue(self: *@This()) void {
        self.owner.mutex.lockUncancelable(io_mod.getIo());
        defer self.owner.mutex.unlock(io_mod.getIo());
        self.slot.cancel.store(true, .seq_cst);
        stopTurn(self.slot, .shutdown);
    }

    fn wait(event: *std.Io.Event) !void {
        try event.waitTimeout(io_mod.getIo(), .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(1000),
        } });
    }
};

fn testCancellationJoin(timing: enum { pending, before_permission, before_attachment }, end: JoinEnd) !void {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const state_store = parent.stateStore();
    {
        var registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendOneOff(alloc, "child", .{
            .id = @constCast("work"),
            .message = @constCast("child request"),
            .created_at_ms = 1,
        });
        try state_store.save(alloc, registry);
    }
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = &parent.children,
        .state_store = state_store,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child") };
    try owner.slots.append(alloc, slot);
    var fixture = CancellationJoinTest{ .owner = &owner, .slot = slot, .end = end };
    owner.services = .{ .context = &fixture, .capture_fn = CancellationJoinTest.capture, .run_fn = CancellationJoinTest.run };
    slot.thread = try std.Thread.spawn(.{}, CancellationJoinTest.childMain, .{&fixture});
    errdefer {
        fixture.start.set(io_mod.getIo());
        fixture.permission.set(io_mod.getIo());
        fixture.finish.set(io_mod.getIo());
    }
    if (timing != .before_attachment) {
        fixture.start.set(io_mod.getIo());
        try CancellationJoinTest.wait(&fixture.entered);
    }
    if (timing == .pending) {
        fixture.permission.set(io_mod.getIo());
        try CancellationJoinTest.wait(&fixture.registered);
    }
    var rescued = false;
    {
        const joiner = try std.Thread.spawn(.{}, CancellationJoinTest.joinMain, .{&fixture});
        var route_pinned = false;
        const route = workerRoute(slot);
        defer joiner.join();
        defer {
            fixture.rescue();
            fixture.start.set(io_mod.getIo());
            fixture.permission.set(io_mod.getIo());
            fixture.finish.set(io_mod.getIo());
            if (route_pinned) route.release_fn(route.context);
        }
        var cancelled = false;
        for (0..1000) |_| {
            owner.mutex.lockUncancelable(io_mod.getIo());
            cancelled = slot.cancel.load(.seq_cst);
            owner.mutex.unlock(io_mod.getIo());
            if (cancelled) break;
            io_mod.sleep(std.time.ns_per_ms);
        }
        try std.testing.expect(cancelled);
        fixture.start.set(io_mod.getIo());
        try CancellationJoinTest.wait(&fixture.entered);
        route_pinned = route.pin_fn(route.context);
        try std.testing.expect(route_pinned);
        fixture.permission.set(io_mod.getIo());
        rescued = if (CancellationJoinTest.wait(&fixture.returned)) |_| false else |_| blk: {
            fixture.rescue();
            try CancellationJoinTest.wait(&fixture.returned);
            break :blk true;
        };
        try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), fixture.decision);
        for ([_]types.ToolPermissionDecision{ .once, .deny }) |decision| {
            try std.testing.expectEqual(worker_runtime.PermissionSubmissionResult.no_pending, try route.submit_fn(
                route.context,
                fixture.request_id,
                permission_request.OwnedPermissionResponse.init(alloc, decision, null),
                .{ .context = &fixture, .commit_fn = CancellationJoinTest.commit },
            ));
        }
        try std.testing.expectEqual(@as(usize, 0), fixture.commits);
        try std.testing.expectEqual(end == .interrupt, slot.shutdown.load(.seq_cst));
        fixture.finish.set(io_mod.getIo());
        for (0..1000) |_| {
            if (approvals.pendingRevision() >= 2) break;
            io_mod.sleep(std.time.ns_per_ms);
        }
        try std.testing.expectEqual(@as(u64, 2), approvals.pendingRevision());
        owner.mutex.lockUncancelable(io_mod.getIo());
        const retained = slot.worker != null and slot.route_refs.load(.seq_cst) == 1 and slot.completion == .running;
        owner.mutex.unlock(io_mod.getIo());
        try std.testing.expect(retained);
    }
    try std.testing.expectEqual(@as(usize, 0), fixture.effects);
    try std.testing.expectEqual(@as(usize, 0), owner.slots.items.len);
    const observation = try owner.observe("child");
    try std.testing.expectEqual(if (end == .interrupt) child_state.Outcome.interrupted else child_state.Outcome.cancelled, observation.outcome.?);
    try std.testing.expectEqual(if (end == .interrupt) @as(usize, 1) else 0, fixture.interrupted);
    try std.testing.expect(observation.failure == null);
    var pending = try approvals.firstPendingRequest(alloc, "parent");
    defer if (pending) |*request| request.deinit(alloc);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(false, rescued);
}

test "subagent failure to publish completion returns state unavailable instead of waiting" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{
        .owner = &owner,
        .child_id = try alloc.dupe(u8, "child"),
        .completion = .unpublished,
    };
    try owner.slots.append(alloc, slot);
    const Waiter = struct {
        owner: *Owner,
        result: ?WaitError = null,
        fn run(self: *@This()) void {
            _ = self.owner.wait("child", .{ .clock = .awake, .raw = .fromSeconds(30) }) catch |err| {
                self.result = err;
                return;
            };
        }
    };
    var waiter = Waiter{ .owner = &owner };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    var joined = false;
    defer if (!joined) {
        slot.done.set(io_mod.getIo());
        thread.join();
    };
    var pinned = false;
    for (0..1000) |_| {
        owner.mutex.lockUncancelable(io_mod.getIo());
        pinned = slot.waiters == 1;
        const reaped = if (pinned) owner.takeCompletedSlotLocked(slot) else false;
        owner.mutex.unlock(io_mod.getIo());
        try std.testing.expect(!reaped);
        if (pinned) break;
        io_mod.sleep(std.time.ns_per_ms);
    }
    try std.testing.expect(pinned);
    slot.done.set(io_mod.getIo());
    thread.join();
    joined = true;
    try std.testing.expectEqual(@as(?WaitError, error.StateUnavailable), waiter.result);
    try std.testing.expectEqual(@as(usize, 0), owner.slots.items.len);
}

test "subagent wait returns its completed observation after the registry advances" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    try registry.appendPersistent(alloc, "child", "reviewer", "", .{ .id = @constCast("old-work"), .message = @constCast("old task"), .created_at_ms = 1 });
    try registry.finish(alloc, "child", "old-work", .completed, null);
    _ = try registry.startPersistentWork(alloc, "reviewer", null, .{ .id = @constCast("new-work"), .message = @constCast("new task"), .created_at_ms = 2 });
    try store.save(alloc, registry);
    var owner = Owner{ .alloc = alloc, .children = &parent.children, .state_store = store, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .completion = .{ .published = .{ .phase = .idle, .outcome = .completed } } };
    try owner.slots.append(alloc, slot);
    slot.done.set(io_mod.getIo());
    const observed = try owner.wait("child", .{ .clock = .awake, .raw = .fromMilliseconds(1) });
    try std.testing.expectEqual(child_state.Phase.idle, observed.phase);
    try std.testing.expectEqual(@as(?child_state.Outcome, .completed), observed.outcome);
    const current = try owner.observe("child");
    try std.testing.expectEqual(child_state.Phase.running, current.phase);
}

test "a leftover the owner cannot keep is counted as lost" {
    const alloc = testing_allocator.no_resize;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var receipt = worker_runtime.SteeringReceipt{ .operation_id = "op-8" };
        var approvals = approval_registry.Registry{ .alloc = alloc };
        defer approvals.deinit();
        var owner = Owner{
            .alloc = failing.allocator(),
            .children = undefined,
            .state_store = undefined,
            .services = undefined,
            .authority_resolver = undefined,
            .approvals = &approvals,
        };
        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        try std.testing.expect(worker.beginDirectProcessing(1));
        const steering = worker_runtime.QueuedPrompt{
            .prompt = try alloc.dupe(u8, "from the parent"),
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = .ask,
            .history = &.{},
            .grants = &.{},
            .steering_receipt = &receipt,
            .author = .parent,
        };
        try std.testing.expect(try worker.admitActiveSteering(alloc, steering));

        var slot = Slot{
            .owner = &owner,
            .child_id = try alloc.dupe(u8, "child"),
            .worker = &worker,
        };
        defer alloc.free(slot.child_id);
        defer {
            for (slot.leftovers.items) |*work| work.deinit(failing.allocator());
            slot.leftovers.deinit(failing.allocator());
        }
        const active = child_state.ActiveWork{ .id = @constCast("work"), .message = @constCast(""), .created_at_ms = 0 };
        detachWorker(&slot, &active);
        try std.testing.expectEqual(@as(usize, 1), slot.leftovers.items.len + slot.leftovers_lost);
        if (!failing.has_induced_failure) break;
    }
}

test "worker detach invalidates approval routes before worker deinit" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    worker.worker_processing = true;
    worker.pending_permission_waiting = true;
    worker.pending_permission_request_shared =
        try permission_request.OwnedPermissionRequest.dupe(
            alloc,
            .{ .id = 9, .label = "review" },
        );
    var slot = Slot{
        .owner = &owner,
        .child_id = try alloc.dupe(u8, "child"),
        .worker = &worker,
    };
    defer alloc.free(slot.child_id);
    const route = workerRoute(&slot);
    try approvals.registerTool(
        "approval",
        "child",
        "root",
        "work",
        .{ .id = 9, .label = "review" },
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        &.{},
        route,
        1,
    );

    const active = child_state.ActiveWork{ .id = @constCast("work"), .message = @constCast(""), .created_at_ms = 0 };
    detachWorker(&slot, &active);
    try std.testing.expect(slot.worker == null);
    var pending = try approvals.firstPendingRequest(alloc, "root");
    defer if (pending) |*request| request.deinit(alloc);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(
        worker_runtime.PermissionSubmissionResult.no_pending,
        try route.submit_fn(
            route.context,
            9,
            permission_request.OwnedPermissionResponse.init(alloc, .deny, null),
            null,
        ),
    );
}

const ContinueSlotTest = struct {
    alloc: Allocator,
    owner: *Owner,
    cancel_run: bool = false,
    runs: usize = 0,
    continues: [2]bool = .{ false, false },
    contents: [2][]u8 = .{ &.{}, &.{} },
    ends: [2]WorkEndSummary = .{ .{}, .{} },
    end_count: usize = 0,

    const WorkEndSummary = struct {
        report_owed: bool = false,
        end: child_state.EndFacts = .{},
    };

    fn deinit(self: *ContinueSlotTest) void {
        for (self.contents) |text| {
            if (text.len > 0) self.alloc.free(text);
        }
    }

    fn capture(_: ?*anyopaque, alloc: Allocator, request: execution.CaptureRequest) execution.ServiceError!domain.AdmissionSnapshot {
        return domain.captureAdmission(alloc, .{
            .parent_id = request.parent_id,
            .source_id = request.source_id,
            .model = request.preferences.model,
            .effort = request.preferences.effort,
        }) catch return error.AdmissionFailed;
    }

    fn run(raw: ?*anyopaque, _: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *ContinueSlotTest = @ptrCast(@alignCast(raw.?));
        const index = self.runs;
        self.runs += 1;
        if (index < 2) {
            self.continues[index] = message.continues_yielded;
            self.contents[index] = if (message.content.len == 0)
                &.{}
            else
                try self.alloc.dupe(u8, message.content);
        }
        if (self.cancel_run) {
            self.owner.noteUserStop("child");
            return error.Cancelled;
        }
        return .completed;
    }

    fn ended(raw: *anyopaque, end: WorkEnd) bool {
        const self: *ContinueSlotTest = @ptrCast(@alignCast(raw));
        const index = self.end_count;
        self.end_count += 1;
        if (index < 2) {
            self.ends[index] = .{ .report_owed = end.report_owed, .end = end.end };
        }
        if (index == 0 and !self.cancel_run) {
            var lock = self.owner.state_store.acquireLock();
            defer lock.release();
            var registry = self.owner.state_store.load(self.alloc) catch return false;
            defer registry.deinit(self.alloc);
            _ = registry.startPersistentWork(self.alloc, "reviewer", null, .{
                .id = @constCast("work-2"),
                .message = @constCast("follow up"),
                .created_at_ms = 2,
            }) catch return false;
            self.owner.state_store.save(self.alloc, registry) catch return false;
            self.owner.markNext(end.child_id, 1);
            return true;
        }
        self.owner.markEnding(end.child_id);
        return false;
    }
};

test "continue mode sets continues_yielded with empty content once, preserves started_by, and clears for next work" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const state_store = parent.stateStore();
    {
        var registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendPersistent(alloc, "child", "reviewer", "", .{
            .id = @constCast("work-1"),
            .message = @constCast("should stay hidden"),
            .created_at_ms = 1,
            .started_by = .user,
        });
        try state_store.save(alloc, registry);
    }
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var cache: authority.ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
    defer cache.deinit();
    var resolver: authority.Resolver = .{ .children = &parent.children, .host = undefined, .profiles = &cache };
    var owner = Owner{
        .alloc = alloc,
        .children = &parent.children,
        .state_store = state_store,
        .services = undefined,
        .authority_resolver = &resolver,
        .approvals = &approvals,
    };
    defer owner.deinit();
    var fixture = ContinueSlotTest{ .alloc = alloc, .owner = &owner };
    defer fixture.deinit();
    owner.services = .{ .context = &fixture, .capture_fn = ContinueSlotTest.capture, .run_fn = ContinueSlotTest.run };
    owner.on_end = .{ .context = &fixture, .end_fn = ContinueSlotTest.ended };

    try std.testing.expectEqual(StartResult.started, try owner.startContinue("child"));
    _ = try owner.wait("child", .{ .clock = .awake, .raw = .fromSeconds(5) });

    try std.testing.expectEqual(@as(usize, 2), fixture.runs);
    try std.testing.expect(fixture.continues[0]);
    try std.testing.expectEqualStrings("", fixture.contents[0]);
    try std.testing.expect(!fixture.continues[1]);
    try std.testing.expectEqualStrings("follow up", fixture.contents[1]);
    try std.testing.expectEqual(@as(usize, 2), fixture.end_count);
    try std.testing.expectEqual(reports.StartedBy.user, fixture.ends[0].end.started_by);
    try std.testing.expect(!fixture.ends[0].report_owed);
    try std.testing.expectEqual(reports.StartedBy.parent, fixture.ends[1].end.started_by);
    try std.testing.expect(fixture.ends[1].report_owed);
}

test "slotMain records user starter and user_stop cause when user-started continuation cancels" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const state_store = parent.stateStore();
    {
        var registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendPersistent(alloc, "child", "reviewer", "", .{
            .id = @constCast("work-1"),
            .message = @constCast(""),
            .created_at_ms = 1,
            .started_by = .user,
        });
        try registry.setReportRule("child", .every_turn);
        try state_store.save(alloc, registry);
    }
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var cache: authority.ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
    defer cache.deinit();
    var resolver: authority.Resolver = .{ .children = &parent.children, .host = undefined, .profiles = &cache };
    var owner = Owner{
        .alloc = alloc,
        .children = &parent.children,
        .state_store = state_store,
        .services = undefined,
        .authority_resolver = &resolver,
        .approvals = &approvals,
    };
    defer owner.deinit();
    var fixture = ContinueSlotTest{ .alloc = alloc, .owner = &owner, .cancel_run = true };
    defer fixture.deinit();
    owner.services = .{ .context = &fixture, .capture_fn = ContinueSlotTest.capture, .run_fn = ContinueSlotTest.run };
    owner.on_end = .{ .context = &fixture, .end_fn = ContinueSlotTest.ended };

    try std.testing.expectEqual(StartResult.started, try owner.startContinue("child"));
    _ = try owner.wait("child", .{ .clock = .awake, .raw = .fromSeconds(5) });

    try std.testing.expectEqual(@as(usize, 1), fixture.end_count);
    try std.testing.expect(fixture.ends[0].report_owed);
    try std.testing.expectEqual(child_state.EndFacts{ .started_by = .user, .cause = .user_stop }, fixture.ends[0].end);
}

test "an approval resolution does not wait for the owner's lock a stop holds" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    const slot = try alloc.create(Slot);
    defer alloc.destroy(slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child-1") };
    defer alloc.free(slot.child_id);
    const Submit = struct {
        fn submit(
            _: *anyopaque,
            _: u64,
            _: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn release(_: *anyopaque) void {}
    };
    var route = workerRoute(slot);
    route.submit_fn = Submit.submit;
    route.cancel_fn = Submit.cancel;
    route.release_fn = Submit.release;
    try approvals.registerTool(
        "approval-1",
        "child-1",
        "root",
        "work-1",
        .{ .id = 7, .label = "Allow?" },
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        &.{},
        route,
        1,
    );
    const Runner = struct {
        fn run(app: *approval_registry.Registry, done: *std.Io.Event) void {
            _ = app.resolve("approval-1", "child-1", .once, null, 0) catch {};
            done.set(io_mod.getIo());
        }
    };
    var done: std.Io.Event = .unset;
    owner.mutex.lockUncancelable(io_mod.getIo());
    const thread = try std.Thread.spawn(.{}, Runner.run, .{ &approvals, &done });
    const resolved = if (done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } })) |_| true else |_| false;
    owner.mutex.unlock(io_mod.getIo());
    thread.join();
    try std.testing.expect(resolved);
}

test "invalidateChild cancels the child's worker without the registry held" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    const slot = try alloc.create(Slot);
    defer alloc.destroy(slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child-1") };
    defer alloc.free(slot.child_id);
    const Route = struct {
        slot: *Slot,
        entered: *std.Io.Event,

        fn submit(
            _: *anyopaque,
            _: u64,
            _: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            return .accepted;
        }

        fn cancel(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.set(io_mod.getIo());
            cancelWorkerApproval(self.slot);
        }

        fn pin(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return pinWorkerRoute(self.slot);
        }

        fn release(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            releaseWorkerRoute(self.slot);
        }
    };
    var entered: std.Io.Event = .unset;
    var route_owner = Route{ .slot = slot, .entered = &entered };
    const route = approval_registry.WorkerRoute{
        .context = &route_owner,
        .submit_fn = Route.submit,
        .cancel_fn = Route.cancel,
        .pin_fn = Route.pin,
        .release_fn = Route.release,
    };
    try approvals.registerTool(
        "approval-1",
        "child-1",
        "root",
        "work-1",
        .{ .id = 7, .label = "Allow?" },
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        &.{},
        route,
        1,
    );
    const Invalidate = struct {
        fn run(app: *approval_registry.Registry, done: *std.Io.Event) void {
            _ = app.invalidateChild("child-1") catch {};
            done.set(io_mod.getIo());
        }
    };
    const Note = struct {
        fn run(app: *approval_registry.Registry, done: *std.Io.Event) void {
            app.markNoted("approval-1");
            done.set(io_mod.getIo());
        }
    };
    var invalidated: std.Io.Event = .unset;
    var noted: std.Io.Event = .unset;
    owner.mutex.lockUncancelable(io_mod.getIo());
    const invalidator = try std.Thread.spawn(.{}, Invalidate.run, .{ &approvals, &invalidated });
    try entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    const noter = try std.Thread.spawn(.{}, Note.run, .{ &approvals, &noted });
    const note_finished = if (noted.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } })) |_| true else |_| false;
    owner.mutex.unlock(io_mod.getIo());
    invalidator.join();
    noter.join();
    try std.testing.expect(note_finished);
}

test "a resolution completes while the route closes and reopens" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .children = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    const slot = try alloc.create(Slot);
    defer alloc.destroy(slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child-1") };
    defer alloc.free(slot.child_id);
    const Route = struct {
        slot: *Slot,

        fn submit(
            _: *anyopaque,
            _: u64,
            _: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return pinWorkerRoute(self.slot);
        }

        fn release(_: *anyopaque) void {}
    };
    var route_owner = Route{ .slot = slot };
    const route = approval_registry.WorkerRoute{
        .context = &route_owner,
        .submit_fn = Route.submit,
        .cancel_fn = Route.cancel,
        .pin_fn = Route.pin,
        .release_fn = Route.release,
    };
    var done: std.Io.Event = .unset;
    var stop = std.atomic.Value(bool).init(false);
    const Rounds = struct {
        fn run(app: *approval_registry.Registry, route_value: approval_registry.WorkerRoute, finished: *std.Io.Event) void {
            var index: usize = 0;
            while (index < 2000) : (index += 1) {
                var buffer: [32]u8 = undefined;
                const id = std.mem.print(&buffer, "approval-{d}", .{index}) catch break;
                app.registerTool(id, "child-1", "root", "work-1", .{ .id = 7, .label = "Allow?" }, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, &.{}, route_value, 1) catch break;
                _ = app.resolve(id, "child-1", .once, null, 0) catch {};
            }
            finished.set(io_mod.getIo());
        }
    };
    const Toggle = struct {
        fn run(slot_value: *Slot, stopped: *std.atomic.Value(bool)) void {
            while (!stopped.load(.seq_cst)) {
                slot_value.route_closed.store(true, .seq_cst);
                slot_value.route_closed.store(false, .seq_cst);
            }
        }
    };
    owner.mutex.lockUncancelable(io_mod.getIo());
    const toggler = try std.Thread.spawn(.{}, Toggle.run, .{ slot, &stop });
    const resolver = try std.Thread.spawn(.{}, Rounds.run, .{ &approvals, route, &done });
    const finished = if (done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } })) |_| true else |_| false;
    stop.store(true, .seq_cst);
    owner.mutex.unlock(io_mod.getIo());
    toggler.join();
    resolver.join();
    try std.testing.expect(finished);
}
