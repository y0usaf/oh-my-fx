const std = @import("std");
const trace = @import("../io/trace.zig");

pub const Config = struct {
    max_requests: u8 = 10,
};

pub const Phase = enum { idle, sent, asking, backoff, done };

pub const Outcome = enum {
    none,
    result,
    failure,
    lost,
    http_failure,
    cancelled,
    rounds_exceeded,
    unsupported_input,
    malformed,
};

pub const Answer = union(enum) {
    ended: Outcome,
    malformed,
    input_required: struct { requests: u8, state: bool, supported: bool },
};

pub const Event = union(enum) {
    start,
    answered: Answer,
    provided,
    backoff_elapsed,
    cancel,
};

pub const Effect = union(enum) {
    send: struct { round: u8, state: u8, responses: u8 },
    ask_host,
    arm_backoff: u32,
    deliver: Outcome,
};

pub const Output = struct {
    effect_buffer: [2]Effect = undefined,
    effect_count: usize = 0,
    action: []const u8 = "",
    from: Phase = .idle,
    ignored: bool = false,

    pub fn effects(out: *const Output) []const Effect {
        return out.effect_buffer[0..out.effect_count];
    }

    fn push(out: *Output, effect: Effect) void {
        out.effect_buffer[out.effect_count] = effect;
        out.effect_count += 1;
    }
};

pub const Chain = struct {
    config: Config,
    phase: Phase = .idle,
    round: u8 = 0,
    last_state: u8 = 0,
    requested: u8 = 0,
    supported: bool = true,
    sent_state: u8 = 0,
    responded: u8 = 0,
    outcome: Outcome = .none,
    state_only: u8 = 0,

    pub fn init(config: Config) Chain {
        return .{ .config = config };
    }

    pub fn step(c: *Chain, event: Event, out: *Output) void {
        out.* = .{ .from = c.phase };
        switch (event) {
            .start => {
                out.action = "start";
                if (c.phase != .idle) return c.ignore(out);
                c.send(0, out);
            },
            .answered => |answer| {
                out.action = switch (answer) {
                    .ended => "ended",
                    .malformed => "malformed",
                    .input_required => "input_required",
                };
                if (c.phase != .sent) return c.ignore(out);
                switch (answer) {
                    .ended => |o| c.end(o, out),
                    .malformed => c.end(.malformed, out),
                    .input_required => |r| c.inputRequired(r.requests, r.state, r.supported, out),
                }
            },
            .provided => {
                out.action = "provide";
                if (c.phase != .asking) return c.ignore(out);
                c.state_only = 0;
                c.send(c.requested, out);
            },
            .backoff_elapsed => {
                out.action = "backoff_done";
                if (c.phase != .backoff) return c.ignore(out);
                c.send(0, out);
            },
            .cancel => {
                out.action = "cancel";
                if (c.phase != .sent and c.phase != .asking and c.phase != .backoff) return c.ignore(out);
                c.end(.cancelled, out);
            },
        }
    }

    fn inputRequired(c: *Chain, requests: u8, state: bool, supported: bool, out: *Output) void {
        if (requests == 0 and !state) {
            out.action = "malformed";
            return c.end(.malformed, out);
        }
        c.requested = requests;
        c.supported = supported;
        c.last_state = if (state) c.round else 0;
        if (c.round >= c.config.max_requests) return c.end(.rounds_exceeded, out);
        if (requests > 0 and !supported) return c.end(.unsupported_input, out);
        if (requests > 0) {
            c.phase = .asking;
            return out.push(.ask_host);
        }
        c.phase = .backoff;
        out.push(.{ .arm_backoff = @min(@as(u32, 250), @as(u32, 50) << @intCast(@min(c.state_only, 3))) });
        c.state_only += 1;
    }

    fn send(c: *Chain, responses: u8, out: *Output) void {
        c.phase = .sent;
        c.round += 1;
        c.sent_state = c.last_state;
        c.responded = responses;
        out.push(.{ .send = .{ .round = c.round, .state = c.sent_state, .responses = responses } });
    }

    fn end(c: *Chain, outcome: Outcome, out: *Output) void {
        c.phase = .done;
        c.outcome = outcome;
        out.push(.{ .deliver = outcome });
    }

    fn ignore(_: *Chain, out: *Output) void {
        out.ignored = true;
    }
};

pub fn writeTrace(writer: *trace.Writer, instance: []const u8, c: *const Chain, out: *const Output) std.Io.Writer.Error!void {
    try writer.write(.{
        .machine = "mrtr",
        .instance = instance,
        .event = out.action,
        .from = @tagName(out.from),
        .to = @tagName(c.phase),
        .data = &.{
            .{ .name = "ignored", .value = .{ .boolean = out.ignored } },
            .{ .name = "round", .value = .{ .int = c.round } },
            .{ .name = "last_state", .value = .{ .int = c.last_state } },
            .{ .name = "requested", .value = .{ .int = c.requested } },
            .{ .name = "supported", .value = .{ .boolean = c.supported } },
            .{ .name = "sent_state", .value = .{ .int = c.sent_state } },
            .{ .name = "responded", .value = .{ .int = c.responded } },
            .{ .name = "outcome", .value = .{ .string = @tagName(c.outcome) } },
        },
    });
}

const testing = std.testing;

const World = struct {
    brought: u8 = 0,
    sent_done: bool = false,

    fn check(w: *World, c: *const Chain, before: Phase, event: Event, out: *const Output) !void {
        if (event == .answered and event.answered == .input_required and before == .sent and !out.ignored) {
            const r = event.answered.input_required;
            if (r.requests > 0 or r.state) w.brought = if (r.state) c.round else 0;
        }
        for (out.effects()) |e| if (e == .send and before == .done) {
            w.sent_done = true;
        };
        try testing.expect(c.round <= c.config.max_requests);
        if (c.phase == .sent) {
            try testing.expectEqual(w.brought, c.sent_state);
            try testing.expectEqual(c.requested, c.responded);
        }
        if (c.phase == .asking) try testing.expect(c.supported);
        if (c.phase == .backoff) try testing.expect(w.brought != 0);
        try testing.expect(!w.sent_done);
        if (event == .cancel and (before == .sent or before == .asking or before == .backoff)) try testing.expectEqual(Phase.done, c.phase);
        for (out.effects()) |e| if (e == .send) {
            try testing.expectEqual(c.sent_state, e.send.state);
            try testing.expectEqual(c.responded, e.send.responses);
        };
    }
};

fn explore(c: Chain, w: World, depth: u8) !void {
    if (depth == 0) return;
    const answers = [_]Answer{
        .{ .ended = .result },                                                        .{ .ended = .lost },
        .malformed,                                                                   .{ .input_required = .{ .requests = 0, .state = true, .supported = true } },
        .{ .input_required = .{ .requests = 2, .state = true, .supported = true } },  .{ .input_required = .{ .requests = 1, .state = false, .supported = true } },
        .{ .input_required = .{ .requests = 1, .state = true, .supported = false } }, .{ .input_required = .{ .requests = 0, .state = false, .supported = true } },
    };
    var events: [12]Event = undefined;
    var n: usize = 0;
    for ([_]Event{ .start, .provided, .backoff_elapsed, .cancel }) |e| {
        events[n] = e;
        n += 1;
    }
    for (answers) |a| {
        events[n] = .{ .answered = a };
        n += 1;
    }
    for (events[0..n]) |event| {
        var next = c;
        var nw = w;
        const before = next.phase;
        var out: Output = .{};
        next.step(event, &out);
        try nw.check(&next, before, event, &out);
        try explore(next, nw, depth - 1);
    }
}
