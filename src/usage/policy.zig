const std = @import("std");
const report = @import("report.zig");

pub const floor_ms: i64 = 60 * std.time.ms_per_s;
pub const timer_ms: i64 = 15 * std.time.ms_per_min;

pub const Trigger = enum {
    open,
    manual,
    timer,
};

pub const State = struct {
    in_flight: bool = false,
    last_start_ms: ?i64 = null,
    failed_at_ms: ?i64 = null,
};

fn since(t: ?i64, n: i64, now_ms: i64) bool {
    const at = t orelse return true;
    return now_ms < at or now_ms - at >= n;
}

fn floorClear(state: State, now_ms: i64) bool {
    return !state.in_flight and
        since(state.last_start_ms, floor_ms, now_ms) and
        since(state.failed_at_ms, floor_ms, now_ms);
}

pub fn due(trigger: Trigger, open: bool, state: State, now_ms: i64) bool {
    return switch (trigger) {
        .open => floorClear(state, now_ms),
        .manual => open and !state.in_flight,
        .timer => open and floorClear(state, now_ms) and
            state.last_start_ms != null and since(state.last_start_ms, timer_ms, now_ms),
    };
}

pub const Plan = struct {
    day: i64,
    finished: bool,
    budget: bool,

    pub fn todayRange(self: Plan) [2]i64 {
        return .{ self.day, self.day };
    }

    pub fn weekRange(self: Plan) [2]i64 {
        return .{ self.day - 6, self.day - 1 };
    }

    pub fn monthRange(self: Plan) ?[2]i64 {
        const first = report.monthStart(self.day);
        if (first == self.day) return null;
        return .{ first, self.day - 1 };
    }
};

pub fn plan(scope: report.Scope, cached_finished_day: ?i64, now_ms: i64) Plan {
    const day = report.utcDay(now_ms);
    return .{
        .day = day,
        .finished = scope.readsReports() and (cached_finished_day == null or cached_finished_day.? != day),
        .budget = scope == .member,
    };
}

const testing = std.testing;
