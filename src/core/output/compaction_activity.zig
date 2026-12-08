const std = @import("std");
const compaction_progress = @import("compaction_progress.zig");

pub const OperationId = enum(u64) { _ };
pub const Origin = enum { manual, automatic, provider_overflow };
pub const Stage = enum { preparation, summary, publication };
pub const Publication = enum { not_published, committed, uncertain };
pub const Outcome = enum { succeeded, no_op, busy, cancelled, failed };

pub const Feedback = struct {
    outcome: Outcome,
    stage: Stage = .preparation,
    publication: Publication = .not_published,
    err: ?anyerror = null,
    scheduled: bool = false,
    stopped_by_hook: bool = false,
};

pub fn failure(err: anyerror, stage: Stage, cancelled: bool) Feedback {
    return .{
        .outcome = if (err == error.NothingToCompact)
            .no_op
        else if (err == error.Cancelled or (cancelled and err == error.Aborted))
            .cancelled
        else
            .failed,
        .stage = stage,
        .publication = if (err == error.SessionPersistenceUncertain) .uncertain else .not_published,
        .err = err,
    };
}

pub const ErrorProvenance = struct {
    operation_id: OperationId,
    turn_id: ?u64,
    err: anyerror,
};

pub const Phase = union(enum) {
    preparing,
    running: Stage,
    stopping: Stage,
    terminal: Feedback,
};

pub const Operation = struct {
    id: OperationId,
    turn_id: ?u64,
    origin: Origin,
    phase: Phase = .preparing,
    started_at_ms: i64,
    expires_at_ms: ?i64 = null,
    settled_at_ms: i64 = 0,
    progress: compaction_progress.Progress = .{},
    dismissed: bool = false,

    pub fn visible(self: Operation, now_ms: i64) bool {
        if (self.dismissed) return false;
        if (self.expires_at_ms) |expiry| if (now_ms >= expiry) return false;
        return switch (self.phase) {
            .terminal => |feedback| feedback.outcome != .succeeded and !feedback.stopped_by_hook,
            .preparing, .running, .stopping => true,
        };
    }

    pub fn active(self: Operation) bool {
        return self.phase != .terminal;
    }

    pub fn stage(self: Operation) Stage {
        return switch (self.phase) {
            .preparing => .preparation,
            .running, .stopping => |value| value,
            .terminal => |feedback| feedback.stage,
        };
    }

    pub fn percent(self: Operation) ?u8 {
        return switch (self.phase) {
            .preparing => 0,
            .running => |step| switch (step) {
                .preparation => 0,
                .summary => self.progress.shown(),
                .publication => 100,
            },
            .stopping, .terminal => null,
        };
    }
};

pub const Snapshot = struct {
    revision: u64 = 0,
    operation: ?Operation = null,
};

pub const State = struct {
    snapshot: Snapshot = .{},
    next_id: u64 = 1,

    pub fn begin(self: *State, origin: Origin, turn_id: ?u64, now_ms: i64) OperationId {
        const id: OperationId = @fromBackingInt(@intCast(self.next_id));
        self.next_id += 1;
        self.snapshot.operation = .{ .id = id, .turn_id = turn_id, .origin = origin, .started_at_ms = now_ms };
        self.snapshot.revision += 1;
        return id;
    }

    pub fn queued(self: *State, id: OperationId, turn_id: u64, now_ms: i64) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        op.turn_id = turn_id;
        op.started_at_ms = now_ms;
        self.snapshot.revision += 1;
    }

    pub fn running(self: *State, id: OperationId, stage: Stage) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        const next: Phase = if (op.phase == .stopping) .{ .stopping = stage } else .{ .running = stage };
        if (std.meta.eql(op.phase, next)) return;
        op.phase = next;
        self.snapshot.revision += 1;
    }

    pub fn asked(self: *State, id: OperationId, now_ms: i64) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        op.progress.asked(now_ms);
        self.snapshot.revision += 1;
    }

    pub fn observed(self: *State, now_ms: i64) void {
        const op = if (self.snapshot.operation) |*value| value else return;
        if (!op.active()) return;
        op.progress.observed(now_ms);
    }

    pub fn written(self: *State, id: OperationId, percent: u8, now_ms: i64) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        if (!op.progress.written(percent, now_ms)) return;
        self.snapshot.revision += 1;
    }

    pub fn stopping(self: *State, id: OperationId) void {
        const op = self.match(id) orelse return;
        if (!op.active() or op.phase == .stopping) return;
        op.phase = .{ .stopping = op.stage() };
        self.snapshot.revision += 1;
    }

    pub fn settle(self: *State, id: OperationId, feedback: Feedback, now_ms: i64) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        op.phase = .{ .terminal = feedback };
        op.settled_at_ms = now_ms;
        op.expires_at_ms = switch (feedback.outcome) {
            .no_op, .busy => now_ms +| 1500,
            .succeeded, .cancelled, .failed => null,
        };
        self.snapshot.revision += 1;
    }

    pub fn dismiss(self: *State, id: OperationId, revision: u64) bool {
        if (revision != self.snapshot.revision) return false;
        const op = self.match(id) orelse return false;
        if (op.active() or op.dismissed) return false;
        op.dismissed = true;
        self.snapshot.revision += 1;
        return true;
    }

    pub fn expire(self: *State, id: OperationId, revision: u64, now_ms: i64) bool {
        const op = self.match(id) orelse return false;
        const expiry = op.expires_at_ms orelse return false;
        if (now_ms < expiry) return false;
        return self.dismiss(id, revision);
    }

    fn match(self: *State, id: OperationId) ?*Operation {
        const op = if (self.snapshot.operation) |*value| value else return null;
        return if (op.id == id) op else null;
    }
};
