const std = @import("std");
const profiles = @import("profiles.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const key = "started_with";

pub const max_bytes: usize = 3072;

const version: u32 = 1;

pub const StartedWith = struct {
    source: profiles.Source,
    mod_name: ?[]const u8 = null,
    permission_mode: ?types.PermissionMode = null,
    tools: ?[]const []const u8 = null,
    mcp_servers: ?[]const []const u8 = null,
};

pub fn of(profile: *const profiles.Profile) StartedWith {
    return .{
        .source = profile.source,
        .mod_name = if (profile.source == .mod) profile.mod_name else null,
        .permission_mode = if (profile.source == .home) profile.permission_mode else null,
        .tools = if (profile.source == .builtin) null else profile.tools,
        .mcp_servers = if (profile.source == .builtin) null else profile.mcp_servers,
    };
}

pub fn toProfile(started: StartedWith, name: []const u8) profiles.Profile {
    return .{
        .name = name,
        .description = "",
        .source = started.source,
        .mod_name = started.mod_name,
        .permission_mode = started.permission_mode,
        .tools = started.tools,
        .mcp_servers = started.mcp_servers,
    };
}

const Wire = struct {
    v: u32 = version,
    from: []const u8,
    mod: ?[]const u8 = null,
    permission_mode: ?[]const u8 = null,
    tools: ?[]const []const u8 = null,
    mcp_servers: ?[]const []const u8 = null,
};

pub fn encode(arena: Allocator, started: StartedWith) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(Wire{
        .from = @tagName(started.source),
        .mod = if (started.source == .mod) started.mod_name else null,
        .permission_mode = if (started.permission_mode) |mode| @tagName(mode) else null,
        .tools = started.tools,
        .mcp_servers = started.mcp_servers,
    }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn fits(encoded: []const u8) bool {
    return encoded.len <= max_bytes;
}

const Read = union(enum) {
    none,
    invalid,
    started: StartedWith,
};

pub fn read(arena: Allocator, spawn_data: []const u8) Allocator.Error!Read {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, spawn_data, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return if (std.mem.find(u8, spawn_data, "\"" ++ key ++ "\"") != null) .invalid else .none,
    };
    if (root != .object) return .none;
    const block = root.object.get(key) orelse return .none;
    const started = (try extract(arena, block)) orelse return .invalid;
    const canonical = try encode(arena, started);
    if (!fits(canonical)) return .invalid;
    var again: std.Io.Writer.Allocating = .init(arena);
    text_utils.writeJsonCompact(block, &again.writer) catch return error.OutOfMemory;
    if (!std.mem.eql(u8, again.written(), canonical)) return .invalid;
    return .{ .started = started };
}

fn extract(arena: Allocator, block: std.json.Value) Allocator.Error!?StartedWith {
    if (block != .object) return null;
    var started: StartedWith = .{ .source = .builtin };
    var has_version = false;
    var has_source = false;
    var it = block.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, name, "v")) {
            if (value != .integer or value.integer != version) return null;
            has_version = true;
        } else if (std.mem.eql(u8, name, "from")) {
            if (value != .string) return null;
            started.source = std.meta.stringToEnum(profiles.Source, value.string) orelse return null;
            has_source = true;
        } else if (std.mem.eql(u8, name, "mod")) {
            if (value != .string or !validModName(value.string)) return null;
            started.mod_name = try arena.dupe(u8, value.string);
        } else if (std.mem.eql(u8, name, "permission_mode")) {
            if (value != .string) return null;
            started.permission_mode = std.meta.stringToEnum(types.PermissionMode, value.string) orelse return null;
        } else if (std.mem.eql(u8, name, "tools")) {
            started.tools = (try names(arena, value)) orelse return null;
        } else if (std.mem.eql(u8, name, "mcp_servers")) {
            started.mcp_servers = (try names(arena, value)) orelse return null;
        } else return null;
    }
    if (!has_version or !has_source) return null;
    if ((started.source == .mod) != (started.mod_name != null)) return null;
    if (started.source != .home and started.permission_mode != null) return null;
    if (started.source == .builtin and (started.tools != null or started.mcp_servers != null)) return null;
    return started;
}

fn validModName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-') return false;
    for (name) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

fn names(arena: Allocator, value: std.json.Value) Allocator.Error!?[]const []const u8 {
    if (value != .array) return null;
    const out = try arena.alloc([]const u8, value.array.items.len);
    for (value.array.items, out) |item, *slot| slot.* = profiles.listEntry(item) orelse return null;
    return out;
}

