const std = @import("std");
const request = @import("request.zig");
const trace = @import("../io/trace.zig");

pub const Phase = enum { idle, connecting, ready, backoff, failed };
pub const Handle = u32;
pub const max_calls = 24;

pub const Config = struct {
    max_attempts: u8 = 8,
    stable_ms: u32 = 60_000,
    idle_ms: u32 = 0,
    lost_limit: u8 = 2,
};

pub fn limitsFor(idle_ms: u32) Config {
    var config: Config = .{ .idle_ms = idle_ms };
    if (idle_ms != 0) config.stable_ms = @min(config.stable_ms, idle_ms);
    return config;
}

pub const Event = union(enum) {
    asked: struct { call: Handle, allowed: bool },
    need,
    cancel: Handle,
    drop: struct { keep: bool },
    up,
    down,
    backoff_over,
    stable,
    idle_over,
    listed: bool,
    answered: Handle,
    lost: Handle,
};

pub const End = enum { denied, failed, cancelled, lost };

pub const Effect = union(enum) {
    connect,
    send: Handle,
    end: struct { call: Handle, end: End },
    list,
    refuse_need,
    arm_backoff: u32,
    arm_stable: u32,
    teardown,
    arm_idle: u32,
    list_kept,
};

pub const Projection = struct {
    phase: Phase,
    attempts: u8,
    need: bool,
    waiting: u32,
    sent: u32,
    state: u8,
    retry: bool,
    listing: bool,
    lost: u8,
};

pub const Output = struct {
    effect_buffer: [max_calls + 4]Effect = undefined,
    effect_count: usize = 0,
    action: []const u8 = "",
    ignored: bool = false,
    n: u32 = 0,
    mid: ?Projection = null,
    mid_action: []const u8 = "connect",

    pub fn effects(out: *const Output) []const Effect {
        return out.effect_buffer[0..out.effect_count];
    }

    fn emit(out: *Output, effect: Effect) void {
        out.effect_buffer[out.effect_count] = effect;
        out.effect_count += 1;
    }
};

pub const Call = struct {
    used: bool = false,
    handle: Handle = 0,
    n: u32 = 0,
    sent: bool = false,
};

