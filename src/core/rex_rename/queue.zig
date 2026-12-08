pub const State = struct {
    waiting: bool = false,
    running: bool = false,
    stopped: bool = false,
};

pub const RequestResult = struct {
    state: State,
    keep_title: bool,
    start_task: bool,
};

pub fn request(state: State) RequestResult {
    if (state.stopped) return .{ .state = state, .keep_title = false, .start_task = false };
    var next = state;
    next.waiting = true;
    next.running = true;
    return .{ .state = next, .keep_title = true, .start_task = !state.running };
}

pub const TakeResult = struct {
    state: State,
    apply_title: bool,
};

pub fn take(state: State) TakeResult {
    var next = state;
    if (state.waiting and !state.stopped) {
        next.waiting = false;
        return .{ .state = next, .apply_title = true };
    }
    next.waiting = false;
    next.running = false;
    return .{ .state = next, .apply_title = false };
}

pub fn startFailed(state: State) State {
    var next = state;
    next.waiting = false;
    next.running = false;
    return next;
}

pub fn stop(state: State) State {
    var next = state;
    next.stopped = true;
    return next;
}
