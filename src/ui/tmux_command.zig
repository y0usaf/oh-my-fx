const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../core/shared/io.zig");
const process_group = @import("../core/shared/process_group.zig");

const Allocator = std.mem.Allocator;

pub var test_socket: if (builtin.is_test) ?[]const u8 else void = if (builtin.is_test) null else {};

pub const TestRunner = *const fn (Allocator, []const []const u8) anyerror!void;
pub var test_runner: if (builtin.is_test) ?TestRunner else void = if (builtin.is_test) null else {};

const max_argv = 16;

pub fn run(alloc: Allocator, args: []const []const u8) !std.process.RunResult {
    if (comptime builtin.is_test) {
        if (test_runner) |runner| {
            try runner(alloc, args);
            return .{ .term = .{ .exited = 0 }, .stdout = try alloc.alloc(u8, 0), .stderr = try alloc.alloc(u8, 0) };
        }
    }
    const socket = try socketFor(builtin.is_test, if (comptime builtin.is_test) test_socket else null);
    var argv_buf: [max_argv][]const u8 = undefined;
    const argv = try argvFor(&argv_buf, socket, args);
    return process_group.runChild(alloc, io_mod.getIo(), .{ .argv = argv });
}

fn socketFor(comptime is_test: bool, socket: ?[]const u8) error{TmuxServerNotPrivate}!?[]const u8 {
    if (!is_test) return null;
    const path = socket orelse return error.TmuxServerNotPrivate;
    if (!inTestTmpFolder(path)) return error.TmuxServerNotPrivate;
    return path;
}

fn inTestTmpFolder(path: []const u8) bool {
    const body = if (std.mem.startsWith(u8, path, "/")) path[1..] else path;
    var parts = std.mem.splitScalar(u8, body, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    var last = std.mem.splitBackwardsScalar(u8, body, '/');
    _ = last.next() orelse return false;
    _ = last.next() orelse return false;
    const tmp = last.next() orelse return false;
    const cache = last.next() orelse return false;
    return std.mem.eql(u8, tmp, "tmp") and std.mem.eql(u8, cache, ".zig-cache");
}

fn argvFor(buf: *[max_argv][]const u8, socket: ?[]const u8, args: []const []const u8) error{TooManyTmuxArgs}![]const []const u8 {
    var len: usize = 0;
    buf[len] = "tmux";
    len += 1;
    if (socket) |path| {
        buf[len] = "-S";
        buf[len + 1] = path;
        len += 2;
    }
    if (args.len > buf.len - len) return error.TooManyTmuxArgs;
    @memcpy(buf[len..][0..args.len], args);
    return buf[0 .. len + args.len];
}
