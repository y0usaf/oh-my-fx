const std = @import("std");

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

test "the first request starts the task and later ones only replace the title" {
    const first = request(.{});
    try std.testing.expect(first.keep_title and first.start_task);
    const second = request(first.state);
    try std.testing.expect(second.keep_title and !second.start_task);

    const applied = take(second.state);
    try std.testing.expect(applied.apply_title);
    const ended = take(applied.state);
    try std.testing.expect(!ended.apply_title);
    try std.testing.expect(!ended.state.running);

    try std.testing.expect(request(ended.state).start_task);
}

test "after the stop no title applies and no task starts" {
    const queued = request(.{});
    const stopped = stop(queued.state);
    try std.testing.expect(!take(stopped).apply_title);
    const late = request(stopped);
    try std.testing.expect(!late.keep_title and !late.start_task);
}

test "a task that cannot start drops its title and lets the next request start one" {
    const queued = request(.{});
    const failed = startFailed(queued.state);
    try std.testing.expect(!failed.waiting and !failed.running);
    try std.testing.expect(request(failed).start_task);
}
