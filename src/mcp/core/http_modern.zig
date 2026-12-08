const std = @import("std");
const trace = @import("../io/trace.zig");

pub const Kind = enum { call, idempotent };
pub const Phase = enum { idle, posted, relisting, done, lost, failed, cancelled };
pub const Answer = enum { result, failure, mismatch };
pub const Outcome = enum { result, failure, lost, http_failure, cancelled };

pub const Config = struct {
    max_attempts: u8 = 2,
};

pub const Event = union(enum) {
    send,
    answer: Answer,
    http_failure,
    stream_broken,
    too_large,
    relisted: bool,
    cancel,
};

pub const Effect = union(enum) {
    post,
    relist,
    close,
    deliver: struct { outcome: Outcome, maybe_ran: bool },
};

pub const max_effects = 2;

pub const Output = struct {
    effect_buffer: [max_effects]Effect = undefined,
    effect_count: usize = 0,
    transition: ?Transition = null,

    pub fn effects(output: *const Output) []const Effect {
        return output.effect_buffer[0..output.effect_count];
    }

    fn push(output: *Output, effect: Effect) void {
        std.debug.assert(output.effect_count < max_effects);
        output.effect_buffer[output.effect_count] = effect;
        output.effect_count += 1;
    }
};

pub const Transition = struct {
    event: []const u8,
    from: Phase,
    to: Phase,
    answer: ?Answer = null,
    ok: ?bool = null,
    ignored: bool = false,
    kind: Kind,
    attempts: u8,
    header_retries: u1,
    maybe_ran: bool,
};

pub const Exchange = struct {
    config: Config = .{},
    kind: Kind,
    phase: Phase = .idle,
    attempts: u8 = 0,
    header_retries: u1 = 0,
    maybe_ran: bool = false,

    pub fn init(config: Config, kind: Kind) Exchange {
        std.debug.assert(config.max_attempts > 0);
        return .{ .config = config, .kind = kind };
    }

    pub fn done(x: *const Exchange) bool {
        return switch (x.phase) {
            .done, .lost, .failed, .cancelled => true,
            else => false,
        };
    }

    pub fn step(x: *Exchange, event: Event, out: *Output) void {
        out.* = .{};
        const from = x.phase;
        var ignored = false;
        switch (event) {
            .send => if (x.phase == .idle) {
                x.attempts = 1;
                x.post(out);
            } else {
                ignored = true;
            },
            .answer => |answer| if (x.phase != .posted) {
                ignored = true;
            } else {
                out.push(.close);
                if (answer == .mismatch and x.kind == .call and x.header_retries == 0) {
                    x.phase = .relisting;
                    x.header_retries = 1;
                    out.push(.relist);
                } else {
                    x.finish(.done, if (answer == .result) .result else .failure, out);
                }
            },
            .http_failure => if (x.phase == .posted) x.finish(.failed, .http_failure, out) else {
                ignored = true;
            },
            .too_large => if (x.phase != .posted) {
                ignored = true;
            } else {
                x.maybe_ran = x.kind == .call;
                x.finish(.lost, .lost, out);
            },
            .stream_broken => if (x.phase != .posted) {
                ignored = true;
            } else if (x.kind == .idempotent and x.attempts < x.config.max_attempts) {
                x.attempts += 1;
                x.post(out);
            } else {
                x.maybe_ran = x.kind == .call;
                x.finish(.lost, .lost, out);
            },
            .relisted => |ok| if (x.phase != .relisting) {
                ignored = true;
            } else if (ok) {
                x.post(out);
            } else {
                x.finish(.done, .failure, out);
            },
            .cancel => if (x.phase == .posted or x.phase == .relisting) {
                if (x.phase == .posted) out.push(.close);
                x.finish(.cancelled, .cancelled, out);
            } else {
                ignored = true;
            },
        }
        out.transition = .{
            .event = @tagName(event),
            .from = from,
            .to = x.phase,
            .answer = if (event == .answer) event.answer else null,
            .ok = if (event == .relisted) event.relisted else null,
            .ignored = ignored,
            .kind = x.kind,
            .attempts = x.attempts,
            .header_retries = x.header_retries,
            .maybe_ran = x.maybe_ran,
        };
    }

    fn post(x: *Exchange, out: *Output) void {
        x.phase = .posted;
        out.push(.post);
    }

    fn finish(x: *Exchange, phase: Phase, outcome: Outcome, out: *Output) void {
        x.phase = phase;
        out.push(.{ .deliver = .{ .outcome = outcome, .maybe_ran = x.maybe_ran } });
    }
};

pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    var fields: [7]trace.Field = undefined;
    var count: usize = 0;
    if (t.answer) |a| {
        fields[count] = .{ .name = "answer", .value = .{ .string = switch (a) {
            .result => "result",
            .failure => "error",
            .mismatch => "mismatch",
        } } };
        count += 1;
    }
    if (t.ok) |ok| {
        fields[count] = .{ .name = "ok", .value = .{ .boolean = ok } };
        count += 1;
    }
    const projected = [_]trace.Field{
        .{ .name = "ignored", .value = .{ .boolean = t.ignored } },
        .{ .name = "kind", .value = .{ .string = @tagName(t.kind) } },
        .{ .name = "attempts", .value = .{ .int = t.attempts } },
        .{ .name = "header_retries", .value = .{ .int = t.header_retries } },
        .{ .name = "maybe_ran", .value = .{ .boolean = t.maybe_ran } },
    };
    @memcpy(fields[count..][0..projected.len], &projected);
    count += projected.len;
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "http",
        .instance = instance,
        .event = t.event,
        .from = @tagName(t.from),
        .to = @tagName(t.to),
        .effects = effect_names[0..out.effect_count],
        .data = fields[0..count],
    });
}

const testing = std.testing;

const World = struct {
    posts: u8 = 0,
    delivered: u8 = 0,
    relists: u8 = 0,
    closed: bool = false,
    cancelled: bool = false,
    posted: bool = false,
    relisting: bool = false,
};

const moves = [_]Event{
    .send,         .{ .answer = .result }, .{ .answer = .failure }, .{ .answer = .mismatch },
    .http_failure, .stream_broken,         .{ .relisted = true },   .{ .relisted = false },
    .cancel,       .too_large,
};

fn apply(x: *Exchange, w: *World, event: Event) !void {
    const before = x.*;
    var out: Output = .{};
    x.step(event, &out);
    const t = out.transition.?;
    if (t.ignored) {
        try testing.expectEqual(before, x.*);
        try testing.expectEqual(@as(usize, 0), out.effect_count);
        return;
    }
    if (event == .stream_broken or event == .too_large or event == .answer or event == .http_failure) w.posted = false;
    if (event == .relisted) w.relisting = false;
    for (out.effects()) |effect| switch (effect) {
        .post => {
            w.posts += 1;
            w.posted = true;
            w.closed = false;
            if (x.kind == .call) try testing.expect(w.posts <= 1 + w.relists);
            try testing.expect(w.posts <= x.config.max_attempts + w.relists);
        },
        .relist => {
            try testing.expect(x.kind == .call and event == .answer and event.answer == .mismatch);
            w.relists += 1;
            try testing.expect(w.relists <= 1);
            w.relisting = true;
        },
        .close => {
            try testing.expect(event == .cancel or event == .answer);
            try testing.expect(!w.closed);
            w.closed = true;
        },
        .deliver => |d| {
            w.delivered += 1;
            try testing.expect(w.delivered <= 1);
            if (d.maybe_ran) try testing.expect(d.outcome == .lost and x.kind == .call);
            if (d.outcome == .cancelled) try testing.expect(w.closed);
            if (event == .cancel) w.cancelled = true;
        },
    };
    if (event == .answer) try testing.expect(w.closed);
    if (event == .stream_broken and before.phase == .posted and x.kind == .call) try testing.expectEqual(Phase.lost, x.phase);
    if (event == .too_large and before.phase == .posted) try testing.expectEqual(Phase.lost, x.phase);
    if (event == .cancel) try testing.expect(x.phase == .cancelled);
    if (event == .relisted and !event.relisted) try testing.expectEqual(Phase.done, x.phase);
}

fn explore(x: Exchange, w: World, depth: usize, steps: *usize) !void {
    if (depth == 0) return;
    for (moves) |move| {
        var xc = x;
        var wc = w;
        try apply(&xc, &wc, move);
        steps.* += 1;
        try explore(xc, wc, depth - 1, steps);
    }
}
