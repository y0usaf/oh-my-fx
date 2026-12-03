const std = @import("std");

pub const default_limit_ms: u64 = 2 * std.time.ms_per_min;

pub const min_test_limit_ms: u64 = 100;

pub const Wait = struct {
    started_ms: i64,
    ceiling_ms: u64,
    armed: bool,
};

pub const End = enum {
    ceiling,
};

pub const Poll = struct {
    wait: Wait,
    end: ?End,
    crossed: bool,
};

pub fn quietMs(now_ms: i64, last_output_ms: i64) u64 {
    return elapsedMs(last_output_ms, now_ms);
}

fn runningMs(now_ms: i64, started_ms: i64) u64 {
    return elapsedMs(started_ms, now_ms);
}

fn noticeDue(quiet_ms: u64, limit_ms: u64) bool {
    return quiet_ms >= limit_ms;
}

pub const Activity = struct {
    cpu: bool = false,
    writes: bool = false,
};

pub fn activityDetail(activity: Activity) ?[]const u8 {
    if (activity.cpu and activity.writes) return "still active (using CPU and writing files)";
    if (activity.cpu) return "still active (using CPU)";
    if (activity.writes) return "still active (writing files)";
    return null;
}

pub const Times = struct {
    running_ms: u64,
    quiet_ms: u64,
    notice: bool,
};

pub fn timesFor(running: bool, now_ms: i64, started_ms: i64, last_output_ms: i64, limit_ms: u64) ?Times {
    if (!running) return null;
    const quiet_ms = quietMs(now_ms, last_output_ms);
    return .{
        .running_ms = runningMs(now_ms, started_ms),
        .quiet_ms = quiet_ms,
        .notice = noticeDue(quiet_ms, limit_ms),
    };
}

pub fn beginWait(now_ms: i64, last_output_ms: i64, ceiling_ms: u64, limit_ms: u64) Wait {
    return .{
        .started_ms = now_ms,
        .ceiling_ms = ceiling_ms,
        .armed = !noticeDue(quietMs(now_ms, last_output_ms), limit_ms),
    };
}

pub fn crossedAt(wait: Wait, now_ms: i64, last_output_ms: i64, limit_ms: u64) bool {
    return wait.armed and noticeDue(quietMs(now_ms, last_output_ms), limit_ms);
}

pub fn poll(wait: Wait, now_ms: i64, last_output_ms: i64, limit_ms: u64) Poll {
    const due = noticeDue(quietMs(now_ms, last_output_ms), limit_ms);
    var next = wait;
    if (!due) next.armed = true;
    if (elapsedMs(wait.started_ms, now_ms) >= wait.ceiling_ms) {
        return .{
            .wait = next,
            .end = .ceiling,
            .crossed = crossedAt(next, now_ms, last_output_ms, limit_ms),
        };
    }
    return .{ .wait = next, .end = null, .crossed = false };
}

pub fn limitFromValue(value: ?[]const u8) u64 {
    const text = value orelse return default_limit_ms;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return default_limit_ms;
    if (parsed < min_test_limit_ms or parsed > default_limit_ms) return default_limit_ms;
    return parsed;
}

fn elapsedMs(from_ms: i64, to_ms: i64) u64 {
    if (to_ms <= from_ms) return 0;
    return @intCast(to_ms - from_ms);
}

const testing = std.testing;

test "the notice is due exactly at the limit" {
    try testing.expect(!noticeDue(1_499, 1_500));
    try testing.expect(noticeDue(1_500, 1_500));
    try testing.expect(noticeDue(1_501, 1_500));
}

test "quiet and running time read a clock that moves back as no time" {
    try testing.expectEqual(@as(u64, 0), quietMs(1_000, 1_000));
    try testing.expectEqual(@as(u64, 0), quietMs(900, 1_000));
    try testing.expectEqual(@as(u64, 250), quietMs(1_250, 1_000));
    try testing.expectEqual(@as(u64, 0), runningMs(5, 10));
    try testing.expectEqual(@as(u64, 7), runningMs(17, 10));
}

