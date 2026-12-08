const std = @import("std");
const trace = @import("../io/trace.zig");
const wire = @import("../protocol/wire.zig");

pub const max_preferred = 8;

pub const State = enum { unknown, probing, initializing, modern, legacy, failed };

pub const Config = struct {
    preferred: []const []const u8 = &.{"2026-07-28"},
    legacy: []const []const u8 = &.{ "2025-11-25", "2025-06-18", "2025-03-26" },
    probe_timeout_ms: u32 = 10_000,
};

pub const Listed = struct {
    preferred: u8 = 0,
    legacy: bool = false,

    pub fn has(listed: Listed, index: usize) bool {
        return listed.preferred & (@as(u8, 1) << @intCast(index)) != 0;
    }
};

pub const Version = union(enum) {
    none,
    legacy: u8,
    preferred: u8,
    other,
};

pub fn versionName(config: Config, version: Version) ?[]const u8 {
    return switch (version) {
        .legacy => |i| config.legacy[i],
        .preferred => |i| config.preferred[i],
        .none, .other => null,
    };
}

pub const Failure = enum {
    no_shared_version,
    rejected,
    went_quiet,
    unsupported_version,
    initialize_failed,
};

pub const Event = union(enum) {
    process_started,
    detect_requested,
    discover_result: Listed,
    unsupported_version: Listed,
    modern_rejection,
    legacy_answer,
    discover_not_implemented,
    probe_timer_fired: u32,
    initialize_result: Version,
    initialize_error: bool,
    initialize_timed_out,
    operation_sent,
    operation_version_rejected: Listed,
};

pub const Effect = union(enum) {
    send_discover: u8,
    send_initialize,
    send_initialized,
    arm_probe_timer: struct { probe: u32, after_ms: u32 },
    ready: Version,
    failed: Failure,
};

pub const Meta = union(enum) {
    unset,
    none,
    preferred: u8,
};

pub const Pending = enum { none, discover, initialize };

pub const Projection = struct {
    version: Version,
    pending: Pending,
    modern_seen: bool,
    process: u32,
    last_meta: Meta,
};

pub const Transition = struct {
    event: []const u8,
    from: State,
    to: State,
    listed: ?Listed = null,
    result_version: ?Version = null,
    hint: ?bool = null,
    ignored: bool = false,
    state: Projection,
};

pub const max_effects = 2;

pub const Output = struct {
    effect_buffer: [max_effects]Effect = undefined,
    effect_count: usize = 0,
    meta: ?Version = null,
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
};

