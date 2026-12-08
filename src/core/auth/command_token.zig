pub const Gen = u32;

pub const Reason = enum { helper };

pub const max_waiters: u16 = 1024;

pub const State = struct {
    cached: Gen = 0,
    cached_expired: bool = false,
    running: bool = false,
    waiters: u16 = 0,
    newest: Gen = 0,
    closed: bool = false,
};

pub const Plan = union(enum) {
    send: Gen,
    wait,
    start_and_wait,
    deliver: Gen,
    fail_waiters: Reason,
    fail: Reason,
    stop_run,
    none,
};

pub fn need(state: *State) Plan {
    if (state.closed) return .{ .fail = .helper };
    if (state.cached != 0 and !state.cached_expired) return .{ .send = state.cached };
    return joinOrStart(state);
}

pub fn shutdown(state: *State) Plan {
    state.closed = true;
    state.waiters = 0;
    if (!state.running) return .none;
    state.running = false;
    return .stop_run;
}

pub fn deliverable(state: *const State, has_token: bool) bool {
    return has_token and state.cached != 0 and !state.cached_expired;
}

pub fn printed(state: *State) Plan {
    if (!state.running) return .none;
    state.newest += 1;
    state.cached = state.newest;
    state.cached_expired = false;
    state.running = false;
    state.waiters = 0;
    return .{ .deliver = state.newest };
}

pub fn runEnded(state: *State) Plan {
    if (!state.running) return .none;
    state.running = false;
    state.waiters = 0;
    return .{ .fail_waiters = .helper };
}

pub fn refused(state: *State, sent: Gen) void {
    if (sent != 0 and state.cached == sent) {
        state.cached = 0;
        state.cached_expired = false;
    }
}

pub fn expired(state: *State, gen: Gen) void {
    if (gen != 0 and state.cached == gen) state.cached_expired = true;
}

pub fn cancelled(state: *State, was_waiting: bool) Plan {
    if (!was_waiting) return .none;
    if (state.waiters > 0) state.waiters -= 1;
    if (state.waiters == 0 and state.running) {
        state.running = false;
        return .stop_run;
    }
    return .none;
}

fn joinOrStart(state: *State) Plan {
    if (state.waiters == max_waiters) return .{ .fail = .helper };
    state.waiters += 1;
    if (state.running) return .wait;
    state.running = true;
    return .start_and_wait;
}