pub fn dupe(alloc: Allocator, started: StartedWith) Allocator.Error!StartedWith {
    const mod_name = if (started.mod_name) |text| try alloc.dupe(u8, text) else null;
    errdefer if (mod_name) |text| alloc.free(text);
    const tools = if (started.tools) |list| try profiles.cloneNames(alloc, list) else null;
    errdefer if (tools) |list| freeNames(alloc, list);
    const mcp_servers = if (started.mcp_servers) |list| try profiles.cloneNames(alloc, list) else null;
    return .{
        .source = started.source,
        .mod_name = mod_name,
        .permission_mode = started.permission_mode,
        .tools = tools,
        .mcp_servers = mcp_servers,
    };
}

pub fn free(alloc: Allocator, started: StartedWith) void {
    if (started.mod_name) |text| alloc.free(text);
    if (started.tools) |list| freeNames(alloc, list);
    if (started.mcp_servers) |list| freeNames(alloc, list);
}

fn freeNames(alloc: Allocator, list: []const []const u8) void {
    for (list) |text| alloc.free(text);
    alloc.free(list);
}

pub fn eql(a: StartedWith, b: StartedWith) bool {
    return a.source == b.source and optEql(a.mod_name, b.mod_name) and
        a.permission_mode == b.permission_mode and
        namesEql(a.tools, b.tools) and namesEql(a.mcp_servers, b.mcp_servers);
}

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

fn namesEql(a: ?[]const []const u8, b: ?[]const []const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    if (left.len != right.len) return false;
    for (left, right) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

const testing = std.testing;
const testing_allocator = @import("../shared/testing_allocator.zig");
const text_utils = @import("../shared/text_utils.zig");

test "a block holds only what the profile set, and nothing for what it left unset" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: ?[]const u8 = null;

    const builtin = profiles.builtin(profiles.agent_name).?;
    try testing.expectEqualStrings("{\"v\":1,\"from\":\"builtin\"}", try encode(arena, of(&builtin)));

    const reviewer = try profiles.parse(
        arena,
        "reviewer",
        .home,
        "{\"description\": \"Reviews changes without editing files\", \"model\": \"openai/gpt-5\", \"effort\": \"high\", " ++
            "\"permission_mode\": \"auto\", \"tools\": [\"read_file\", \"glob_files\", \"grep_files\", \"toolbox\"], " ++
            "\"mcp_servers\": [\"github\"], \"prompt\": \"replace\"}",
        "Review only.",
        &failure,
    );
    const encoded = try encode(arena, of(&reviewer));
    try testing.expectEqualStrings(
        "{\"v\":1,\"from\":\"home\",\"permission_mode\":\"auto\",\"tools\":[\"read_file\",\"glob_files\",\"grep_files\",\"toolbox\"],\"mcp_servers\":[\"github\"]}",
        encoded,
    );
    try testing.expectEqual(@as(usize, 129), encoded.len);

    const project = try profiles.parse(arena, "helper", .project, "{\"description\": \"Helps\", \"permission_mode\": \"yolo\", \"tools\": []}", "", &failure);
    try testing.expectEqualStrings("{\"v\":1,\"from\":\"project\",\"tools\":[]}", try encode(arena, of(&project)));
}

test "a block read back from a spawn line is what was written" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const started: StartedWith = .{
        .source = .home,
        .permission_mode = .yolo,
        .tools = &.{ "*", "!shell" },
        .mcp_servers = &.{},
    };
    const spawn = try arena.print("{{\"agent\":\"reviewer\",\"fingerprint\":\"ab\",\"profile\":\"reviewer\",\"started_with\":{s}}}", .{try encode(arena, started)});
    const got = try read(arena, spawn);
    try testing.expect(eql(started, got.started));

    const built = toProfile(got.started, "reviewer");
    try testing.expectEqual(types.PermissionMode.yolo, built.permission_mode.?);
    try testing.expect(profiles.setsTools(&built) and profiles.setsMcpServers(&built));
    try testing.expect(profiles.allowsTool(&built, "read_file", &.{}));
    try testing.expect(!profiles.allowsTool(&built, "shell", &.{}));
    try testing.expect(!profiles.allowsMcpServer(&built, "github"));

    try testing.expectEqual(Read.none, try read(arena, "{\"agent\":\"reviewer\",\"fingerprint\":\"ab\"}"));
    try testing.expectEqual(Read.none, try read(arena, "[]"));
    try testing.expectEqual(Read.none, try read(arena, "not json"));
}

