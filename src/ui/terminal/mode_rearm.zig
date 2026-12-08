const std = @import("std");

pub const interval_ms: i64 = 30_000;

pub const Schedule = struct {
    next_ms: ?i64 = null,

    pub fn requestNow(self: *Schedule) void {
        self.next_ms = std.math.minInt(i64);
    }

    pub fn due(self: *Schedule, now_ms: i64) bool {
        const next_ms = self.next_ms orelse {
            self.schedule(now_ms);
            return false;
        };
        return now_ms >= next_ms;
    }

    pub fn schedule(self: *Schedule, now_ms: i64) void {
        self.next_ms = std.math.add(i64, now_ms, interval_ms) catch std.math.maxInt(i64);
    }

    pub fn take(self: *Schedule, now_ms: i64) bool {
        if (!self.due(now_ms)) return false;
        self.schedule(now_ms);
        return true;
    }
};