pub const Gate = struct {
    config: Config,
    phase: Phase = .idle,
    attempts: u8 = 0,
    need: bool = false,
    retry: bool = false,
    kept: bool = false,
    listing: bool = false,
    lost: u8 = 0,
    calls: [max_calls]Call = @splat(.{}),
    last: u32 = 0,

    pub fn init(config: Config) Gate {
        return .{ .config = config };
    }

    pub fn step(s: *Gate, event: Event, out: *Output) error{TooManyCalls}!void {
        switch (event) {
            .asked => |a| {
                const open = for (&s.calls) |*c| {
                    if (!c.used) break c;
                } else if (a.allowed and s.phase != .failed) return error.TooManyCalls else null;
                s.last += 1;
                out.action = "ask";
                out.n = s.last;
                if (!a.allowed) return out.emit(.{ .end = .{ .call = a.call, .end = .denied } });
                if (s.phase == .failed) return out.emit(.{ .end = .{ .call = a.call, .end = .failed } });
                open.?.* = .{ .used = true, .handle = a.call, .n = s.last, .sent = s.phase == .ready };
                if (s.phase == .ready) out.emit(.{ .send = a.call }) else s.connect(out);
            },
            .need => {
                out.action = "need";
                if (s.phase == .idle and s.kept) return ignoreWith(out, .list_kept);
                switch (s.phase) {
                    .ready => {
                        s.listing = true;
                        out.emit(.list);
                        return;
                    },
                    .failed => return ignoreWith(out, .refuse_need),
                    else => if (s.need) return ignore(out),
                }
                s.need = true;
                s.connect(out);
            },
            .cancel => |handle| {
                out.action = "cancel";
                const c = s.find(handle) orelse return ignore(out);
                out.n = c.n;
                if (c.sent) return ignore(out);
                out.emit(.{ .end = .{ .call = handle, .end = .cancelled } });
                c.* = .{};
            },
            .drop => |d| {
                out.action = "drop";
                out.emit(.teardown);
                for (&s.calls) |*c| if (c.used and (c.sent or !d.keep)) {
                    out.emit(.{ .end = .{ .call = c.handle, .end = .cancelled } });
                    c.* = .{};
                };
                s.phase = .idle;
                s.attempts = 0;
                s.lost = 0;
                if (s.need and !d.keep) out.emit(.refuse_need);
                s.need = s.need and d.keep;
                s.retry = false;
                s.kept = false;
                s.listing = false;
                s.connect(out);
            },
            .up => {
                out.action = "up";
                if (s.phase != .connecting) return ignore(out);
                s.phase = .ready;
                s.lost = 0;
                s.retry = false;
                const relist = s.kept;
                s.kept = false;
                if (s.need or relist) {
                    out.emit(.list);
                    s.listing = true;
                }
                s.need = false;
                for (&s.calls) |*c| if (c.used and !c.sent) {
                    c.sent = true;
                    out.emit(.{ .send = c.handle });
                };
                out.emit(.{ .arm_stable = s.config.stable_ms });
                s.armIdle(out);
            },
            .down => {
                out.action = "down";
                if (s.phase != .connecting and s.phase != .ready) return ignore(out);
                s.lost = 0;
                const gave_up = s.attempts >= s.config.max_attempts;
                s.retry = !gave_up;
                s.kept = false;
                s.listing = false;
                for (&s.calls) |*c| if (c.used) {
                    out.emit(.{ .end = .{ .call = c.handle, .end = if (c.sent) .lost else .failed } });
                    c.* = .{};
                };
                if (gave_up) {
                    s.phase = .failed;
                    if (s.need) out.emit(.refuse_need);
                    s.need = false;
                } else {
                    s.phase = .backoff;
                    out.emit(.{ .arm_backoff = request.reconnectDelay(s.attempts -| 1) });
                }
            },
            .backoff_over => {
                out.action = "backoff_over";
                if (s.phase != .backoff) return ignore(out);
                s.phase = .idle;
                s.connect(out);
            },
            .stable => {
                out.action = "stable";
                if (s.phase != .ready or s.attempts == 0) return ignore(out);
                s.attempts = 0;
                s.armIdle(out);
            },
            .idle_over => {
                out.action = "idle";
                if (s.phase != .ready or !s.quiet() or s.attempts != 0) return ignore(out);
                out.emit(.teardown);
                s.phase = .idle;
                s.retry = false;
                s.kept = true;
            },
            .answered => |handle| {
                out.action = "answer";
                const c = s.find(handle) orelse return ignore(out);
                out.n = c.n;
                if (!c.sent) return ignore(out);
                s.lost = 0;
                c.* = .{};
                if (s.phase == .ready) s.armIdle(out);
            },
            .listed => {
                out.action = "listed";
                if (!s.listing) return ignore(out);
                s.listing = false;
                if (s.phase == .ready) s.armIdle(out);
            },
            .lost => |handle| {
                out.action = "lose";
                const c = s.find(handle) orelse return ignore(out);
                out.n = c.n;
                if (!c.sent) return ignore(out);
                c.* = .{};
                if (s.lost < s.config.lost_limit) s.lost += 1;
                s.restartIfLosing(out);
            },
        }
    }

    fn quiet(s: *const Gate) bool {
        if (s.need or s.listing) return false;
        for (s.calls) |c| if (c.used) return false;
        return true;
    }

    fn armIdle(s: *const Gate, out: *Output) void {
        if (s.config.idle_ms > 0 and s.quiet()) out.emit(.{ .arm_idle = s.config.idle_ms });
    }

    fn connect(s: *Gate, out: *Output) void {
        if (s.phase != .idle or !(s.demand() or s.retry) or s.attempts >= s.config.max_attempts) return;
        out.mid = s.project(out.n);
        s.phase = .connecting;
        s.attempts += 1;
        out.emit(.connect);
    }

    fn restartIfLosing(s: *Gate, out: *Output) void {
        if (s.phase != .ready or s.lost != s.config.lost_limit or s.anySent()) return;
        out.mid = s.project(out.n);
        out.mid_action = "restart";
        out.emit(.teardown);
        s.phase = .idle;
        s.attempts = 0;
        s.lost = 0;
        s.listing = false;
    }

    fn anySent(s: *const Gate) bool {
        for (s.calls) |c| if (c.used and c.sent) return true;
        return false;
    }

    pub fn demand(s: *const Gate) bool {
        if (s.need) return true;
        for (s.calls) |c| if (c.used and !c.sent) return true;
        return false;
    }

    fn find(s: *Gate, handle: Handle) ?*Call {
        for (&s.calls) |*c| if (c.used and c.handle == handle) return c;
        return null;
    }

    pub fn project(s: *const Gate, n: u32) Projection {
        var p: Projection = .{ .phase = s.phase, .attempts = s.attempts, .need = s.need, .waiting = 0, .sent = 0, .state = if (n == 0) 0 else 3, .retry = s.retry, .listing = s.listing, .lost = s.lost };
        for (s.calls) |c| if (c.used) {
            if (c.sent) p.sent += 1 else p.waiting += 1;
            if (c.n == n) p.state = if (c.sent) 2 else 1;
        };
        return p;
    }

    fn ignore(out: *Output) void {
        out.ignored = true;
    }

    fn ignoreWith(out: *Output, effect: Effect) void {
        out.ignored = true;
        out.emit(effect);
    }
};

