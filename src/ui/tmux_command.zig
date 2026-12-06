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

fn expectArgv(want: []const []const u8, got: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "a tmux call names a private socket only in a test build" {
    var buf: [max_argv][]const u8 = undefined;
    const args = [_][]const u8{ "capture-pane", "-p", "-t", "%3" };

    try expectArgv(
        &.{ "tmux", "capture-pane", "-p", "-t", "%3" },
        try argvFor(&buf, try socketFor(false, "/x/.zig-cache/tmp/a/s"), &args),
    );
    try expectArgv(
        &.{ "tmux", "-S", "/x/.zig-cache/tmp/a/s", "capture-pane", "-p", "-t", "%3" },
        try argvFor(&buf, try socketFor(true, "/x/.zig-cache/tmp/a/s"), &args),
    );
    try std.testing.expectError(error.TmuxServerNotPrivate, socketFor(true, null));
    for ([_][]const u8{
        "/tmp/tmux-1000/default",
        "/x/.zig-cache/tmp/a/../../../tmp/tmux-1000/default",
        "/x/.zig-cache/tmp/../../tmp/tmux-1000/default",
        "/x/.zig-cache/tmp/a/./s",
        "/x/.zig-cache/tmp/a/b/s",
        "/x/.zig-cache/tmp/a/",
        "/x/.zig-cache/tmp/s",
        "",
        "/x/.zig-cache/tmp/./s",
        "/x/.zig-cache/tmp/a/../../../../y/.zig-cache/tmp/b/s",
        "/x/.zig-cache/tmp//s",
        "/private/tmp/tmux-501/default",
    }) |path| {
        try std.testing.expectError(error.TmuxServerNotPrivate, socketFor(true, path));
    }
    try std.testing.expectEqualStrings(".zig-cache/tmp/a/s", (try socketFor(true, ".zig-cache/tmp/a/s")).?);

    const many: [max_argv][]const u8 = @splat("x");
    try std.testing.expectError(error.TooManyTmuxArgs, argvFor(&buf, null, &many));
}

test "a tmux call in a test with no private server starts nothing" {
    const testing_close_hold = @import("../core/shared/testing_close_hold.zig");
    try std.testing.expectError(error.TmuxServerNotPrivate, run(std.testing.allocator, &.{"list-sessions"}));

    const List = struct {
        fn start() void {
            const result = run(std.testing.allocator, &.{"list-sessions"}) catch return;
            std.testing.allocator.free(result.stdout);
            std.testing.allocator.free(result.stderr);
        }
    };
    try std.testing.expect(!try testing_close_hold.heldAfterSave(List.start, .{}));
}

test "a tmux call in a test reaches the test's own server" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(folder);
    const socket = try std.Io.Dir.path.join(std.testing.allocator, &.{ folder, "s" });
    defer std.testing.allocator.free(socket);
    test_socket = socket;
    defer test_socket = null;

    const session = try std.mem.concat(std.testing.allocator, u8, &.{ "fx-door-", std.Io.Dir.path.basename(folder) });
    defer std.testing.allocator.free(session);

    const started = run(std.testing.allocator, &.{ "-f", "/dev/null", "new-session", "-d", "-s", session, "sleep 30" }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    std.testing.allocator.free(started.stdout);
    std.testing.allocator.free(started.stderr);
    if (started.term != .exited or started.term.exited != 0) return error.SkipZigTest;
    var reached_own = false;
    defer {
        const stop: []const []const u8 = if (reached_own) &.{"kill-server"} else &.{ "kill-session", "-t", session };
        if (run(std.testing.allocator, stop)) |stopped| {
            std.testing.allocator.free(stopped.stdout);
            std.testing.allocator.free(stopped.stderr);
        } else |_| {}
    }

    const answered = try run(std.testing.allocator, &.{ "display-message", "-p", "-t", session, "#{socket_path}" });
    defer std.testing.allocator.free(answered.stdout);
    defer std.testing.allocator.free(answered.stderr);
    const reached = std.mem.trim(u8, answered.stdout, " \t\r\n");
    reached_own = std.mem.eql(u8, reached, socket);
    try std.testing.expectEqualStrings(socket, reached);
}
