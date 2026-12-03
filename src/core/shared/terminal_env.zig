const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("io.zig");

pub fn noColorValue(value: ?[]const u8) bool {
    return nonEmpty(value);
}

pub fn dumbTerminalValue(value: ?[]const u8) bool {
    const term = value orelse return false;
    return std.mem.eql(u8, term, "dumb");
}

fn sshSessionValues(connection: ?[]const u8, tty: ?[]const u8) bool {
    return nonEmpty(connection) or nonEmpty(tty);
}

pub fn noColor() bool {
    return noColorValue(io_mod.getenv("NO_COLOR"));
}

pub fn dumbTerminal() bool {
    return dumbTerminalValue(io_mod.getenv("TERM"));
}

pub fn colorDisabled() bool {
    return noColor() or dumbTerminal();
}

pub fn stdoutIsTerminal() bool {
    if (comptime builtin.target.os.tag == .windows or !builtin.link_libc) return false;
    return std.c.isatty(std.posix.STDOUT_FILENO) != 0;
}

pub fn stdoutColumns() ?usize {
    return terminalColumns(std.posix.STDOUT_FILENO);
}

pub fn stderrColumns() ?usize {
    return terminalColumns(std.posix.STDERR_FILENO);
}

fn terminalColumns(fd: std.posix.fd_t) ?usize {
    if (comptime builtin.target.os.tag == .windows or !builtin.link_libc) return null;

    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    const rc = std.c.ioctl(fd, req, &ws);
    if (rc == -1 or ws.col == 0) return null;
    return @intCast(ws.col);
}

pub fn sshSession() bool {
    return sshSessionValues(io_mod.getenv("SSH_CONNECTION"), io_mod.getenv("SSH_TTY"));
}

fn nonEmpty(value: ?[]const u8) bool {
    const set = value orelse return false;
    return set.len > 0;
}

test "NO_COLOR counts only when it is set to something" {
    try std.testing.expect(noColorValue("1"));
    try std.testing.expect(noColorValue("0"));
    try std.testing.expect(!noColorValue(""));
    try std.testing.expect(!noColorValue(null));
}

test "only TERM=dumb is a dumb terminal" {
    try std.testing.expect(dumbTerminalValue("dumb"));
    try std.testing.expect(!dumbTerminalValue("xterm-256color"));
    try std.testing.expect(!dumbTerminalValue("dumb-ish"));
    try std.testing.expect(!dumbTerminalValue(null));
}

test "either SSH variable marks an SSH session" {
    try std.testing.expect(sshSessionValues("10.0.0.2 52144 10.0.0.9 22", null));
    try std.testing.expect(sshSessionValues(null, "/dev/pts/3"));
    try std.testing.expect(!sshSessionValues("", ""));
    try std.testing.expect(!sshSessionValues(null, null));
}
