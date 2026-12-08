const std = @import("std");

pub fn parse(text: []const u8) error{NotOneProcess}!std.posix.pid_t {
    const pid = std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \t\r\n"), 10) catch return error.NotOneProcess;
    return check(pid);
}

pub fn check(pid: std.posix.pid_t) error{NotOneProcess}!std.posix.pid_t {
    if (pid <= 1) return error.NotOneProcess;
    return pid;
}

pub fn group(leader: std.posix.pid_t) error{NotOneProcess}!std.posix.pid_t {
    _ = try check(leader);
    return -leader;
}
