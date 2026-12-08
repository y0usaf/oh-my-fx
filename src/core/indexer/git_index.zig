const std = @import("std");
const bounded_read = @import("bounded_read.zig");

const Allocator = std.mem.Allocator;

const max_index_bytes: usize = 128 * 1024 * 1024;

const mode_type_mask: u32 = 0o170000;
const mode_gitlink: u32 = 0o160000;

pub const Entry = struct {
    path: []const u8,
    gitlink: bool,
};

pub const Index = struct {
    entries: []const Entry,
    data: []const u8 = &.{},
};

pub const Outcome = union(enum) {
    missing,
    index: Index,
    unavailable: []const u8,
};

pub const HashFormat = enum { sha1, sha256 };

pub fn read(arena: Allocator, data_alloc: Allocator, path: []const u8, hash: HashFormat) Allocator.Error!Outcome {
    const data = switch (try bounded_read.readAbsolute(data_alloc, path, max_index_bytes)) {
        .content => |bytes| bytes,
        .missing => return .missing,
        .unavailable => |reason| return .{ .unavailable = reason },
    };
    const outcome = parse(arena, data, hash) catch |err| {
        data_alloc.free(data);
        return err;
    };
    switch (outcome) {
        .index => |index| return .{ .index = .{ .entries = index.entries, .data = data } },
        .missing, .unavailable => {
            data_alloc.free(data);
            return outcome;
        },
    }
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn take(self: *Reader, len: usize) ?[]const u8 {
        if (len > self.data.len - self.pos) return null;
        const bytes = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return bytes;
    }

    fn int(self: *Reader, comptime T: type) ?T {
        const bytes = self.take(@sizeOf(T)) orelse return null;
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
    }

    fn varint(self: *Reader) ?usize {
        var byte = (self.take(1) orelse return null)[0];
        var value: usize = byte & 0x7f;
        while (byte & 0x80 != 0) {
            value = std.math.add(usize, value, 1) catch return null;
            if (value > std.math.maxInt(usize) >> 7) return null;
            byte = (self.take(1) orelse return null)[0];
            value = (value << 7) | (byte & 0x7f);
        }
        return value;
    }
};

pub fn parse(arena: Allocator, data: []const u8, hash: HashFormat) Allocator.Error!Outcome {
    const hash_len: usize = switch (hash) {
        .sha1 => 20,
        .sha256 => 32,
    };
    if (data.len < 12 + hash_len) return .{ .unavailable = "index_truncated" };
    var reader: Reader = .{ .data = data[0 .. data.len - hash_len] };
    const signature = reader.take(4).?;
    if (!std.mem.eql(u8, signature, "DIRC")) return .{ .unavailable = "index_signature" };
    const version = reader.int(u32).?;
    if (version < 2 or version > 4) return .{ .unavailable = "index_version" };
    const count = reader.int(u32).?;
    if (count > (reader.data.len - reader.pos) / (44 + hash_len)) return .{ .unavailable = "index_truncated" };

    const entries = try arena.alloc(Entry, count);
    var kept: usize = 0;
    var previous: []const u8 = "";
    var path_buffer: std.ArrayList(u8) = .empty;
    for (0..count) |_| {
        const start = reader.pos;
        _ = reader.take(24) orelse return .{ .unavailable = "index_truncated" };
        const mode = reader.int(u32) orelse return .{ .unavailable = "index_truncated" };
        _ = reader.take(12 + hash_len) orelse return .{ .unavailable = "index_truncated" };
        const flags = reader.int(u16) orelse return .{ .unavailable = "index_truncated" };
        if (flags & 0x4000 != 0) {
            if (version < 3) return .{ .unavailable = "index_extended_flags" };
            _ = reader.int(u16) orelse return .{ .unavailable = "index_truncated" };
        }
        const stage = (flags >> 12) & 0x3;

        const path: []const u8 = if (version == 4) blk: {
            const strip = reader.varint() orelse return .{ .unavailable = "index_prefix" };
            if (strip > previous.len) return .{ .unavailable = "index_prefix" };
            const rest = reader.data[reader.pos..];
            const end = std.mem.findScalar(u8, rest, 0) orelse return .{ .unavailable = "index_truncated" };
            path_buffer.clearRetainingCapacity();
            try path_buffer.appendSlice(arena, previous[0 .. previous.len - strip]);
            try path_buffer.appendSlice(arena, rest[0..end]);
            reader.pos += end + 1;
            break :blk try arena.dupe(u8, path_buffer.items);
        } else blk: {
            const rest = reader.data[reader.pos..];
            const end = std.mem.findScalar(u8, rest, 0) orelse return .{ .unavailable = "index_truncated" };
            const name = rest[0..end];
            const fixed = reader.pos - start;
            const size = (fixed + name.len + 8) & ~@as(usize, 7);
            if (size > reader.data.len - start) return .{ .unavailable = "index_truncated" };
            reader.pos = start + size;
            break :blk name;
        };
        previous = path;
        if (path.len == 0) return .{ .unavailable = "index_empty_path" };
        if (stage != 0 and kept > 0 and std.mem.eql(u8, entries[kept - 1].path, path)) continue;
        entries[kept] = .{ .path = path, .gitlink = mode & mode_type_mask == mode_gitlink };
        kept += 1;
    }

    while (reader.pos < reader.data.len) {
        const name = reader.take(4) orelse return .{ .unavailable = "index_truncated" };
        const size = reader.int(u32) orelse return .{ .unavailable = "index_truncated" };
        if (!std.ascii.isUpper(name[0])) {
            if (std.mem.eql(u8, name, "link")) return .{ .unavailable = "index_split" };
            if (std.mem.eql(u8, name, "sdir")) return .{ .unavailable = "index_sparse" };
            return .{ .unavailable = "index_required_extension" };
        }
        _ = reader.take(size) orelse return .{ .unavailable = "index_truncated" };
    }
    return .{ .index = .{ .entries = entries[0..kept] } };
}

