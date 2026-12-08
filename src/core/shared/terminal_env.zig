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
