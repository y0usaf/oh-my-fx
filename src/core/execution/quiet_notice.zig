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