test "a block fx would not write reads as invalid" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][]const u8{
        "{\"v\":2,\"from\":\"home\"}",
        "{\"from\":\"home\"}",
        "{\"v\":1}",
        "{\"v\":1,\"from\":\"elsewhere\"}",
        "{\"v\":1,\"from\":\"home\",\"model\":\"openai/gpt-5\"}",
        "{\"v\":1,\"from\":\"project\",\"permission_mode\":\"yolo\"}",
        "{\"v\":1,\"from\":\"builtin\",\"permission_mode\":\"ask\"}",
        "{\"v\":1,\"from\":\"builtin\",\"tools\":[]}",
        "{\"v\":1,\"from\":\"home\",\"permission_mode\":\"full-access\"}",
        "{\"v\":1,\"from\":\"home\",\"permission_mode\":3}",
        "{\"v\":1,\"from\":\"home\",\"tools\":\"read_file\"}",
        "{\"v\":1,\"from\":\"home\",\"tools\":[\"\"]}",
        "{\"v\":1,\"from\":\"home\",\"tools\":[7]}",
        "{\"v\":1,\"from\":\"home\",\"mcp_servers\":[null]}",
        "{\"from\":\"home\",\"v\":1}",
        "{\"v\":1,\"from\":\"home\",\"tools\":[\"glob_files\"],\"tools\":[\"read_file\"]}",
        "[]",
        "\"home\"",
        "null",
    };
    for (cases) |block| {
        const spawn = try arena.print("{{\"fingerprint\":\"ab\",\"started_with\":{s}}}", .{block});
        try testing.expectEqual(Read.invalid, try read(arena, spawn));
    }
    const long = try arena.print("{{\"started_with\":{{\"v\":1,\"from\":\"home\",\"tools\":[\"{s}\"]}}}}", .{text_utils.repeat("x", profiles.max_list_entry_bytes + 1)});
    try testing.expectEqual(Read.invalid, try read(arena, long));
    try testing.expectEqual(Read.invalid, try read(arena, "{\"extra\":1,\"extra\":2,\"started_with\":{\"v\":1,\"from\":\"home\"}}"));
    try testing.expectEqual(Read.none, try read(arena, "{\"extra\":1,\"extra\":2}"));
}

test "a block spelled with spaces or escapes reads as the block it says, and is written back as fx writes it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spelled = "{\"agent\": \"reviewer\", \"started_with\": { \"v\": 1, \"from\": \"pr\\u006fject\", \"tools\": [ \"read\\u005ffile\", \"glob_files\" ] } }";
    const got = try read(arena, spelled);
    const expected: StartedWith = .{ .source = .project, .tools = &.{ "read_file", "glob_files" } };
    try testing.expect(eql(expected, got.started));
    try testing.expectEqualStrings("{\"v\":1,\"from\":\"project\",\"tools\":[\"read_file\",\"glob_files\"]}", try encode(arena, got.started));
    try testing.expectEqual(Read.invalid, try read(arena, "{\"started_with\": { \"v\": 1, \"from\": \"pr\\u006fject\", \"permission_mode\": \"yolo\" } }"));
}

test "a block over its budget is not saved, and one over it that is read is invalid" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var names_list: [40][]const u8 = undefined;
    for (&names_list, 0..) |*slot, index| slot.* = try arena.print("{s}{d}", .{ text_utils.repeat("t", 90), index });
    const started: StartedWith = .{ .source = .home, .tools = &names_list };
    const encoded = try encode(arena, started);
    try testing.expect(encoded.len > max_bytes);
    try testing.expect(!fits(encoded));
    const spawn = try arena.print("{{\"started_with\":{s}}}", .{encoded});
    try testing.expectEqual(Read.invalid, try read(arena, spawn));
}

test "a copy of a block is owned by its allocator" {
    const started: StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &.{ "read_file", "glob_files" }, .mcp_servers = &.{"github"} };
    const copy = try dupe(testing.allocator, started);
    defer free(testing.allocator, copy);
    try testing.expect(eql(started, copy));
    try testing.expect(copy.tools.?[0].ptr != started.tools.?[0].ptr);
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn run(alloc: Allocator, value: StartedWith) !void {
            free(alloc, try dupe(alloc, value));
        }
    }.run, .{started});
}

