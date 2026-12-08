const std = @import("std");
const mcp = @import("../../mcp/mcp.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Key = [32]u8;

pub fn of(config: mcp.engine.Config) Key {
    return ofMod(config, null);
}

pub fn ofMod(config: mcp.engine.Config, mod_name: ?[]const u8) Key {
    var hasher = Sha256.init(.{});
    feedText(&hasher, config.name);
    switch (config.transport) {
        .stdio => |p| {
            feedByte(&hasher, 0);
            feedInt(&hasher, p.argv.len);
            for (p.argv) |arg| feedText(&hasher, arg);
            feedEnv(&hasher, p.environ_map);
            feedOptionalText(&hasher, p.cwd);
        },
        .http => |h| {
            feedByte(&hasher, 1);
            feedText(&hasher, h.url);
            feedInt(&hasher, h.headers.len);
            for (h.headers) |header| {
                feedText(&hasher, header.name);
                feedText(&hasher, header.value);
            }
        },
    }
    inline for (.{ "client_id", "client_secret", "client_metadata_url", "resource", "scopes" }) |field| {
        feedOptionalText(&hasher, @field(config.auth, field));
    }
    feedText(&hasher, config.auth.client_name);
    feedValue(&hasher, config.auth.flow);
    feedByte(&hasher, @intFromBool(config.timeouts != null));
    if (config.timeouts) |timeouts| feedValue(&hasher, timeouts);
    if (mod_name) |name| feedText(&hasher, name);
    const digest = hasher.finalResult();
    return std.fmt.bytesToHex(digest[0..16].*, .lower);
}

fn feedEnv(hasher: *Sha256, map: ?*const std.process.Environ.Map) void {
    feedByte(hasher, @intFromBool(map != null));
    const m = map orelse return;
    feedInt(hasher, m.count());
    var last: ?[]const u8 = null;
    var hashed: usize = 0;
    while (hashed < m.count()) : (hashed += 1) {
        var it = m.iterator();
        var next: ?[]const u8 = null;
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (last) |previous| if (std.mem.order(u8, key, previous) != .gt) continue;
            if (next == null or std.mem.order(u8, key, next.?) == .lt) next = key;
        }
        const key = next.?;
        feedText(hasher, key);
        feedText(hasher, m.get(key).?);
        last = key;
    }
}

fn feedByte(hasher: *Sha256, byte: u8) void {
    hasher.update(&.{byte});
}

fn feedInt(hasher: *Sha256, value: anytype) void {
    const bytes = std.mem.toBytes(value);
    hasher.update(&bytes);
}

fn feedText(hasher: *Sha256, text: []const u8) void {
    feedInt(hasher, @as(u32, @intCast(text.len)));
    hasher.update(text);
}

fn feedOptionalText(hasher: *Sha256, text: ?[]const u8) void {
    feedByte(hasher, @intFromBool(text != null));
    if (text) |value| feedText(hasher, value);
}

fn feedValue(hasher: *Sha256, value: anytype) void {
    switch (@typeInfo(@TypeOf(value))) {
        .int => feedInt(hasher, value),
        .bool => feedByte(hasher, @intFromBool(value)),
        .@"enum" => feedInt(hasher, @backingInt(value)),
        .@"struct" => {
            const info = @typeInfo(@TypeOf(value)).@"struct";
            inline for (info.field_names, info.field_types) |name, T| {
                _ = T;
                feedValue(hasher, @field(value, name));
            }
        },
        else => @compileError("an MCP server's config holds only integers, enums, bools, and structs of them"),
    }
}

const testing = std.testing;
const engine = mcp.engine;
const request = mcp.core.request;