pub fn writeTrace(writer: *trace.Writer, instance: []const u8, s: *const Gate, event: Event, out: *const Output) std.Io.Writer.Error!void {
    if (out.action.len == 0) return;
    if (out.mid) |mid| {
        try record(writer, instance, s, event, out, out.action, mid);
        return record(writer, instance, s, event, out, out.mid_action, s.project(out.n));
    }
    try record(writer, instance, s, event, out, out.action, s.project(out.n));
}

fn record(writer: *trace.Writer, instance: []const u8, s: *const Gate, event: Event, out: *const Output, action: []const u8, p: Projection) std.Io.Writer.Error!void {
    try writer.write(.{
        .machine = "engine",
        .instance = instance,
        .event = action,
        .from = "",
        .to = "",
        .data = &.{
            .{ .name = "ignored", .value = .{ .boolean = out.ignored } },
            .{ .name = "n", .value = .{ .int = @min(out.n, 1 << 30) } },
            .{ .name = "allowed", .value = .{ .boolean = event == .asked and event.asked.allowed } },
            .{ .name = "keep", .value = .{ .boolean = event == .drop and event.drop.keep } },
            .{ .name = "phase", .value = .{ .int = @backingInt(p.phase) } },
            .{ .name = "attempts", .value = .{ .int = p.attempts } },
            .{ .name = "need", .value = .{ .boolean = p.need } },
            .{ .name = "waiting", .value = .{ .int = p.waiting } },
            .{ .name = "sent", .value = .{ .int = p.sent } },
            .{ .name = "state", .value = .{ .int = p.state } },
            .{ .name = "retry", .value = .{ .boolean = p.retry } },
            .{ .name = "listing", .value = .{ .boolean = p.listing } },
            .{ .name = "max", .value = .{ .int = s.config.max_attempts } },
            .{ .name = "lost", .value = .{ .int = p.lost } },
            .{ .name = "lost_limit", .value = .{ .int = s.config.lost_limit } },
        },
    });
}

const testing = std.testing;

