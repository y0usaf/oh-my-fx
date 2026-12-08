const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const tree_mod = @import("tree.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Tree = tree_mod.Tree;

const magic = "fx-file-index-v4\n";
const max_bytes: usize = 64 * 1024 * 1024;
const max_path_bytes: usize = 4096;

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    trees: []const Tree,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn load(alloc: Allocator, path: []const u8, roots: []const []const u8) Allocator.Error!?Snapshot {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = readAdmitted(arena, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {
            arena_state.deinit();
            return null;
        },
        else => {
            debug_trace.logf("indexer", "snapshot ignored reason={s}", .{@errorName(err)});
            arena_state.deinit();
            return null;
        },
    };
    const trees = decode(arena, bytes, roots) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSnapshot => {
            debug_trace.logf("indexer", "snapshot ignored reason=invalid_contents", .{});
            arena_state.deinit();
            return null;
        },
    };
    return .{ .arena = arena_state, .trees = trees };
}

fn readAdmitted(arena: Allocator, path: []const u8) ![]const u8 {
    const io = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or (stat.permissions.toMode() & 0o077) != 0 or stat.size > max_bytes) return error.InvalidSnapshot;
    const bytes = try arena.alloc(u8, @intCast(stat.size));
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(bytes.len, offset + 64 * 1024);
        const read = try file.readPositionalAll(io, bytes[offset..end], offset);
        if (read != end - offset) return error.InvalidSnapshot;
        offset = end;
    }
    if (bytes.len < magic.len + Sha256.digest_length or !std.mem.startsWith(u8, bytes, magic)) return error.InvalidSnapshot;
    const payload = bytes[magic.len + Sha256.digest_length ..];
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(payload, &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[magic.len..][0..Sha256.digest_length])) return error.InvalidSnapshot;
    return payload;
}

pub fn save(alloc: Allocator, path: []const u8, trees: []const Tree) !void {
    const io = io_mod.getIo();
    var empty = true;
    for (trees) |tree| empty = empty and tree.entries.len == 0;
    if (empty) {
        std.Io.Dir.deleteFileAbsolute(io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    }
    var payload: std.Io.Writer.Allocating = .init(alloc);
    defer payload.deinit();
    try encode(&payload.writer, trees);
    if (payload.written().len > max_bytes - magic.len - Sha256.digest_length) return error.SnapshotTooLarge;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(magic);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(payload.written(), &digest, .{});
    try out.writer.writeAll(&digest);
    try out.writer.writeAll(payload.written());

    const dir_path = std.Io.Dir.path.dirname(path) orelse return error.InvalidSnapshotPath;
    try io_mod.makeDirRecursive(dir_path);
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .follow_symlinks = false, .iterate = true });
    defer dir.close(io);
    var verified: io_mod.VerifiedDir = .{ .dir = dir };
    try io_mod.durableReplaceVerified(alloc, &verified, std.Io.Dir.path.basename(path), out.written());
    try dir.setPermissions(io, .fromMode(0o700));
}

fn writeInt(writer: *std.Io.Writer, comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try writer.writeAll(&bytes);
}

fn writeString(writer: *std.Io.Writer, value: []const u8) !void {
    try writeInt(writer, u32, @intCast(value.len));
    try writer.writeAll(value);
}

fn encode(writer: *std.Io.Writer, trees: []const Tree) !void {
    try writeInt(writer, u32, @intCast(trees.len));
    for (trees) |tree| {
        try writeString(writer, tree.root);
        try writeInt(writer, u64, tree.root_inode);
        try writeInt(writer, i64, tree.scan_started_ns);
        const flags: u8 = @as(u8, @intFromBool(tree.repository)) | @as(u8, @intFromBool(tree.incomplete)) << 1 | @as(u8, @intFromBool(tree.cap_reached)) << 2;
        try writer.writeByte(flags);
        try writeInt(writer, u64, tree.skipped_overlong);
        try writeInt(writer, u32, @intCast(tree.skipped_names.len));
        for (tree.skipped_names) |name| try writeString(writer, name);
        try writeInt(writer, u32, @intCast(tree.skipped.len));
        for (tree.skipped) |path| try writeString(writer, path);
        try writeInt(writer, u32, @intCast(tree.entries.len));
        for (tree.entries) |entry| {
            try writer.writeByte(@backingInt(entry.kind));
            try writeString(writer, entry.path);
        }
        try writeInt(writer, u32, @intCast(tree.folders.len));
        for (tree.folders) |folder| {
            try writeString(writer, folder.rel);
            try writeInt(writer, u64, folder.inode);
            try writeInt(writer, i64, folder.mtime_ns);
            try writeInt(writer, i64, folder.ctime_ns);
            try writer.writeByte(@as(u8, @intFromBool(folder.reusable)) | @as(u8, @intFromBool(folder.boundary)) << 1 | @as(u8, @intFromBool(folder.excluded)) << 2);
        }
        try writeInt(writer, u32, @intCast(tree.sources.len));
        for (tree.sources) |source| {
            try writeString(writer, source.path);
            const source_flags: u8 = @as(u8, @intFromBool(source.exists)) | @as(u8, @intFromBool(source.identity_only)) << 1 |
                @as(u8, @intFromBool(source.reusable)) << 2 | @as(u8, @intFromBool(source.follow_symlinks)) << 3;
            try writer.writeByte(source_flags);
            try writeInt(writer, u64, source.inode);
            try writeInt(writer, u64, source.size);
            try writeInt(writer, i64, source.mtime_ns);
            try writeInt(writer, i64, source.ctime_ns);
        }
    }
}