test "only a running command's result carries time fields" {
    try testing.expectEqual(@as(?Times, null), timesFor(false, 20_000, 1_000, 2_000, 1_500));
    try testing.expectEqual(
        @as(?Times, .{ .running_ms = 1_499, .quiet_ms = 1_499, .notice = false }),
        timesFor(true, 2_499, 1_000, 1_000, 1_500),
    );
    try testing.expectEqual(
        @as(?Times, .{ .running_ms = 2_500, .quiet_ms = 1_500, .notice = true }),
        timesFor(true, 3_500, 1_000, 2_000, 1_500),
    );
}

test "a wait that begins under the limit runs to its ceiling, not ending at the crossing" {
    const wait = beginWait(10_000, 9_000, 20_000, 1_500);
    try testing.expect(wait.armed);
    try testing.expectEqual(@as(?End, null), poll(wait, 10_499, 9_000, 1_500).end);
    try testing.expectEqual(@as(?End, null), poll(wait, 10_500, 9_000, 1_500).end);
    try testing.expectEqual(@as(?End, null), poll(wait, 29_999, 9_000, 1_500).end);
    try testing.expectEqual(@as(?End, .ceiling), poll(wait, 30_000, 9_000, 1_500).end);
}

test "a wait that begins under the limit reports a crossing only at its ceiling" {
    const wait = beginWait(10_000, 9_000, 20_000, 1_500);
    try testing.expect(wait.armed);
    const at_crossing = poll(wait, 10_500, 9_000, 1_500);
    try testing.expectEqual(@as(?End, null), at_crossing.end);
    try testing.expect(!at_crossing.crossed);
    const at_ceiling = poll(at_crossing.wait, 30_000, 9_000, 1_500);
    try testing.expectEqual(@as(?End, .ceiling), at_ceiling.end);
    try testing.expect(at_ceiling.crossed);
}

test "a wait that begins past the limit runs to its ceiling without a crossing" {
    const wait = beginWait(10_000, 5_000, 2_000, 1_500);
    try testing.expect(!wait.armed);
    const early = poll(wait, 10_001, 5_000, 1_500);
    try testing.expectEqual(@as(?End, null), early.end);
    try testing.expect(!early.crossed);
    const before_ceiling = poll(early.wait, 11_999, 5_000, 1_500);
    try testing.expectEqual(@as(?End, null), before_ceiling.end);
    try testing.expect(!before_ceiling.crossed);
    const at_ceiling = poll(before_ceiling.wait, 12_000, 5_000, 1_500);
    try testing.expectEqual(@as(?End, .ceiling), at_ceiling.end);
    try testing.expect(!at_ceiling.crossed);
}

test "output during a wait that began past the limit arms it for a crossing at its ceiling" {
    var wait = beginWait(10_000, 5_000, 20_000, 1_500);
    try testing.expect(!wait.armed);
    var step = poll(wait, 10_300, 10_200, 1_500);
    try testing.expectEqual(@as(?End, null), step.end);
    try testing.expect(!step.crossed);
    try testing.expect(step.wait.armed);
    wait = step.wait;
    step = poll(wait, 11_699, 10_200, 1_500);
    try testing.expectEqual(@as(?End, null), step.end);
    try testing.expect(!step.crossed);
    step = poll(step.wait, 11_700, 10_200, 1_500);
    try testing.expectEqual(@as(?End, null), step.end);
    try testing.expect(!step.crossed);
    step = poll(step.wait, 30_000, 10_200, 1_500);
    try testing.expectEqual(@as(?End, .ceiling), step.end);
    try testing.expect(step.crossed);
}