const World = struct {
    const max_n = 512;
    allowed: [max_n]bool = @splat(false),
    went_out: [max_n]bool = @splat(false),
    downs: u32 = 0,

    fn check(w: *World, s: *const Gate, before: *const Gate, event: Event, out: *const Output) !void {
        if (event == .asked and out.n > 0 and out.n < max_n) w.allowed[out.n] = event.asked.allowed;
        for (out.effects()) |effect| switch (effect) {
            .send => |h| {
                const n = for (s.calls) |c| {
                    if (c.used and c.handle == h) break c.n;
                } else unreachable;
                try testing.expect(w.allowed[n]);
                try testing.expectEqual(Phase.ready, s.phase);
                w.went_out[n] = true;
            },
            .connect => {
                const mid = out.mid.?;
                try testing.expect(mid.phase == .idle and (mid.need or mid.waiting > 0 or mid.retry));
                try testing.expect(mid.attempts < s.config.max_attempts);
            },
            .end => |e| if (e.end == .denied) try testing.expect(event == .asked and !event.asked.allowed),
            .list => try testing.expect(s.phase == .ready),
            .refuse_need => try testing.expect(s.phase == .failed or (event == .drop and !event.drop.keep)),
            .list_kept => try testing.expect(s.phase == .idle and s.kept),
            else => {},
        };
        try testing.expect(s.attempts <= s.config.max_attempts);
        try testing.expect(s.lost <= s.config.lost_limit);
        if (!out.ignored and (event == .up or event == .down or event == .drop or event == .answered)) try testing.expectEqual(@as(u8, 0), s.lost);
        var torn_down = false;
        for (out.effects()) |effect| torn_down = torn_down or effect == .teardown;
        if (torn_down and event != .drop and event != .idle_over) {
            try testing.expect(event == .lost);
            try testing.expect(before.lost + 1 >= s.config.lost_limit);
            try testing.expectEqual(@as(u32, 0), s.project(0).sent);
        }
        if (!out.ignored) switch (event) {
            .down => w.downs += 1,
            .stable, .drop => w.downs = 0,
            else => {},
        };
        try testing.expect(w.downs <= @as(u32, s.config.max_attempts) + 1);
        if (s.retry) try testing.expect(w.downs > 0 and (s.phase == .backoff or s.phase == .idle or s.phase == .connecting));
        if (s.phase == .failed) try testing.expectEqual(s.config.max_attempts, s.attempts);
        const p = s.project(0);
        if (p.sent > 0) try testing.expectEqual(Phase.ready, s.phase);
        if (s.phase == .failed or s.phase == .ready) try testing.expect(!s.need and p.waiting == 0);
        if (s.listing) try testing.expectEqual(Phase.ready, s.phase);
        if (event == .idle_over and !out.ignored) try testing.expect(!before.listing);
        if ((before.phase == .connecting or before.phase == .ready) and (s.phase == .backoff or s.phase == .failed)) try testing.expectEqual(@as(u32, 0), p.waiting);
        try testing.expect(!(s.phase == .idle and (s.demand() or s.retry) and s.attempts < s.config.max_attempts));
        if (out.ignored and out.mid == null) try testing.expectEqualDeep(before.project(0), s.project(0));
        switch (event) {
            .up => if (before.phase == .connecting and before.need) {
                var listed = false;
                for (out.effects()) |effect| listed = listed or effect == .list;
                try testing.expect(listed);
            },
            .answered, .cancel => |h| for (before.calls) |c| if (c.used and c.handle == h and c.sent == (event == .cancel)) {
                try testing.expect(out.ignored);
            },
            .drop => |d| {
                try testing.expect(s.attempts <= 1);
                if (before.need and !d.keep) {
                    var refused = false;
                    for (out.effects()) |effect| refused = refused or effect == .refuse_need;
                    try testing.expect(refused);
                }
            },
            .idle_over => {
                var tore = false;
                for (out.effects()) |effect| {
                    try testing.expect(std.meta.activeTag(effect) != .end);
                    tore = tore or effect == .teardown;
                }
                if (tore) try testing.expect(before.phase == .ready and before.quiet() and before.attempts == 0);
                if (!out.ignored) {
                    try testing.expectEqual(Phase.idle, s.phase);
                    try testing.expect(!s.retry);
                    try testing.expect(s.kept);
                }
            },
            else => {},
        }
    }
};

const alphabet = [_]Event{
    .{ .asked = .{ .call = 1, .allowed = true } },
    .{ .asked = .{ .call = 2, .allowed = true } },
    .{ .asked = .{ .call = 3, .allowed = false } },
    .need,
    .{ .cancel = 1 },
    .{ .drop = .{ .keep = true } },
    .{ .drop = .{ .keep = false } },
    .up,
    .down,
    .backoff_over,
    .stable,
    .idle_over,
    .{ .listed = true },
    .{ .listed = false },
    .{ .answered = 1 },
    .{ .answered = 2 },
    .{ .lost = 1 },
    .{ .lost = 2 },
};

fn walk(s: Gate, w: World, depth: usize) !void {
    if (depth == 0) return;
    for (alphabet) |event| {
        if (event == .asked and find2(&s, event.asked.call)) continue;
        var next = s;
        var nw = w;
        var out: Output = .{};
        try next.step(event, &out);
        try nw.check(&next, &s, event, &out);
        try walk(next, nw, depth - 1);
    }
}

fn find2(s: *const Gate, handle: Handle) bool {
    for (s.calls) |c| if (c.used and c.handle == handle) return true;
    return false;
}
