const std = @import("std");
const trace = @import("../io/trace.zig");

pub const Era = enum { modern, legacy };
pub const Cache = enum { none, fresh, stale };
pub const Pending = enum { none, first, next };
pub const Generation = u64;

pub const Config = struct {
    max_pages: u32 = 100,
};

pub const Event = union(enum) {
    process_started: Era,
    need,
    page_received: struct { more: bool, ttl_ms: u32, now_ms: i64 },
    invalid_cursor,
    page_refused,
    page_failed,
    invalidated,
    expired: Generation,
};

pub const Effect = union(enum) {
    send_page: Pending,
    discard_pages,
    publish: bool,
    fail,
    serve_last,
    serve,
    arm_expiry: struct { generation: Generation, after_ms: u32 },
};

pub const max_effects = 2;

pub const Answer = enum { none, list, last_good, failure };

pub const Projection = struct {
    era: ?Era,
    process: u32,
    generation: Generation,
    cache: Cache,
    cache_generation: Generation,
    cached_zero: bool,
    cached_lapsed: bool,
    listing: bool,
    start_generation: Generation,
    page: u32,
    restarts: u1,
    zero_ttl: bool,
    lapsed: bool,
    pending: Pending,
    waiting: bool,
    answer: Answer,
    refused: bool,
};

pub const Transition = struct {
    event: []const u8,
    more: ?bool = null,
    ttl_zero: ?bool = null,
    lapse: ?bool = null,
    era: ?Era = null,
    state: Projection,
};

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

pub const StepError = error{
    NotReady,
    Listing,
};

pub const Catalog = struct {
    config: Config = .{},
    era: ?Era = null,
    process: u32 = 0,
    generation: Generation = 0,
    cache: Cache = .none,
    cache_generation: Generation = 0,
    cached_zero: bool = false,
    cached_lapsed: bool = false,
    listing: bool = false,
    start_generation: Generation = 0,
    page: u32 = 0,
    restarts: u1 = 0,
    ttl_min: u32 = std.math.maxInt(u32),
    due_ms: ?i64 = null,
    lapsed: bool = false,
    pending: Pending = .none,
    waiting: bool = false,
    answer: Answer = .none,
    refused: bool = false,

    pub fn init(config: Config) Catalog {
        std.debug.assert(config.max_pages > 0);
        return .{ .config = config };
    }

    pub fn step(c: *Catalog, event: Event, out: *Output) StepError!void {
        out.* = .{};
        var lapse = false;
        switch (event) {
            .process_started => |era| {
                if (c.listing) return error.Listing;
                c.process += 1;
                c.era = era;
                c.refused = false;
                c.invalidate();
            },
            .need => {
                if (c.era == null) return error.NotReady;
                if (c.listing) {
                    c.waiting = true;
                } else if (c.cache == .fresh) {
                    out.push(.serve);
                } else {
                    c.listing = true;
                    c.waiting = true;
                    c.restarts = 0;
                    c.startListing(out);
                }
            },
            .page_received => |page| {
                if (c.pending == .none) return error.NotReady;
                if (c.due_ms) |due| lapse = c.era == .modern and due <= page.now_ms;
                c.lapsed = c.lapsed or lapse;
                c.page += 1;
                c.ttl_min = @min(c.ttl_min, page.ttl_ms);
                if (page.ttl_ms > 0) {
                    const due = page.now_ms +| page.ttl_ms;
                    c.due_ms = if (c.due_ms) |earlier| @min(earlier, due) else due;
                }
                if (page.more and c.page < c.config.max_pages) {
                    c.pending = .next;
                    out.push(.{ .send_page = .next });
                } else c.finish(out, page.now_ms);
            },
            .invalid_cursor => {
                if (c.pending != .next) return error.NotReady;
                if (c.restarts == 0) {
                    c.restarts = 1;
                    out.push(.discard_pages);
                    c.startListing(out);
                } else {
                    c.refused = true;
                    c.failListing(out);
                }
            },
            .page_refused => {
                if (c.pending == .none) return error.NotReady;
                c.refused = true;
                c.failListing(out);
            },
            .page_failed => {
                if (c.pending == .none) return error.NotReady;
                c.failListing(out);
            },
            .invalidated => c.invalidate(),
            .expired => |generation| {
                if (generation != c.generation or c.cache != .fresh or c.era != .modern) return;
                c.cache = .stale;
            },
        }
        out.transition = .{
            .event = @tagName(event),
            .more = if (event == .page_received) event.page_received.more else null,
            .ttl_zero = if (event == .page_received) event.page_received.ttl_ms == 0 else null,
            .lapse = if (event == .page_received) lapse else null,
            .era = if (event == .process_started) event.process_started else null,
            .state = c.projection(),
        };
    }

    pub fn projection(c: *const Catalog) Projection {
        return .{
            .era = c.era,
            .process = c.process,
            .generation = c.generation,
            .cache = c.cache,
            .cache_generation = c.cache_generation,
            .cached_zero = c.cached_zero,
            .cached_lapsed = c.cached_lapsed,
            .listing = c.listing,
            .start_generation = c.start_generation,
            .page = c.page,
            .restarts = c.restarts,
            .zero_ttl = c.ttl_min == 0,
            .lapsed = c.lapsed,
            .pending = c.pending,
            .waiting = c.waiting,
            .answer = c.answer,
            .refused = c.refused,
        };
    }

    fn invalidate(c: *Catalog) void {
        c.generation += 1;
        if (c.cache == .fresh) c.cache = .stale;
    }

    fn startListing(c: *Catalog, out: *Output) void {
        c.start_generation = c.generation;
        c.page = 0;
        c.ttl_min = std.math.maxInt(u32);
        c.due_ms = null;
        c.lapsed = false;
        c.pending = .first;
        out.push(.{ .send_page = .first });
    }

    fn finish(c: *Catalog, out: *Output, now_ms: i64) void {
        const zero = c.ttl_min == 0;
        const fresh = c.start_generation == c.generation and (c.era == .legacy or (!zero and !c.lapsed));
        c.cache = if (fresh) .fresh else .stale;
        c.cache_generation = c.start_generation;
        c.cached_zero = zero;
        c.cached_lapsed = c.lapsed;
        c.answer = .list;
        c.refused = false;
        c.endListing();
        out.push(.{ .publish = fresh });
        if (fresh and c.era == .modern) out.push(.{ .arm_expiry = .{
            .generation = c.generation,
            .after_ms = @intCast(c.due_ms.? - now_ms),
        } });
    }

    fn failListing(c: *Catalog, out: *Output) void {
        c.answer = if (c.cache == .none) .failure else .last_good;
        c.endListing();
        out.push(if (c.answer == .failure) .fail else .serve_last);
    }

    fn endListing(c: *Catalog) void {
        c.listing = false;
        c.pending = .none;
        c.waiting = false;
    }
};

pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    const s = t.state;
    var fields: [20]trace.Field = undefined;
    var count: usize = 0;
    if (t.more) |more| {
        fields[0] = .{ .name = "more", .value = .{ .boolean = more } };
        fields[1] = .{ .name = "ttl_zero", .value = .{ .boolean = t.ttl_zero.? } };
        fields[2] = .{ .name = "lapse", .value = .{ .boolean = t.lapse.? } };
        count = 3;
    }
    if (t.era) |era| {
        fields[count] = .{ .name = "arg_era", .value = .{ .string = @tagName(era) } };
        count += 1;
    }
    const projected = [_]trace.Field{
        .{ .name = "era", .value = .{ .string = if (s.era) |e| @tagName(e) else "none" } },
        .{ .name = "process", .value = .{ .int = s.process } },
        .{ .name = "gen", .value = .{ .int = @intCast(s.generation) } },
        .{ .name = "cache", .value = .{ .string = @tagName(s.cache) } },
        .{ .name = "cache_gen", .value = .{ .int = @intCast(s.cache_generation) } },
        .{ .name = "cached_zero", .value = .{ .boolean = s.cached_zero } },
        .{ .name = "cached_lapsed", .value = .{ .boolean = s.cached_lapsed } },
        .{ .name = "listing", .value = .{ .boolean = s.listing } },
        .{ .name = "start_gen", .value = .{ .int = @intCast(s.start_generation) } },
        .{ .name = "page", .value = .{ .int = s.page } },
        .{ .name = "restarts", .value = .{ .int = s.restarts } },
        .{ .name = "zero_ttl", .value = .{ .boolean = s.zero_ttl } },
        .{ .name = "lapsed", .value = .{ .boolean = s.lapsed } },
        .{ .name = "pending", .value = .{ .string = @tagName(s.pending) } },
        .{ .name = "waiting", .value = .{ .boolean = s.waiting } },
        .{ .name = "answer", .value = .{ .string = switch (s.answer) {
            .last_good => "lastGood",
            else => |a| @tagName(a),
        } } },
        .{ .name = "refused", .value = .{ .boolean = s.refused } },
    };
    @memcpy(fields[count..][0..projected.len], &projected);
    count += projected.len;
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "catalog",
        .instance = instance,
        .event = t.event,
        .from = "-",
        .to = "-",
        .effects = effect_names[0..out.effect_count],
        .data = fields[0..count],
    });
}

const testing = std.testing;

const World = struct {
    era: ?Era = null,
    processes: u32 = 0,
    invalidations: u32 = 0,
    start_invalidations: u32 = 0,
    listing: bool = false,
    pages: u32 = 0,
    restarts: u32 = 0,
    zero_seen: bool = false,
    min_ttl: u32 = std.math.maxInt(u32),
    clock: i64 = 0,
    due: ?i64 = null,
    lapsed: bool = false,
    listed: bool = false,
    waiters: u32 = 0,
    fresh: bool = false,
    timers: [4]?Generation = @splat(null),
    last_answer: enum { none, list, refused } = .none,
};

const Move = Event;
const pages = [_]struct { u32, i64 }{ .{ 0, 0 }, .{ 7, 0 }, .{ 50, 0 }, .{ 50, 30 } };

