const std = @import("std");

pub const Timing = struct {
    ttl_ms: i64,
    cap_ms: i64,

    pub const claude: Timing = .{ .ttl_ms = 5 * std.time.ms_per_min, .cap_ms = 30 * std.time.ms_per_min };

    pub fn interval(self: Timing) i64 {
        return self.ttl_ms - @divTrunc(self.ttl_ms, 10);
    }

    pub fn late(self: Timing) i64 {
        return @divTrunc(self.ttl_ms - self.interval(), 2);
    }
};

pub const Stop = enum {
    disarmed,
    cap,
    late,
    failed,
    missed,
};

pub const Outcome = enum { read, missed, failed };

pub const State = struct {
    armed: bool = false,
    generation: u64 = 0,
    request_started_ms: i64 = 0,
    last_touch_ms: i64 = 0,
    pings: u32 = 0,
    in_flight: ?u64 = null,
    in_flight_started_ms: i64 = 0,
    stopped: ?Stop = null,
};

pub const Event = union(enum) {
    armed: struct { now_ms: i64, started_ms: i64 },
    disarmed: struct { now_ms: i64 },
    woke: struct { now_ms: i64 },
    answered: struct { now_ms: i64, generation: u64, outcome: Outcome },
};

pub const Plan = union(enum) {
    idle,
    wait_until: i64,
    wait_for_answer,
    ping: u64,
    stopped: Stop,
};

pub fn step(state: *State, timing: Timing, event: Event) Plan {
    switch (event) {
        .armed => |armed| {
            state.generation +%= 1;
            state.armed = true;
            state.request_started_ms = armed.started_ms;
            state.last_touch_ms = armed.started_ms;
            state.pings = 0;
            state.stopped = null;
            if (armed.now_ms > due(state, timing) + timing.late()) return stop(state, .late);
            return afterTouch(state, timing);
        },
        .disarmed => {
            state.generation +%= 1;
            if (!state.armed) return next(state, timing);
            return stop(state, .disarmed);
        },
        .woke => |woke| {
            if (!state.armed or state.in_flight != null) return next(state, timing);
            const due_ms = due(state, timing);
            if (woke.now_ms < due_ms) return .{ .wait_until = due_ms };
            if (woke.now_ms > due_ms + timing.late()) return stop(state, .late);
            state.in_flight = state.generation;
            state.in_flight_started_ms = woke.now_ms;
            state.pings +|= 1;
            return .{ .ping = state.generation };
        },
        .answered => |answered| {
            if (state.in_flight != answered.generation) return next(state, timing);
            state.in_flight = null;
            if (!state.armed or answered.generation != state.generation) return next(state, timing);
            return switch (answered.outcome) {
                .read => read: {
                    state.last_touch_ms = state.in_flight_started_ms;
                    break :read afterTouch(state, timing);
                },
                .missed => stop(state, .missed),
                .failed => stop(state, .failed),
            };
        },
    }
}

pub const ResendSkip = enum {
    stale,
    late,
};

pub fn resendSkip(state: *const State, timing: Timing, generation: u64, now_ms: i64) ?ResendSkip {
    if (!state.armed or state.in_flight != generation or state.generation != generation) return .stale;
    if (now_ms > due(state, timing) + timing.late()) return .late;
    return null;
}

pub fn resend(state: *State, timing: Timing, generation: u64, now_ms: i64) ?ResendSkip {
    if (resendSkip(state, timing, generation, now_ms)) |skip| return skip;
    state.in_flight_started_ms = now_ms;
    return null;
}

fn due(state: *const State, timing: Timing) i64 {
    return state.last_touch_ms + timing.interval();
}

fn afterTouch(state: *State, timing: Timing) Plan {
    if (due(state, timing) > state.request_started_ms + timing.cap_ms) return stop(state, .cap);
    return next(state, timing);
}

fn next(state: *const State, timing: Timing) Plan {
    if (state.in_flight != null) return .wait_for_answer;
    if (!state.armed) return .idle;
    return .{ .wait_until = due(state, timing) };
}

fn stop(state: *State, reason: Stop) Plan {
    state.armed = false;
    state.stopped = reason;
    return .{ .stopped = reason };
}

pub const Candidate = struct {
    gateway_with_direct_credential: bool,
    model: []const u8,
    prompt_caching: bool,
    reasoning: bool,
    model_has_efforts: bool,
};

pub const Skip = enum { not_claude, not_gateway, no_prompt_caching, budget_thinking };

pub fn skipReason(candidate: Candidate) ?Skip {
    if (!std.mem.startsWith(u8, candidate.model, "anthropic/")) return .not_claude;
    if (!candidate.gateway_with_direct_credential) return .not_gateway;
    if (!candidate.prompt_caching) return .no_prompt_caching;
    if (candidate.reasoning and !candidate.model_has_efforts) return .budget_thinking;
    return null;
}

const testing = std.testing;
const claude = Timing.claude;
