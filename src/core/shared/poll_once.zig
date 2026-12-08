const std = @import("std");
const posix = std.posix;

pub const Outcome = enum { ready, timed_out, interrupted };

pub fn pollOnce(fds: []posix.pollfd, timeout_ms: i64) posix.PollError!Outcome {
    const fds_count = std.math.cast(posix.nfds_t, fds.len) orelse return error.SystemResources;
    const timeout: i32 = @intCast(std.math.clamp(timeout_ms, 0, std.math.maxInt(i32)));
    const rc = posix.system.poll(fds.ptr, fds_count, timeout);
    return switch (posix.errno(rc)) {
        .SUCCESS => if (rc == 0) .timed_out else .ready,
        .INTR => .interrupted,
        .NOMEM => error.SystemResources,
        else => |err| posix.unexpectedErrno(err),
    };
}