pub const TestEntry = struct { path: []const u8, mode: u32 = 0o100644, stage: u2 = 0 };

pub fn buildForTest(alloc: Allocator, version: u32, hash: HashFormat, entries: []const TestEntry, extensions: []const u8) ![]u8 {
    const hash_len: usize = if (hash == .sha1) 20 else 32;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(alloc, "DIRC");
    try appendInt(alloc, &out, u32, version);
    try appendInt(alloc, &out, u32, @intCast(entries.len));
    var previous: []const u8 = "";
    for (entries) |entry| {
        const start = out.items.len;
        try out.appendNTimes(alloc, 0, 24);
        try appendInt(alloc, &out, u32, entry.mode);
        try out.appendNTimes(alloc, 0, 12 + hash_len);
        const name_len: u16 = @intCast(@min(entry.path.len, 0xfff));
        try appendInt(alloc, &out, u16, (@as(u16, entry.stage) << 12) | name_len);
        if (version == 4) {
            var common: usize = 0;
            while (common < previous.len and common < entry.path.len and previous[common] == entry.path[common]) common += 1;
            try appendVarint(alloc, &out, previous.len - common);
            try out.appendSlice(alloc, entry.path[common..]);
            try out.append(alloc, 0);
        } else {
            try out.appendSlice(alloc, entry.path);
            const fixed = out.items.len - start - entry.path.len;
            const size = (fixed + entry.path.len + 8) & ~@as(usize, 7);
            try out.appendNTimes(alloc, 0, size - (out.items.len - start));
        }
        previous = entry.path;
    }
    try out.appendSlice(alloc, extensions);
    try out.appendNTimes(alloc, 0xab, hash_len);
    return out.toOwnedSlice(alloc);
}

fn appendInt(alloc: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .big);
    try out.appendSlice(alloc, &bytes);
}

fn appendVarint(alloc: Allocator, out: *std.ArrayList(u8), value: usize) !void {
    var buffer: [16]u8 = undefined;
    var pos: usize = buffer.len - 1;
    var remaining = value;
    buffer[pos] = @intCast(remaining & 0x7f);
    while (true) {
        remaining >>= 7;
        if (remaining == 0) break;
        remaining -= 1;
        pos -= 1;
        buffer[pos] = @intCast(0x80 | (remaining & 0x7f));
    }
    try out.appendSlice(alloc, buffer[pos..]);
}