fn apply(c: *Catalog, w: *World, move: Move) !bool {
    var event = move;
    if (event == .page_received) event.page_received.now_ms += w.clock;
    switch (event) {
        .process_started => if (w.processes >= 2 or w.listing) return false,
        .page_received, .page_failed, .page_refused => if (!w.listing) return false,
        .invalid_cursor => if (!w.listing or w.pages == 0) return false,
        .invalidated => if (w.invalidations >= 3) return false,
        .expired => |g| {
            var armed = false;
            for (w.timers) |t| armed = armed or t == g;
            if (!armed) return false;
        },
        .need => if (w.waiters >= 3) return false,
    }
    const before = c.*;
    var out: Output = .{};
    c.step(event, &out) catch |err| {
        try testing.expect(err == error.NotReady and event == .need and w.era == null);
        try testing.expectEqual(before, c.*);
        return true;
    };
    switch (event) {
        .process_started => |era| {
            w.processes += 1;
            w.era = era;
            w.invalidations += 1;
            w.fresh = false;
            w.last_answer = .none;
        },
        .need => w.waiters += 1,
        .page_received => |page| {
            const lapse = w.era == .modern and w.due != null and w.due.? <= page.now_ms;
            try testing.expectEqual(lapse, out.transition.?.lapse.?);
            w.lapsed = w.lapsed or lapse;
            w.clock = page.now_ms;
            if (page.ttl_ms > 0) w.due = @min(w.due orelse page.now_ms + page.ttl_ms, page.now_ms + page.ttl_ms);
            w.pages += 1;
            w.min_ttl = @min(w.min_ttl, page.ttl_ms);
            if (page.ttl_ms == 0) w.zero_seen = true;
        },
        .invalidated => {
            w.invalidations += 1;
            w.fresh = false;
        },
        .expired => |g| {
            for (&w.timers) |*t| if (t.* == g) {
                t.* = null;
                break;
            };
            if (out.transition != null) w.fresh = false;
        },
        else => {},
    }
    for (out.effects()) |effect| switch (effect) {
        .send_page => |which| {
            if (which == .first) {
                if (event == .need) {
                    try testing.expect(!w.listing);
                    w.restarts = 0;
                    try testing.expectEqual(@as(u1, 0), c.restarts);
                } else {
                    try testing.expect(event == .invalid_cursor);
                    w.restarts += 1;
                    try testing.expect(w.restarts <= 1);
                }
                w.listing = true;
                w.pages = 0;
                w.zero_seen = false;
                w.min_ttl = std.math.maxInt(u32);
                w.due = null;
                w.lapsed = false;
                w.start_invalidations = w.invalidations;
            }
            try testing.expect(w.pages < c.config.max_pages);
        },
        .discard_pages => try testing.expect(event == .invalid_cursor),
        .publish => |fresh| {
            try testing.expect(w.listing);
            if (fresh) {
                try testing.expectEqual(w.start_invalidations, w.invalidations);
                if (w.era == .modern) try testing.expect(!w.zero_seen and !w.lapsed);
            }
            w.listing = false;
            w.waiters = 0;
            w.fresh = fresh;
            w.listed = true;
            w.last_answer = .list;
        },
        .fail => {
            try testing.expect(w.listing and !w.listed);
            w.listing = false;
            w.waiters = 0;
        },
        .serve_last => {
            try testing.expect(w.listing and w.listed and !w.fresh and c.cache == .stale);
            w.listing = false;
            w.waiters = 0;
        },
        .serve => {
            try testing.expect(w.fresh and !w.listing and event == .need);
            w.waiters -= 1;
        },
        .arm_expiry => |a| {
            try testing.expect(w.era == .modern and w.fresh and a.after_ms > 0 and a.after_ms == w.due.? - w.clock);
            for (&w.timers) |*t| if (t.* == null) {
                t.* = a.generation;
                break;
            };
        },
    };
    if (event == .invalid_cursor and w.listing) try testing.expectEqual(Effect.discard_pages, out.effects()[0]);
    if (event == .page_refused or (event == .invalid_cursor and !c.listing)) w.last_answer = .refused;
    try testing.expectEqual(w.last_answer == .refused, c.refused);
    if (c.refused) try testing.expect(c.cache != .fresh and (c.answer == .failure or c.answer == .last_good));
    try testing.expectEqual(w.listing, c.waiting);
    try testing.expectEqual(c.waiting, c.listing);
    try testing.expect(!w.listing or w.waiters > 0);
    if (event == .need and !before.listing and before.cache != .fresh and w.era != null) try testing.expect(w.listing);
    if (event == .page_received and !event.page_received.more) try testing.expect(!w.listing);
    return true;
}

fn explore(c: Catalog, w: World, depth: usize, moves: []const Event, steps: *usize) !void {
    if (depth == 0) return;
    for (moves) |move| {
        var cc = c;
        var wc = w;
        if (!try apply(&cc, &wc, move)) continue;
        steps.* += 1;
        try explore(cc, wc, depth - 1, moves, steps);
    }
}
