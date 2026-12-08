const std = @import("std");

const Step = union(enum) {
    sleep_ms: u64,
    give_up,
};

pub const Wait = struct {
    budget_ms: u64,
    retry_ms: u64,
};

pub fn afterFailedTry(wait: Wait, elapsed_ms: u64, sleeps: u64) Step {
    std.debug.assert(wait.retry_ms > 0);
    if (elapsed_ms >= wait.budget_ms) return .give_up;
    if (sleeps *| wait.retry_ms >= wait.budget_ms) return .give_up;
    return .{ .sleep_ms = @min(wait.retry_ms, wait.budget_ms - elapsed_ms) };
}

pub fn elapsedMs(started: std.Io.Timestamp, now: std.Io.Timestamp) u64 {
    const nanoseconds = started.durationTo(now).nanoseconds;
    if (nanoseconds <= 0) return 0;
    return std.math.cast(u64, @divTrunc(nanoseconds, std.time.ns_per_ms)) orelse std.math.maxInt(u64);
}

const testing = std.testing;
