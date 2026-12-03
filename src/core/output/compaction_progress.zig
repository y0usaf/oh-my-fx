const std = @import("std");

pub const all_notes: u8 = 99;
const top_hundredths: u64 = @as(u64, all_notes) * 100;
const wait_share: u64 = 5_000;
const share_scale: u64 = 10_000;
const wait_half_ms: u64 = 60_000;
const longest_wait_ms: u64 = 24 * std.time.ms_per_hour;
const longest_step_ms: u64 = 60 * std.time.ms_per_s;

pub const Progress = struct {
    floor: u16 = 0,
    base: u8 = 0,
    notes: u8 = 0,
    waiting: bool = false,
    waited_ms: u32 = 0,
    seen_ms: i64 = 0,

    pub fn observed(self: *Progress, now_ms: i64) void {
        if (self.waiting and now_ms > self.seen_ms) {
            const passed: u64 = @intCast(now_ms -| self.seen_ms);
            if (passed <= longest_step_ms) {
                self.waited_ms = @intCast(@min(self.waited_ms + passed, longest_wait_ms));
            }
        }
        self.seen_ms = now_ms;
    }

    pub fn asked(self: *Progress, now_ms: i64) void {
        self.observed(now_ms);
        self.floor = self.value();
        self.base = self.notes;
        self.waited_ms = 0;
        self.waiting = true;
    }

    pub fn written(self: *Progress, percent: u8, now_ms: i64) bool {
        const count = @min(percent, all_notes);
        if (count <= self.notes) return false;
        self.observed(now_ms);
        self.notes = count;
        self.waiting = false;
        return true;
    }

    pub fn shown(self: Progress) u8 {
        return @intCast(self.value() / 100);
    }

    fn value(self: Progress) u16 {
        const floor: u64 = self.floor;
        const room = top_hundredths - floor;
        const head = self.waitShare();
        const span: u64 = all_notes - self.base;
        if (span == 0) return @intCast(floor + room * head / share_scale);
        const fresh: u64 = self.notes - self.base;
        return @intCast(floor + room * (head * span + (share_scale - head) * fresh) / (share_scale * span));
    }

    fn waitShare(self: Progress) u64 {
        const waited: u64 = self.waited_ms;
        return wait_share * waited / (waited + wait_half_ms);
    }
};

fn tick(progress: *Progress, until_ms: i64) void {
    const step: i64 = @intCast(longest_step_ms);
    while (progress.seen_ms < until_ms) progress.observed(@min(progress.seen_ms + step, until_ms));
}

test "with no wait the row shows the notes' own count" {
    var progress: Progress = .{};
    for (0..100) |count| {
        _ = progress.written(@intCast(count), 5);
        try std.testing.expectEqual(@as(u8, @intCast(count)), progress.shown());
    }
    var answered: Progress = .{};
    answered.asked(1_000);
    try std.testing.expect(answered.written(66, 1_000));
    answered.observed(90_000);
    try std.testing.expectEqual(@as(u8, 66), answered.shown());
}

test "the row moves while the first request waits, and a wait earns less than half" {
    var progress: Progress = .{};
    progress.asked(1_000);
    try std.testing.expectEqual(@as(u8, 0), progress.shown());
    const steps = [_]struct { now_ms: i64, shown: u8 }{
        .{ .now_ms = 2_249, .shown = 0 },
        .{ .now_ms = 2_250, .shown = 1 },
        .{ .now_ms = 11_000, .shown = 7 },
        .{ .now_ms = 54_000, .shown = 23 },
        .{ .now_ms = 61_000, .shown = 24 },
        .{ .now_ms = 126_000, .shown = 33 },
        .{ .now_ms = 1_000 + 24 * std.time.ms_per_hour, .shown = 49 },
        .{ .now_ms = 1_000 + 400 * 24 * std.time.ms_per_hour, .shown = 49 },
    };
    for (steps) |step| {
        tick(&progress, step.now_ms);
        try std.testing.expectEqual(step.shown, progress.shown());
    }
}