pub const Detector = struct {
    config: Config,
    state: State = .unknown,
    version: Version = .none,
    tried: [max_preferred]u8 = @splat(0),
    pending: Pending = .none,
    advertised: Listed = .{},
    process: u32 = 0,
    last_meta: Meta = .unset,
    modern_seen: bool = false,
    probe: u32 = 0,
    failure: ?Failure = null,

    pub fn init(config: Config) Detector {
        std.debug.assert(config.preferred.len > 0 and config.preferred.len <= max_preferred);
        return .{ .config = config };
    }

    pub fn ready(d: *const Detector) bool {
        return d.state == .modern or d.state == .legacy;
    }

    pub fn step(d: *Detector, event: Event, out: *Output) StepError!void {
        out.* = .{};
        const from = d.state;
        var ignored = false;
        switch (event) {
            .process_started => d.* = .{ .config = d.config, .process = d.process + 1, .probe = d.probe },
            .detect_requested => {
                if (d.state == .unknown and d.process > 0) d.startProbe(0, out) else ignored = true;
            },
            .discover_result => |listed| {
                if (d.pending != .discover) {
                    ignored = true;
                } else {
                    d.advertised = listed;
                    d.modern_seen = true;
                    if (d.firstShared(listed)) |index| {
                        d.becomeReady(.{ .preferred = index }, out);
                    } else if (listed.legacy) d.startInitialize(out) else d.fail(.no_shared_version, out);
                }
            },
            .unsupported_version => |listed| {
                if (d.pending != .discover) {
                    ignored = true;
                } else {
                    d.advertised = listed;
                    d.modern_seen = true;
                    if (d.nextCandidate(listed)) |index| {
                        d.startProbe(index, out);
                    } else if (listed.legacy) d.startInitialize(out) else d.fail(.no_shared_version, out);
                }
            },
            .modern_rejection => {
                if (d.pending != .discover) {
                    ignored = true;
                } else {
                    d.modern_seen = true;
                    d.fail(.rejected, out);
                }
            },
            .legacy_answer => {
                if (d.pending == .discover) d.legacyAnswer(out) else ignored = true;
            },
            .discover_not_implemented => {
                if (d.pending != .discover) {
                    ignored = true;
                } else {
                    d.modern_seen = true;
                    d.becomeReady(d.version, out);
                }
            },
            .probe_timer_fired => |probe| {
                if (probe != d.probe or d.pending != .discover) return;
                d.legacyAnswer(out);
            },
            .initialize_result => |version| {
                if (d.pending != .initialize) {
                    ignored = true;
                } else if (version == .legacy) {
                    out.push(.send_initialized);
                    d.becomeReady(version, out);
                } else d.fail(.unsupported_version, out);
            },
            .initialize_error => |hint| {
                if (d.pending != .initialize) {
                    ignored = true;
                } else if (hint and d.tried[0] < 2) {
                    d.modern_seen = true;
                    d.startProbe(0, out);
                } else d.fail(.initialize_failed, out);
            },
            .initialize_timed_out => {
                if (d.pending == .initialize) d.fail(.initialize_failed, out) else ignored = true;
            },
            .operation_sent => {
                if (!d.ready()) return error.NotReady;
                d.last_meta = switch (d.state) {
                    .modern => .{ .preferred = d.version.preferred },
                    else => .none,
                };
                out.meta = if (d.state == .modern) d.version else .none;
            },
            .operation_version_rejected => |listed| {
                if (d.state != .modern) {
                    ignored = true;
                } else {
                    d.advertised = listed;
                    if (d.nextCandidate(listed)) |index| {
                        d.tried[index] += 1;
                        d.version = .{ .preferred = index };
                        d.last_meta = .unset;
                        out.push(.{ .ready = d.version });
                    } else d.fail(.no_shared_version, out);
                }
            },
        }
        out.transition = .{
            .event = @tagName(event),
            .from = from,
            .to = d.state,
            .listed = switch (event) {
                .discover_result, .unsupported_version, .operation_version_rejected => |listed| listed,
                else => null,
            },
            .result_version = if (event == .initialize_result) event.initialize_result else null,
            .hint = if (event == .initialize_error) event.initialize_error else null,
            .ignored = ignored,
            .state = .{
                .version = d.version,
                .pending = d.pending,
                .modern_seen = d.modern_seen,
                .process = d.process,
                .last_meta = d.last_meta,
            },
        };
    }

    fn nextCandidate(d: *const Detector, listed: Listed) ?u8 {
        for (0..d.config.preferred.len) |i| {
            if (listed.has(i) and d.tried[i] == 0) return @intCast(i);
        }
        return switch (d.version) {
            .preferred => |i| if (listed.has(i) and d.tried[i] == 1) i else null,
            else => null,
        };
    }

    fn firstShared(d: *const Detector, listed: Listed) ?u8 {
        for (0..d.config.preferred.len) |i| {
            if (listed.has(i)) return @intCast(i);
        }
        return null;
    }

    fn startProbe(d: *Detector, index: u8, out: *Output) void {
        d.state = .probing;
        d.version = .{ .preferred = index };
        d.tried[index] += 1;
        d.pending = .discover;
        d.probe += 1;
        out.push(.{ .send_discover = index });
        out.push(.{ .arm_probe_timer = .{ .probe = d.probe, .after_ms = d.config.probe_timeout_ms } });
    }

    fn startInitialize(d: *Detector, out: *Output) void {
        d.state = .initializing;
        d.version = .{ .legacy = 0 };
        d.pending = .initialize;
        out.push(.send_initialize);
    }

    fn legacyAnswer(d: *Detector, out: *Output) void {
        if (d.modern_seen and !d.advertised.legacy) d.fail(.went_quiet, out) else d.startInitialize(out);
    }

    fn becomeReady(d: *Detector, version: Version, out: *Output) void {
        d.state = if (version == .legacy) .legacy else .modern;
        d.version = version;
        d.pending = .none;
        out.push(.{ .ready = version });
    }

    fn fail(d: *Detector, failure: Failure, out: *Output) void {
        d.state = .failed;
        d.pending = .none;
        d.failure = failure;
        out.push(.{ .failed = failure });
    }
};

