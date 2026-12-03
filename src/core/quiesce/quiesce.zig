const std = @import("std");

pub const State = struct {
    stop_at_ms: ?i64 = null,
    sent: bool = false,
};

pub const Event = union(enum) {
    start: Start,
    boundary: Boundary,
};

pub const Start = struct {
    stop_at_ms: ?i64 = null,
};

pub const Boundary = struct {
    now_ms: i64,
    stop_requested: bool = false,
    kind: Kind = .request,

    pub const Kind = enum {
        request,
        compaction,
        other,
    };
};

pub const Decision = enum { proceed, yield };

pub fn step(state: *State, event: Event) Decision {
    return switch (event) {
        .start => |start| onStart(state, start),
        .boundary => |boundary| onBoundary(state, boundary),
    };
}

fn onStart(state: *State, start: Start) Decision {
    state.* = .{ .stop_at_ms = start.stop_at_ms };
    return .proceed;
}

fn onBoundary(state: *State, boundary: Boundary) Decision {
    switch (boundary.kind) {
        .compaction, .other => return .proceed,
        .request => {},
    }
    if (!state.sent) {
        state.sent = true;
        return .proceed;
    }
    if (boundary.stop_requested) return .yield;
    if (state.stop_at_ms) |stop_at_ms| {
        if (boundary.now_ms >= stop_at_ms) return .yield;
    }
    return .proceed;
}

test "the first request of a prompt always goes out" {
    var state: State = .{};
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .start = .{ .stop_at_ms = 0 } }));
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 100, .stop_requested = true } }));
    try std.testing.expectEqual(Decision.yield, step(&state, .{ .boundary = .{ .now_ms = 100, .stop_requested = true } }));
}

test "a stop request yields at the next request after the first" {
    var state: State = .{};
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .start = .{} }));
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 10 } }));
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 20, .stop_requested = false } }));
    try std.testing.expectEqual(Decision.yield, step(&state, .{ .boundary = .{ .now_ms = 30, .stop_requested = true } }));
}

test "a deadline yields at or after its time and not before" {
    var state: State = .{};
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .start = .{ .stop_at_ms = 1000 } }));
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 0 } }));
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 999 } }));
    try std.testing.expectEqual(Decision.yield, step(&state, .{ .boundary = .{ .now_ms = 1000 } }));

    var fresh: State = .{};
    try std.testing.expectEqual(Decision.proceed, step(&fresh, .{ .start = .{ .stop_at_ms = 1000 } }));
    try std.testing.expectEqual(Decision.proceed, step(&fresh, .{ .boundary = .{ .now_ms = 2000 } }));
    try std.testing.expectEqual(Decision.yield, step(&fresh, .{ .boundary = .{ .now_ms = 2000 } }));
}

test "a compaction or another save never yields and does not count as the first request" {
    var state: State = .{};
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .start = .{ .stop_at_ms = 0 } }));
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 5000, .stop_requested = true, .kind = .compaction } }));
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 5000, .stop_requested = true, .kind = .other } }));
    try std.testing.expectEqual(false, state.sent);
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 5000, .kind = .request } }));
    try std.testing.expectEqual(Decision.yield, step(&state, .{ .boundary = .{ .now_ms = 5000, .kind = .request } }));
}

test "start forgets the last prompt" {
    var state: State = .{};
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .start = .{ .stop_at_ms = 500 } }));
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 100 } }));
    try std.testing.expectEqual(true, state.sent);

    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .start = .{} }));
    try std.testing.expectEqual(false, state.sent);
    try std.testing.expectEqual(null, state.stop_at_ms);
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = 1000 } }));
}

test "with no deadline and no stop request the turn never yields" {
    var state: State = .{};
    try std.testing.expectEqual(Decision.proceed, step(&state, .{ .start = .{} }));
    for (0..10) |i| {
        try std.testing.expectEqual(Decision.proceed, step(&state, .{ .boundary = .{ .now_ms = @intCast(i * 1000) } }));
    }
}
