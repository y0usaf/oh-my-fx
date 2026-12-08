const std = @import("std");
const io_mod = @import("io.zig");

const private_file_permissions = std.Io.File.Permissions.fromMode(0o600);

pub fn write(path: []const u8, contents: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
        .exclusive = true,
        .truncate = false,
        .permissions = private_file_permissions,
    });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), contents);
    try file.sync(io_mod.getIo());
}