pub fn listedIn(config: Config, array: []const u8) wire.DecodeError!Listed {
    var listed: Listed = .{};
    for (config.legacy) |version| listed.legacy = listed.legacy or try wire.arrayHasString(array, version);
    for (config.preferred, 0..) |version, i| {
        if (try wire.arrayHasString(array, version)) listed.preferred |= @as(u8, 1) << @intCast(i);
    }
    return listed;
}

fn supportedIn(config: Config, failure: wire.Failure) Listed {
    var found: [1]?[]const u8 = undefined;
    wire.objectFields(failure.data orelse return .{}, &.{"supported"}, &found) catch return .{};
    return listedIn(config, found[0] orelse return .{}) catch .{};
}

pub fn classifyDiscover(config: Config, body: @FieldType(wire.Response, "body")) Event {
    switch (body) {
        .result => |result| {
            if (result.kind != .complete) return .legacy_answer;
            var found: [1]?[]const u8 = undefined;
            wire.objectFields(result.raw, &.{"supportedVersions"}, &found) catch return .legacy_answer;
            return .{ .discover_result = listedIn(config, found[0] orelse return .legacy_answer) catch return .legacy_answer };
        },
        .failure => |failure| return switch (failure.code) {
            wire.code.unsupported_protocol_version => .{ .unsupported_version = supportedIn(config, failure) },
            wire.code.header_mismatch, wire.code.missing_required_client_capability => .modern_rejection,
            else => .legacy_answer,
        },
    }
}

pub fn classifyDiscoverHttp(config: Config, status: u16, body: ?@FieldType(wire.Response, "body")) Event {
    const b = body orelse return .legacy_answer;
    if (status == 404 and b == .failure and b.failure.code == wire.code.method_not_found) return .discover_not_implemented;
    return classifyDiscover(config, b);
}

pub fn classifyInitialize(config: Config, body: @FieldType(wire.Response, "body")) Event {
    switch (body) {
        .result => |result| {
            var found: [1]?[]const u8 = undefined;
            wire.objectFields(result.raw, &.{"protocolVersion"}, &found) catch return .{ .initialize_result = .other };
            const version = wire.plainString(found[0] orelse return .{ .initialize_result = .other }) orelse return .{ .initialize_result = .other };
            for (config.legacy, 0..) |v, i| {
                if (std.mem.eql(u8, version, v)) return .{ .initialize_result = .{ .legacy = @intCast(i) } };
            }
            for (config.preferred, 0..) |v, i| {
                if (std.mem.eql(u8, version, v)) return .{ .initialize_result = .{ .preferred = @intCast(i) } };
            }
            return .{ .initialize_result = .other };
        },
        .failure => |failure| {
            const modern_code = switch (failure.code) {
                wire.code.unsupported_protocol_version, wire.code.header_mismatch, wire.code.missing_required_client_capability => true,
                else => false,
            };
            var named = supportedIn(config, failure).preferred != 0;
            for (config.preferred) |v| named = named or std.mem.find(u8, failure.message, v) != null;
            return .{ .initialize_error = modern_code or named };
        },
    }
}

pub fn classifyOperationRejection(config: Config, failure: wire.Failure) ?Event {
    if (failure.code != wire.code.unsupported_protocol_version) return null;
    return .{ .operation_version_rejected = supportedIn(config, failure) };
}

