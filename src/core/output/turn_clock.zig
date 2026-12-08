const std = @import("std");
pub const compaction_activity = @import("compaction_activity.zig");

pub const Marks = struct {
    started_ms: i64 = 0,
    waiting_since_ms: i64 = 0,
};

pub fn waits(prompt_open: bool, activity: compaction_activity.Snapshot) bool {
    if (prompt_open) return true;
    const operation = activity.operation orelse return false;
    return operation.active();
}

pub fn sync(marks: Marks, running: bool, waiting: bool, now_ms: i64) Marks {
    var next = marks;
    if (waiting) {
        if (running and next.waiting_since_ms == 0) next.waiting_since_ms = now_ms;
        return next;
    }
    if (next.waiting_since_ms == 0) return next;
    const waited = now_ms - next.waiting_since_ms;
    if (waited > 0 and next.started_ms > 0) next.started_ms += waited;
    next.waiting_since_ms = 0;
    return next;
}

pub fn elapsedMs(marks: Marks, now_ms: i64) ?i64 {
    if (marks.started_ms <= 0 or now_ms < marks.started_ms) return null;
    const reading = if (marks.waiting_since_ms > 0 and marks.waiting_since_ms < now_ms) marks.waiting_since_ms else now_ms;
    return @max(reading - marks.started_ms, 0);
}

pub fn seconds(marks: Marks, now_ms: i64) ?i64 {
    return @divTrunc(elapsedMs(marks, now_ms) orelse return null, std.time.ms_per_s);
}

pub fn compactionMarks(operation: compaction_activity.Operation) Marks {
    return .{ .started_ms = operation.started_at_ms };
}

const testing = std.testing;
