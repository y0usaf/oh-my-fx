const std = @import("std");
const io_mod = @import("../shared/io.zig");
const poll_once = @import("../shared/poll_once.zig");
const testing_pid = @import("../shared/testing_pid.zig");

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

const settle_max_polls = 600;
const settle_poll_ms = 5;

pub fn groupGone(group: std.posix.pid_t) bool {
    return groupGoneWith(LibcKill, group);
}

const LibcKill = struct {
    fn call(group: std.posix.pid_t) std.posix.KillError!void {
        return std.posix.kill(-group, @fromBackingInt(@intCast(0)));
    }

    fn pause() void {
        io_mod.sleep(settle_poll_ms * std.time.ns_per_ms);
    }
};

fn groupGoneWith(comptime Killer: type, group: std.posix.pid_t) bool {
    _ = testing_pid.group(group) catch return false;
    for (0..settle_max_polls) |_| {
        Killer.call(group) catch |err| switch (err) {
            error.ProcessNotFound => return true,
            error.PermissionDenied => {
                Killer.pause();
                continue;
            },
            else => return false,
        };
        return false;
    }
    return false;
}

pub const Signal = struct {
    path: [:0]u8,
    file: std.Io.File,

    pub fn create(alloc: std.mem.Allocator, dir: []const u8, name: []const u8) !Signal {
        const path = try std.Io.Dir.path.joinZ(alloc, &.{ dir, name });
        errdefer alloc.free(path);
        if (mkfifo(path.ptr, 0o600) != 0) return error.MkfifoFailed;
        const file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{ .mode = .read_write });
        return .{ .path = path, .file = file };
    }

    pub fn deinit(self: *Signal, alloc: std.mem.Allocator) void {
        const io = io_mod.getIo();
        self.file.close(io);
        std.Io.Dir.deleteFileAbsolute(io, self.path) catch {};
        alloc.free(self.path);
    }

    pub fn waitLine(self: *Signal, buf: []u8, limit_ms: u32) ![]const u8 {
        const io = io_mod.getIo();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + @as(i64, limit_ms);
        var filled: usize = 0;
        while (true) {
            if (std.mem.findScalar(u8, buf[0..filled], '\n')) |end| return buf[0..end];
            if (filled == buf.len) return error.LineTooLong;
            const left = deadline - std.Io.Clock.awake.now(io).toMilliseconds();
            if (left <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = self.file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            switch (try poll_once.pollOnce(&fds, left)) {
                .interrupted => continue,
                .timed_out => return error.Timeout,
                .ready => {},
            }
            const n = try std.posix.read(self.file.handle, buf[filled..]);
            if (n == 0) return error.EndOfStream;
            filled += n;
        }
    }
};
