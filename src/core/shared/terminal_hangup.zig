const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("io.zig");

pub const hangup_sign_wait_ms: i32 = 5;

extern "c" fn tcgetpgrp(fd: std.posix.fd_t) std.posix.pid_t;
extern "c" fn getpgrp() std.posix.pid_t;

var null_device_mutex: std.Io.Mutex = .init;
var null_device_read = false;
var null_device: ?u64 = null;

fn nullDevice() ?u64 {
    const zio = io_mod.getIo();
    null_device_mutex.lockUncancelable(zio);
    defer null_device_mutex.unlock(zio);
    if (!null_device_read) {
        null_device_read = true;
        null_device = pathDeviceNumber("/dev/null");
    }
    return null_device;
}

pub fn isNullDevice(fd: std.posix.fd_t) bool {
    const null_number = nullDevice() orelse return false;
    const fd_number = fdDeviceNumber(fd) orelse return false;
    return fd_number == null_number;
}

fn fdDeviceNumber(fd: std.posix.fd_t) ?u64 {
    if (comptime builtin.target.os.tag == .linux) {
        var buf = std.mem.zeroes(std.os.linux.Statx);
        const flags = std.os.linux.AT.EMPTY_PATH;
        if (std.os.linux.errno(std.os.linux.statx(fd, "", flags, std.os.linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return null;
        return linuxDeviceNumber(buf.rdev_major, buf.rdev_minor);
    }
    var st = std.mem.zeroes(std.c.Stat);
    if (std.c.fstat(fd, &st) != 0) return null;
    return @as(u32, @bitCast(st.rdev));
}

fn pathDeviceNumber(path: [*:0]const u8) ?u64 {
    if (comptime builtin.target.os.tag == .linux) {
        var buf = std.mem.zeroes(std.os.linux.Statx);
        if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, path, 0, std.os.linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return null;
        return linuxDeviceNumber(buf.rdev_major, buf.rdev_minor);
    }
    var st = std.mem.zeroes(std.c.Stat);
    if (std.c.stat(path, &st) != 0) return null;
    return @as(u32, @bitCast(st.rdev));
}

fn linuxDeviceNumber(major: u32, minor: u32) u64 {
    return (@as(u64, major) << 32) | minor;
}

fn fdMode(fd: std.posix.fd_t) ?u32 {
    if (comptime builtin.target.os.tag == .linux) {
        var buf = std.mem.zeroes(std.os.linux.Statx);
        const flags = std.os.linux.AT.EMPTY_PATH;
        if (std.os.linux.errno(std.os.linux.statx(fd, "", flags, std.os.linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return null;
        return @as(u32, buf.mode);
    }
    var st = std.mem.zeroes(std.c.Stat);
    if (std.c.fstat(fd, &st) != 0) return null;
    return @as(u32, st.mode);
}

const file_type_mask: u32 = 0o170000;
const character_device_type: u32 = 0o020000;

fn isCharacterDeviceMode(mode: u32) bool {
    return mode & file_type_mask == character_device_type;
}

fn fdIsTerminal(fd: std.posix.fd_t) bool {
    return std.c.isatty(fd) != 0;
}

pub fn terminalGone(fd: std.posix.fd_t, err: anyerror) bool {
    if (err != error.InputOutput) return false;
    return goneCheck(fd, true);
}

fn goneCheck(fd: std.posix.fd_t, eio_failure: bool) bool {
    if (comptime builtin.target.os.tag == .wasi) return false;
    const mode = fdMode(fd) orelse return true;
    var seen: Gathered = .{ .character_device = isCharacterDeviceMode(mode), .eio_failure = eio_failure };
    while (true) {
        switch (goneStep(seen)) {
            .gone => return true,
            .not_gone => return false,
            .need_null_device => seen.null_device = isNullDevice(fd),
            .need_first_poll => seen.hangup_at_first_poll = pollGoneFlags(fd) catch return false,
            .need_foreground => seen.foreign_foreground = foreignForeground(fd),
            .need_still_terminal => seen.still_terminal = fdIsTerminal(fd),
            .check_again => {
                io_mod.sleep(@as(u64, @intCast(hangup_sign_wait_ms)) * std.time.ns_per_ms);
                seen.hangup_at_second_poll = pollGoneFlags(fd) catch return false;
            },
        }
    }
}

const gone_poll_flags = std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;

fn pollGoneFlags(fd: std.posix.fd_t) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
    _ = try std.posix.poll(&fds, 0);
    return (fds[0].revents & gone_poll_flags) != 0;
}

fn foreignForeground(fd: std.posix.fd_t) bool {
    const fg_pgid = tcgetpgrp(fd);
    return fg_pgid > 0 and fg_pgid != getpgrp();
}

pub fn terminalInputGone(fd: std.posix.fd_t) bool {
    return goneCheck(fd, false);
}

pub fn requireTerminals(in_fd: std.posix.fd_t, out_fd: std.posix.fd_t) error{ NotATerminal, TerminalHungUp }!void {
    const in_is_terminal = fdIsTerminal(in_fd);
    const out_is_terminal = fdIsTerminal(out_fd);
    if (in_is_terminal and out_is_terminal) return;
    if (comptime builtin.target.os.tag == .linux) {
        if (!in_is_terminal and terminalHungUp(in_fd)) return error.TerminalHungUp;
        if (!out_is_terminal and terminalHungUp(out_fd)) return error.TerminalHungUp;
    } else if (comptime builtin.target.os.tag != .wasi) {
        if (in_is_terminal and (pollGoneFlags(in_fd) catch false)) return error.TerminalHungUp;
        if (out_is_terminal and (pollGoneFlags(out_fd) catch false)) return error.TerminalHungUp;
    }
    return error.NotATerminal;
}

pub fn terminalHungUp(fd: std.posix.fd_t) bool {
    const is_terminal = fdIsTerminal(fd);
    if (comptime builtin.target.os.tag == .linux) {
        if (is_terminal) return false;
        const mode = fdMode(fd) orelse return false;
        return isCharacterDeviceMode(mode) and !isNullDevice(fd) and (pollGoneFlags(fd) catch false);
    }
    if (comptime builtin.target.os.tag == .wasi) return false;
    return is_terminal and (pollGoneFlags(fd) catch false);
}

pub fn tcsetattrOrHangUp(fd: std.posix.fd_t, action: std.posix.TCSA, term: std.posix.termios) !void {
    io_mod.tcsetattr(fd, action, term) catch |err| {
        if (terminalInputGone(fd)) return error.TerminalHungUp;
        return err;
    };
}

pub fn lineReadGone(fd: std.posix.fd_t, interface_err: anyerror, reader_err: ?anyerror) bool {
    return terminalGone(fd, reader_err orelse interface_err);
}

const Gathered = struct {
    character_device: bool,
    eio_failure: bool = true,
    null_device: ?bool = null,
    hangup_at_first_poll: ?bool = null,
    foreign_foreground: ?bool = null,
    still_terminal: ?bool = null,
    hangup_at_second_poll: ?bool = null,
};

const GoneStep = enum {
    gone,
    not_gone,
    check_again,
    need_null_device,
    need_first_poll,
    need_foreground,
    need_still_terminal,
};

fn goneStep(seen: Gathered) GoneStep {
    if (!seen.character_device) return .not_gone;
    const is_null_device = seen.null_device orelse return .need_null_device;
    if (is_null_device) return .not_gone;
    const hangup_first = seen.hangup_at_first_poll orelse return .need_first_poll;
    if (hangup_first) return .gone;
    const foreign = seen.foreign_foreground orelse return .need_foreground;
    if (foreign) return .gone;
    if (seen.eio_failure) {
        const still = seen.still_terminal orelse return .need_still_terminal;
        if (!still) return .gone;
    }
    const hangup_second = seen.hangup_at_second_poll orelse return .check_again;
    return if (hangup_second) .gone else .not_gone;
}
