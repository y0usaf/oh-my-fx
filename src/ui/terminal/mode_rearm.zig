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

test "mode rearm schedule waits one interval after its first check" {
    var schedule = Schedule{};

    try std.testing.expect(!schedule.take(1_000));
    try std.testing.expect(!schedule.take(1_000 + interval_ms - 1));
    try std.testing.expect(schedule.take(1_000 + interval_ms));
    try std.testing.expect(!schedule.take(1_000 + interval_ms + 1));
    try std.testing.expect(schedule.take(1_000 + 2 * interval_ms));
}

test "mode rearm schedule is due at once on request" {
    var schedule = Schedule{};
    try std.testing.expect(!schedule.take(0));

    schedule.requestNow();
    try std.testing.expect(schedule.take(1));
    try std.testing.expect(!schedule.take(2));
    try std.testing.expect(schedule.take(1 + interval_ms));
}

test "mode rearm schedule stays due until the owner schedules it" {
    var schedule = Schedule{};
    schedule.requestNow();

    try std.testing.expect(schedule.due(5));
    try std.testing.expect(schedule.due(6));
    schedule.schedule(6);
    try std.testing.expect(!schedule.due(7));
    try std.testing.expect(schedule.due(6 + interval_ms));
}

test "mode rearm schedule saturates far in the future" {
    var schedule = Schedule{};
    schedule.schedule(std.math.maxInt(i64) - 1);

    try std.testing.expectEqual(std.math.maxInt(i64), schedule.next_ms.?);
    try std.testing.expect(!schedule.due(std.math.maxInt(i64) - 1));
}
