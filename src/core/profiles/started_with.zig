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
const text_utils = @import("../shared/text_utils.zig");
