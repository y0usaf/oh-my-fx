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

test "a reported pid counts only when it names one process" {
    try std.testing.expectEqual(@as(std.posix.pid_t, 2), try parse("2"));
    try std.testing.expectEqual(@as(std.posix.pid_t, 4242), try parse("4242"));
    try std.testing.expectEqual(@as(std.posix.pid_t, 4242), try parse(" 4242\r\n"));
    const max = std.math.maxInt(std.posix.pid_t);
    try std.testing.expectEqual(@as(std.posix.pid_t, max), try parse(std.fmt.comptimePrint("{d}", .{max})));
    const min = std.fmt.comptimePrint("{d}", .{std.math.minInt(std.posix.pid_t)});
    for ([_][]const u8{ "1", " 1\n", "0", "-0", "-1", "-4242", min, "", " ", "pid", "12 34", "2147483648" }) |text| {
        try std.testing.expectError(error.NotOneProcess, parse(text));
    }
}

test "a group target is the negated leader, only for a leader that names one group" {
    try std.testing.expectEqual(@as(std.posix.pid_t, -2), try group(2));
    try std.testing.expectEqual(@as(std.posix.pid_t, -4242), try group(4242));
    const max = std.math.maxInt(std.posix.pid_t);
    try std.testing.expectEqual(@as(std.posix.pid_t, -max), try group(max));
    for ([_]std.posix.pid_t{ 1, 0, -1, -4242, std.math.minInt(std.posix.pid_t) }) |leader| {
        try std.testing.expectError(error.NotOneProcess, group(leader));
    }
}

test "check passes a pid only when it is above 1" {
    try std.testing.expectEqual(@as(std.posix.pid_t, 2), try check(2));
    const max = std.math.maxInt(std.posix.pid_t);
    try std.testing.expectEqual(@as(std.posix.pid_t, max), try check(max));
    for ([_]std.posix.pid_t{ 1, 0, -1, std.math.minInt(std.posix.pid_t) }) |pid| {
        try std.testing.expectError(error.NotOneProcess, check(pid));
    }
}