pub const Client = struct {
    info: wire.Implementation,
    capabilities: []const u8 = "{}",
};

pub fn meta(config: Config, client: Client, version: Version, id: wire.RequestId) wire.Meta {
    return .{
        .progress_token = id,
        .modern = switch (version) {
            .preferred => |i| .{
                .protocol_version = config.preferred[i],
                .client_capabilities = client.capabilities,
                .client_info = client.info,
            },
            else => null,
        },
    };
}

pub fn writeDiscover(out: *std.Io.Writer, config: Config, client: Client, index: u8, id: wire.RequestId) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "server/discover", meta(config, client, .{ .preferred = index }, id));
    try w.end();
}

pub fn writeInitialize(out: *std.Io.Writer, config: Config, client: Client, id: wire.RequestId) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "initialize", meta(config, client, .{ .legacy = 0 }, id));
    try w.field("protocolVersion");
    try w.string(config.legacy[0]);
    try w.field("capabilities");
    try w.raw(client.capabilities);
    try w.field("clientInfo");
    try w.json.write(client.info);
    try w.end();
}

pub fn writeInitialized(out: *std.Io.Writer) wire.EncodeError!void {
    var w: wire.Writer = try .notification(out, "notifications/initialized", .{});
    try w.end();
}

fn versionCode(version: Version) i64 {
    return switch (version) {
        .none => -1,
        .legacy => 0,
        .preferred => |i| @as(i64, i) + 1,
        .other => -2,
    };
}

pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    const s = t.state;
    var fields: [10]trace.Field = undefined;
    var count: usize = 0;
    if (t.listed) |listed| {
        fields[0] = .{ .name = "listed", .value = .{ .int = listed.preferred } };
        fields[1] = .{ .name = "listed_legacy", .value = .{ .boolean = listed.legacy } };
        count = 2;
    }
    if (t.result_version) |v| {
        fields[count] = .{ .name = "result_version", .value = .{ .int = versionCode(v) } };
        count += 1;
    }
    if (t.hint) |hint| {
        fields[count] = .{ .name = "hint", .value = .{ .boolean = hint } };
        count += 1;
    }
    const projected = [_]trace.Field{
        .{ .name = "ignored", .value = .{ .boolean = t.ignored } },
        .{ .name = "version", .value = .{ .int = versionCode(s.version) } },
        .{ .name = "pending", .value = .{ .string = @tagName(s.pending) } },
        .{ .name = "modern_seen", .value = .{ .boolean = s.modern_seen } },
        .{ .name = "process", .value = .{ .int = s.process } },
        .{ .name = "last_meta", .value = .{ .int = switch (s.last_meta) {
            .unset => -3,
            .none => -1,
            .preferred => |i| @as(i64, i) + 1,
        } } },
    };
    @memcpy(fields[count..][0..projected.len], &projected);
    count += projected.len;
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "era",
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
    processes: u32 = 0,
    pending: Pending = .none,
    timers: u64 = 0,
    forwards: u8 = 0,
    probes: [max_preferred]u8 = @splat(0),
    modern_answer: bool = false,
    last_listed: Listed = .{},
    ready: ?Version = null,
    ready_era: ?State = null,
    initialized: u8 = 0,
    unlisted: bool = false,
};