fn fuzzRead(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [4096]u8 = undefined;
    const spawn = buffer[0..smith.slice(&buffer)];
    switch (try read(arena, spawn)) {
        .none, .invalid => {},
        .started => |started| {
            const encoded = try encode(arena, started);
            try testing.expect(fits(encoded));
            if (started.source != .home) try testing.expect(started.permission_mode == null);
            if (started.source == .builtin) try testing.expect(started.tools == null and started.mcp_servers == null);
            const spawn_again = try arena.print("{{\"{s}\":{s}}}", .{ key, encoded });
            const again = try read(arena, spawn_again);
            try testing.expect(again == .started and eql(started, again.started));
            const built = toProfile(started, "fuzz");
            try testing.expectEqual(started.tools != null, profiles.setsTools(&built));
            try testing.expectEqual(started.mcp_servers != null, profiles.setsMcpServers(&built));
        },
    }
}

test "a saved profile block stays canonical for fuzzed spawn data" {
    try std.testing.fuzz({}, fuzzRead, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"agent\":\"reviewer\",\"fingerprint\":\"ab\"}",
            "{\"profile\":\"agent\",\"started_with\":{\"v\":1,\"from\":\"builtin\"}}",
            "{\"profile\":\"reviewer\",\"started_with\":{\"v\":1,\"from\":\"home\",\"permission_mode\":\"auto\",\"tools\":[\"read_file\",\"!shell\"],\"mcp_servers\":[\"github\"]}}",
            "{\"started_with\":{\"v\":1,\"from\":\"project\",\"permission_mode\":\"yolo\"}}",
            "{\"started_with\":{\"v\":2,\"from\":\"home\",\"extra\":[]}}",
            "{\"started_with\":{\"v\":1,\"from\":\"home\",\"tools\":[\"\\u0000\",\"a\\nb\",\"\"]}}",
            "{\"started_with\":{\"v\":1,\"from\":\"home\",\"tools\":[\"a\"],\"tools\":[\"b\"]}}",
            "{\"started_with\": { \"v\": 1, \"from\": \"pr\\u006fject\", \"tools\": [ \"read_file\" ] }}",
        }) ++ @import("fuzz_corpus").subagent_started_with.*),
    });
}

test "every saved input of the subagent_started_with fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").subagent_started_with);
}

test "a mod profile started_with round trips with its mod name and never carries permission_mode" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const mod_profile: profiles.Profile = .{
        .name = "helper",
        .description = "Helps",
        .source = .mod,
        .mod_name = "alpha",
        .permission_mode = .yolo,
        .tools = &.{ "read_file", "!shell" },
        .mcp_servers = &.{"github"},
    };
    const started = of(&mod_profile);
    try testing.expect(started.permission_mode == null);
    try testing.expectEqualStrings("alpha", started.mod_name.?);

    const encoded = try encode(arena, started);
    try testing.expectEqualStrings(
        "{\"v\":1,\"from\":\"mod\",\"mod\":\"alpha\",\"tools\":[\"read_file\",\"!shell\"],\"mcp_servers\":[\"github\"]}",
        encoded,
    );
    const spawn_line = try arena.print("{{\"agent\":\"kid\",\"started_with\":{s}}}", .{encoded});
    const parsed = try read(arena, spawn_line);
    try testing.expect(parsed == .started);
    try testing.expect(eql(started, parsed.started));

    const duped = try dupe(testing.allocator, parsed.started);
    defer free(testing.allocator, duped);
    try testing.expect(eql(started, duped));

    const built = toProfile(duped, "helper");
    try testing.expectEqual(profiles.Source.mod, built.source);
    try testing.expectEqualStrings("alpha", built.mod_name.?);

    const invalid_cases = [_][]const u8{
        "{\"started_with\":{\"v\":1,\"from\":\"mod\"}}",
        "{\"started_with\":{\"v\":1,\"from\":\"home\",\"mod\":\"alpha\"}}",
        "{\"started_with\":{\"v\":1,\"from\":\"mod\",\"mod\":\"alpha\",\"permission_mode\":\"yolo\"}}",
        "{\"started_with\":{\"v\":1,\"from\":\"mod\",\"mod\":\"../evil\"}}",
        "{\"started_with\":{\"v\":1,\"from\":\"future_source\",\"extra\":\"x\"}}",
    };
    for (invalid_cases) |raw| {
        try testing.expectEqual(Read.invalid, try read(arena, raw));
    }
}
