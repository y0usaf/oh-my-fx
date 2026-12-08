const std = @import("std");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const Outcome = union(enum) {
    content: []u8,
    missing,
    unavailable: []const u8,
};

pub fn readAt(alloc: Allocator, dir: std.Io.Dir, sub_path: []const u8, max_bytes: usize) Allocator.Error!Outcome {
    return readWith(alloc, dir, sub_path, max_bytes, .no_follow);
}

pub fn readAbsolute(alloc: Allocator, path: []const u8, max_bytes: usize) Allocator.Error!Outcome {
    if (!std.Io.Dir.path.isAbsolute(path)) return .{ .unavailable = "relative_path" };
    return readAt(alloc, std.Io.Dir.cwd(), path, max_bytes);
}

pub fn readUserAbsolute(alloc: Allocator, path: []const u8, max_bytes: usize) Allocator.Error!Outcome {
    if (!std.Io.Dir.path.isAbsolute(path)) return .{ .unavailable = "relative_path" };
    return readWith(alloc, std.Io.Dir.cwd(), path, max_bytes, .follow);
}

fn readWith(
    alloc: Allocator,
    dir: std.Io.Dir,
    sub_path: []const u8,
    max_bytes: usize,
    final_symlink: io_mod.FinalSymlinkPolicy,
) Allocator.Error!Outcome {
    const file = io_mod.openExistingReadOnlyRegularFile(dir, sub_path, final_symlink) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .{ .unavailable = @errorName(err) },
    };
    defer file.close(io_mod.getIo());
    if (try readSized(alloc, file, max_bytes)) |outcome| return outcome;
    var read_buffer: [8192]u8 = undefined;
    var reader = file.readerStreaming(io_mod.getIo(), &read_buffer);
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    reader.interface.appendRemaining(alloc, &content, .limited(max_bytes +| 1)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .{ .unavailable = "too_large" },
        error.ReadFailed => .{ .unavailable = if (reader.err) |read_err| @errorName(read_err) else @errorName(err) },
    };
    return .{ .content = try content.toOwnedSlice(alloc) };
}

fn readSized(alloc: Allocator, file: std.Io.File, max_bytes: usize) Allocator.Error!?Outcome {
    const io = io_mod.getIo();
    const stat = file.stat(io) catch |err| return .{ .unavailable = @errorName(err) };
    if (stat.size > max_bytes) return .{ .unavailable = "too_large" };
    const size: usize = @intCast(stat.size);
    const buffer = try alloc.alloc(u8, size + 1);
    const read = file.readPositionalAll(io, buffer, 0) catch |err| {
        alloc.free(buffer);
        return .{ .unavailable = @errorName(err) };
    };
    if (read > size) {
        alloc.free(buffer);
        return null;
    }
    return .{ .content = try alloc.realloc(buffer, read) };
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