const Decoder = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Decoder, len: usize) error{InvalidSnapshot}![]const u8 {
        if (len > self.bytes.len - self.pos) return error.InvalidSnapshot;
        defer self.pos += len;
        return self.bytes[self.pos .. self.pos + len];
    }

    fn int(self: *Decoder, comptime T: type) error{InvalidSnapshot}!T {
        return std.mem.readInt(T, (try self.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn count(self: *Decoder, min_item_bytes: usize) error{InvalidSnapshot}!usize {
        const value = try self.int(u32);
        if (value > (self.bytes.len - self.pos) / min_item_bytes) return error.InvalidSnapshot;
        return value;
    }

    fn string(self: *Decoder, arena: Allocator, max: usize, allow_empty: bool) (Allocator.Error || error{InvalidSnapshot})![]const u8 {
        const len = try self.int(u32);
        if (len > max or (len == 0 and !allow_empty)) return error.InvalidSnapshot;
        const value = try self.take(len);
        if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidSnapshot;
        return arena.dupe(u8, value);
    }
};

fn decode(arena: Allocator, bytes: []const u8, roots: []const []const u8) (Allocator.Error || error{InvalidSnapshot})![]const Tree {
    var decoder: Decoder = .{ .bytes = bytes };
    const tree_count = try decoder.count(1);
    if (tree_count != roots.len) return error.InvalidSnapshot;
    const trees = try arena.alloc(Tree, tree_count);
    for (trees, roots) |*tree, expected_root| {
        const root = try decoder.string(arena, max_path_bytes, false);
        if (!std.mem.eql(u8, root, expected_root)) return error.InvalidSnapshot;
        const root_inode = try decoder.int(u64);
        const scan_started_ns = try decoder.int(i64);
        const flags = (try decoder.take(1))[0];
        if (flags & ~@as(u8, 0b111) != 0) return error.InvalidSnapshot;
        const skipped_overlong = try decoder.int(u64);
        const names = try arena.alloc([]const u8, try decoder.count(4));
        for (names) |*name| name.* = try decoder.string(arena, 255, false);
        const skipped = try arena.alloc([]const u8, try decoder.count(4));
        for (skipped) |*path| path.* = try decoder.string(arena, max_path_bytes, false);
        const entries = try arena.alloc(tree_mod.Entry, try decoder.count(5));
        for (entries) |*entry| {
            const kind = (try decoder.take(1))[0];
            if (kind > 1) return error.InvalidSnapshot;
            entry.* = .{ .kind = @fromBackingInt(@intCast(kind)), .path = try decoder.string(arena, max_path_bytes, false) };
        }
        const folders = try arena.alloc(tree_mod.FolderStamp, try decoder.count(29));
        for (folders) |*folder| {
            const rel = try decoder.string(arena, max_path_bytes, true);
            const inode = try decoder.int(u64);
            const mtime_ns = try decoder.int(i64);
            const ctime_ns = try decoder.int(i64);
            const folder_flags = (try decoder.take(1))[0];
            if (folder_flags & ~@as(u8, 7) != 0) return error.InvalidSnapshot;
            folder.* = .{
                .rel = rel,
                .inode = inode,
                .mtime_ns = mtime_ns,
                .ctime_ns = ctime_ns,
                .reusable = folder_flags & 1 != 0,
                .boundary = folder_flags & 2 != 0,
                .excluded = folder_flags & 4 != 0,
            };
        }
        const stamps = try arena.alloc(tree_mod.SourceStamp, try decoder.count(37));
        for (stamps) |*source| {
            const path = try decoder.string(arena, max_path_bytes, false);
            const source_flags = (try decoder.take(1))[0];
            if (source_flags & ~@as(u8, 0b1111) != 0) return error.InvalidSnapshot;
            source.* = .{
                .path = path,
                .exists = source_flags & 1 != 0,
                .identity_only = source_flags & 2 != 0,
                .reusable = source_flags & 4 != 0,
                .follow_symlinks = source_flags & 8 != 0,
                .inode = try decoder.int(u64),
                .size = try decoder.int(u64),
                .mtime_ns = try decoder.int(i64),
                .ctime_ns = try decoder.int(i64),
            };
        }
        tree.* = .{
            .root = root,
            .root_inode = root_inode,
            .scan_started_ns = scan_started_ns,
            .repository = flags & 1 != 0,
            .incomplete = flags & 2 != 0,
            .cap_reached = flags & 4 != 0,
            .skipped_overlong = std.math.cast(usize, skipped_overlong) orelse return error.InvalidSnapshot,
            .skipped_names = names,
            .skipped = skipped,
            .entries = entries,
            .folders = folders,
            .sources = stamps,
        };
    }
    if (decoder.pos != bytes.len) return error.InvalidSnapshot;
    return trees;
}
