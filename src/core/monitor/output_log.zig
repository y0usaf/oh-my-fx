const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");

const Allocator = std.mem.Allocator;

const folder_name = "monitors";

pub const max_file_bytes: u64 = 4 * 1024 * 1024;

fn plainName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn folderPath(alloc: Allocator, home: []const u8, session_id: []const u8) ![]u8 {
    if (!plainName(session_id)) return error.InvalidName;
    return profile_paths.rootPath(alloc, home, &.{ folder_name, session_id });
}

pub fn filePath(alloc: Allocator, home: []const u8, session_id: []const u8, monitor_id: []const u8) ![]u8 {
    if (!plainName(session_id) or !plainName(monitor_id)) return error.InvalidName;
    const name = try fmt_rt.allocPrint(alloc, "{s}.log", .{monitor_id});
    defer alloc.free(name);
    return profile_paths.rootPath(alloc, home, &.{ folder_name, session_id, name });
}

pub fn append(alloc: Allocator, home: []const u8, session_id: []const u8, monitor_id: []const u8, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    const folder = try folderPath(alloc, home, session_id);
    defer alloc.free(folder);
    try io_mod.makeDirRecursive(folder);
    const path = try filePath(alloc, home, session_id, monitor_id);
    defer alloc.free(path);
    const io = io_mod.getIo();
    var opened = try openForAppend(path);
    if (opened.size >= max_file_bytes) {
        opened.file.close(io);
        const older = try fmt_rt.allocPrint(alloc, "{s}.1", .{path});
        defer alloc.free(older);
        try std.Io.Dir.renameAbsolute(path, older, io);
        opened = try openForAppend(path);
    }
    defer opened.file.close(io);
    try opened.file.writePositionalAll(io, bytes, opened.size);
}

const Opened = struct { file: std.Io.File, size: u64 };

fn openForAppend(path: []const u8) !Opened {
    const io = io_mod.getIo();
    const file = try createForAppend(path);
    errdefer file.close(io);
    return .{ .file = file, .size = (try file.stat(io)).size };
}

fn createForAppend(path: []const u8) !std.Io.File {
    return io_mod.openRegularFileForAppendAbsolute(path, .follow);
}

pub fn removeSession(alloc: Allocator, home: []const u8, session_id: []const u8) void {
    const folder = folderPath(alloc, home, session_id) catch return;
    defer alloc.free(folder);
    std.Io.Dir.cwd().deleteTree(io_mod.getIo(), folder) catch return;
}
