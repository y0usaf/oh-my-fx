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