test "output just before the crossing keeps the wait under the limit past a short ceiling" {
    const wait = beginWait(10_000, 10_000, 2_000, 1_500);
    const after_output = poll(wait, 11_500, 11_400, 1_500);
    try testing.expectEqual(@as(?End, null), after_output.end);
    try testing.expect(!after_output.crossed);
    const at_ceiling = poll(after_output.wait, 12_000, 11_400, 1_500);
    try testing.expectEqual(@as(?End, .ceiling), at_ceiling.end);
    try testing.expect(!at_ceiling.crossed);
}

test "output just before the crossing moves it and still waits for the ceiling" {
    const wait = beginWait(10_000, 10_000, 20_000, 1_500);
    const at_11500 = poll(wait, 11_500, 11_400, 1_500);
    try testing.expectEqual(@as(?End, null), at_11500.end);
    try testing.expect(!at_11500.crossed);
    try testing.expectEqual(@as(?End, null), poll(at_11500.wait, 12_899, 11_400, 1_500).end);
    const at_moved_crossing = poll(at_11500.wait, 12_900, 11_400, 1_500);
    try testing.expectEqual(@as(?End, null), at_moved_crossing.end);
    try testing.expect(!at_moved_crossing.crossed);
    const at_ceiling = poll(at_moved_crossing.wait, 30_000, 11_400, 1_500);
    try testing.expectEqual(@as(?End, .ceiling), at_ceiling.end);
    try testing.expect(at_ceiling.crossed);
}

test "a ceiling shorter than the time left ends the wait at the ceiling without a crossing" {
    const wait = beginWait(10_000, 10_000, 500, 1_500);
    try testing.expectEqual(@as(?End, null), poll(wait, 10_499, 10_000, 1_500).end);
    const step = poll(wait, 10_500, 10_000, 1_500);
    try testing.expectEqual(@as(?End, .ceiling), step.end);
    try testing.expect(!step.crossed);
}

test "a crossing and a ceiling at the same moment end at the ceiling and report a crossing" {
    const wait = beginWait(10_000, 10_000, 1_500, 1_500);
    const step = poll(wait, 11_500, 10_000, 1_500);
    try testing.expectEqual(@as(?End, .ceiling), step.end);
    try testing.expect(step.crossed);
}

test "a zero ceiling ends the wait at once without a crossing" {
    const wait = beginWait(10_000, 10_000, 0, 1_500);
    const step = poll(wait, 10_000, 10_000, 1_500);
    try testing.expectEqual(@as(?End, .ceiling), step.end);
    try testing.expect(!step.crossed);
}

test "crossedAt reports a crossing only when the wait is armed and at or past the limit" {
    const armed_wait = beginWait(10_000, 9_500, 20_000, 1_500);
    try testing.expect(!crossedAt(armed_wait, 10_999, 9_500, 1_500));
    try testing.expect(crossedAt(armed_wait, 11_000, 9_500, 1_500));
    try testing.expect(!crossedAt(armed_wait, 12_000, 11_000, 1_500));

    const unarmed_wait = beginWait(10_000, 5_000, 20_000, 1_500);
    try testing.expect(!crossedAt(unarmed_wait, 12_000, 5_000, 1_500));
}

test "the test limit takes only whole milliseconds in range" {
    try testing.expectEqual(default_limit_ms, limitFromValue(null));
    try testing.expectEqual(default_limit_ms, limitFromValue(""));
    try testing.expectEqual(default_limit_ms, limitFromValue("fast"));
    try testing.expectEqual(default_limit_ms, limitFromValue("-5"));
    try testing.expectEqual(default_limit_ms, limitFromValue("99"));
    try testing.expectEqual(@as(u64, 100), limitFromValue("100"));
    try testing.expectEqual(@as(u64, 1_500), limitFromValue("1500"));
    try testing.expectEqual(default_limit_ms, limitFromValue("120000"));
    try testing.expectEqual(default_limit_ms, limitFromValue("120001"));
    try testing.expectEqual(default_limit_ms, limitFromValue("18446744073709551616"));
}