fn apply(d: *Detector, w: *World, event: Event) !bool {
    switch (event) {
        .process_started => if (w.processes >= 2) return false,
        .discover_result, .unsupported_version, .modern_rejection, .legacy_answer, .discover_not_implemented => if (w.pending != .discover) return false,
        .probe_timer_fired => |n| if (n >= 64 or w.timers & (@as(u64, 1) << @intCast(n)) == 0) return false,
        .initialize_result, .initialize_error, .initialize_timed_out => if (w.pending != .initialize) return false,
        else => {},
    }
    const before = d.*;
    var out: Output = .{};
    d.step(event, &out) catch |err| switch (err) {
        error.NotReady => {
            try testing.expect(!before.ready());
            try testing.expectEqual(before, d.*);
            return true;
        },
    };
    switch (event) {
        .process_started => w.* = .{ .processes = w.processes + 1, .timers = w.timers },
        .discover_result, .unsupported_version => |listed| {
            w.modern_answer = true;
            w.last_listed = listed;
            w.unlisted = false;
            w.pending = .none;
        },
        .discover_not_implemented => {
            w.modern_answer = true;
            w.unlisted = true;
            w.pending = .none;
        },
        .modern_rejection => {
            w.modern_answer = true;
            w.pending = .none;
        },
        .legacy_answer, .initialize_result, .initialize_error, .initialize_timed_out => w.pending = .none,
        .probe_timer_fired => |n| {
            w.timers &= ~(@as(u64, 1) << @intCast(n));
            if (n == before.probe and before.pending == .discover) w.pending = .none;
        },
        .operation_version_rejected => |listed| if (before.state == .modern) {
            w.last_listed = listed;
            w.unlisted = false;
        },
        else => {},
    }
    if (event == .initialize_error and event.initialize_error) w.modern_answer = true;

    for (out.effects()) |effect| switch (effect) {
        .send_discover => |i| {
            if (event == .initialize_error) {
                w.forwards += 1;
                try testing.expect(w.forwards <= 1);
            }
            w.pending = .discover;
            w.probes[i] += 1;
            try testing.expect(w.probes[i] <= 2);
        },
        .send_initialize => {
            if (w.modern_answer) try testing.expect(w.last_listed.legacy);
            w.pending = .initialize;
        },
        .send_initialized => {
            try testing.expect(event == .initialize_result and event.initialize_result == .legacy);
            w.initialized += 1;
        },
        .arm_probe_timer => |a| {
            try testing.expect(a.probe < 64);
            w.timers |= @as(u64, 1) << @intCast(a.probe);
        },
        .ready => |v| {
            const era: State = if (v == .legacy) .legacy else .modern;
            if (w.ready_era) |e| try testing.expectEqual(e, era);
            w.ready_era = era;
            w.ready = v;
            switch (v) {
                .preferred => |i| try testing.expect(w.last_listed.has(i) or w.unlisted),
                .legacy => try testing.expect(event == .initialize_result and event.initialize_result == .legacy),
                else => return error.TestUnexpectedResult,
            }
        },
        .failed => {},
    };
    if (d.state == .legacy) try testing.expectEqual(@as(u8, 1), w.initialized);
    if (event == .operation_sent) try testing.expect(w.ready != null);
    if (event == .operation_sent) try testing.expectEqual(if (d.state == .modern) w.ready.? else Version.none, out.meta.?);

    switch (event) {
        .discover_result => |listed| if (before.pending == .discover and listed.preferred != 0) try testing.expectEqual(State.modern, d.state),
        .legacy_answer => if (before.pending == .discover and !before.modern_seen) try testing.expectEqual(State.initializing, d.state),
        .discover_not_implemented => if (before.pending == .discover) try testing.expectEqual(State.modern, d.state),
        .probe_timer_fired => |n| if (n == before.probe and before.pending == .discover) {
            try testing.expect(d.state != .probing or d.probe != before.probe);
        } else {
            try testing.expect(out.transition == null);
            try testing.expectEqual(before, d.*);
        },
        .initialize_result => |v| if (v == .legacy) try testing.expectEqual(State.legacy, d.state),
        .initialize_timed_out => try testing.expectEqual(State.failed, d.state),
        else => {},
    }
    if (out.transition) |t| {
        if (t.ignored) {
            try testing.expectEqual(before, d.*);
            try testing.expectEqual(@as(usize, 0), out.effect_count);
        }
    }
    return true;
}

fn explore(d: Detector, w: World, depth: usize, moves: []const Event, steps: *usize) !void {
    if (depth == 0) return;
    for (moves) |move| {
        var dc = d;
        var wc = w;
        if (!try apply(&dc, &wc, move)) continue;
        steps.* += 1;
        try explore(dc, wc, depth - 1, moves, steps);
    }
}