test "the notes fill what the wait left, and the wait stops earning once they arrive" {
    var progress: Progress = .{};
    progress.asked(1_000);
    tick(&progress, 126_000);
    try std.testing.expect(progress.written(1, 126_000));
    try std.testing.expectEqual(@as(u8, 34), progress.shown());
    progress.observed(190_000);
    try std.testing.expectEqual(@as(u8, 34), progress.shown());
    try std.testing.expect(progress.written(50, 200_000));
    try std.testing.expectEqual(@as(u8, 66), progress.shown());
    try std.testing.expect(progress.written(99, 250_000));
    try std.testing.expectEqual(@as(u8, 99), progress.shown());
    try std.testing.expect(!progress.written(100, 251_000));
    progress.observed(900_000);
    try std.testing.expectEqual(@as(u8, 99), progress.shown());
}

test "a new request goes on from the number the row shows" {
    var progress: Progress = .{};
    progress.asked(1_000);
    try std.testing.expect(progress.written(40, 31_000));
    progress.observed(40_000);
    try std.testing.expectEqual(@as(u8, 49), progress.shown());
    progress.asked(40_000);
    try std.testing.expectEqual(@as(u8, 49), progress.shown());
    progress.observed(100_000);
    try std.testing.expectEqual(@as(u8, 62), progress.shown());
    try std.testing.expect(!progress.written(30, 101_000));
    try std.testing.expect(progress.written(99, 160_000));
    try std.testing.expectEqual(@as(u8, 99), progress.shown());
}

test "a system clock set back takes nothing from the number, and the wait goes on from the new time" {
    var progress: Progress = .{};
    progress.asked(1_000);
    progress.observed(54_000);
    try std.testing.expectEqual(@as(u8, 23), progress.shown());
    progress.observed(2_000);
    try std.testing.expectEqual(@as(u8, 23), progress.shown());
    progress.observed(9_000);
    try std.testing.expectEqual(@as(u8, 24), progress.shown());
    try std.testing.expect(progress.written(99, 500));
    try std.testing.expectEqual(@as(u8, 99), progress.shown());
}

test "a clock set forward, or a sleep, adds nothing to the number, and the wait goes on from the new time" {
    var progress: Progress = .{};
    progress.asked(1_000);
    progress.observed(54_000);
    try std.testing.expectEqual(@as(u8, 23), progress.shown());
    const woke = 54_000 + 2 * std.time.ms_per_hour;
    progress.observed(woke);
    try std.testing.expectEqual(@as(u8, 23), progress.shown());
    progress.observed(woke + 7_000);
    try std.testing.expectEqual(@as(u8, 24), progress.shown());
    var counted: Progress = .{};
    counted.asked(1_000);
    counted.observed(61_000);
    try std.testing.expectEqual(@as(u8, 24), counted.shown());
    var skipped: Progress = .{};
    skipped.asked(1_000);
    skipped.observed(61_001);
    try std.testing.expectEqual(@as(u8, 0), skipped.shown());
}

test "the row never falls and never passes 99, whatever arrives and whichever way the clock goes" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    for (0..2_000) |_| {
        var progress: Progress = .{};
        var now: i64 = 1_000_000;
        var last: u8 = 0;
        for (0..80) |_| {
            switch (random.uintLessThan(u8, 6)) {
                0 => now += random.uintLessThan(u32, 200_000),
                1 => now += random.uintLessThan(u32, 50),
                2 => now -= random.uintLessThan(u32, 300_000),
                3 => {
                    const before = progress.shown();
                    progress.asked(now);
                    try std.testing.expectEqual(before, progress.shown());
                },
                4 => _ = progress.written(random.uintAtMost(u8, 120), now),
                else => {},
            }
            progress.observed(now);
            const shown = progress.shown();
            try std.testing.expect(shown >= last);
            try std.testing.expect(shown <= all_notes);
            if (progress.notes == all_notes) try std.testing.expectEqual(all_notes, shown);
            last = shown;
        }
    }
}
