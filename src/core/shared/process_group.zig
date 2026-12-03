const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

pub const Options = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    stdout_limit: std.Io.Limit = .unlimited,
    stderr_limit: std.Io.Limit = .unlimited,
    timeout: std.Io.Timeout = .none,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options) std.process.RunError!std.process.RunResult {
    const deadline = options.timeout.toDeadline(io);
    try enter(io);
    defer leave(io);

    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pid = child.id.?;
    const slot = list(pid);
    var reaped = false;
    defer if (!reaped) {
        killGroup(pid);
        unlist(slot);
        child.kill(io);
    };
    if (stopBegun()) killGroup(pid);
    if (builtin.is_test) if (test_after_listing) |hook| hook(pid);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(64, deadline)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    reaped = true;
    unlist(slot);
    killGroup(pid);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

pub fn killLive() void {
    for (&listed) |*entry| {
        const pid = entry.load(.seq_cst);
        if (pid > 0) killGroup(pid);
    }
}

pub fn stopAll() void {
    stopping.store(true, .seq_cst);
    killLive();
    var waited_ms: u32 = 0;
    while (in_flight.load(.seq_cst) != 0 and waited_ms < stop_wait_ms) : (waited_ms += stop_poll_ms) {
        const pause: std.c.timespec = .{ .sec = 0, .nsec = stop_poll_ms * std.time.ns_per_ms };
        _ = std.c.nanosleep(&pause, null);
        killLive();
    }
}

pub fn resetStopForTest() void {
    if (comptime !builtin.is_test) @compileError("resetStopForTest is test-only");
    stopping.store(false, .seq_cst);
}

const stop_wait_ms = 500;
const stop_poll_ms = 5;

const ending_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
const SigInt = @typeInfo(std.posix.SIG).@"enum".tag_type;

var listed: [max_listed]std.atomic.Value(std.posix.pid_t) = @splat(.init(0));
const max_listed = 64;
var in_flight: std.atomic.Value(u32) = .init(0);
var pending: std.atomic.Value(SigInt) = .init(0);
var stopping: std.atomic.Value(bool) = .init(false);
var forward_mutex: std.Io.Mutex = .init;
var taken: [ending_signals.len]bool = @splat(false);
var exit_hook_set = false;

var test_after_listing: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};

const forward_handler: ?std.posix.Sigaction.handler_fn = forwardSignal;

fn actionOf(handler: ?std.posix.Sigaction.handler_fn) std.posix.Sigaction {
    return .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
}

fn stopBegun() bool {
    return stopping.load(.seq_cst) or pending.load(.seq_cst) != 0;
}

fn enter(io: std.Io) error{Canceled}!void {
    forward_mutex.lockUncancelable(io);
    defer forward_mutex.unlock(io);
    if (stopBegun()) return error.Canceled;
    if (in_flight.load(.seq_cst) == 0) {
        for (ending_signals, &taken) |sig, *took| {
            var current: std.posix.Sigaction = undefined;
            std.posix.sigaction(sig, null, &current);
            took.* = current.handler.handler == std.posix.SIG.DFL;
            const forward = actionOf(forward_handler);
            if (took.*) std.posix.sigaction(sig, &forward, null);
        }
    }
    if (!exit_hook_set) {
        exit_hook_set = true;
        if (atexit(stopAllAtExit) != 0) debug_trace.logf("process_group", "the exit hook could not be set; a run still in flight at exit keeps its group", .{});
    }
    _ = in_flight.fetchAdd(1, .seq_cst);
}

fn leave(io: std.Io) void {
    forward_mutex.lockUncancelable(io);
    defer forward_mutex.unlock(io);
    if (in_flight.fetchSub(1, .seq_cst) != 1) return;
    for (ending_signals, &taken) |sig, *took| {
        if (!took.*) continue;
        took.* = false;
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        const default = actionOf(std.posix.SIG.DFL);
        if (current.handler.handler == forward_handler) std.posix.sigaction(sig, &default, null);
    }
    const sig = pending.load(.seq_cst);
    if (sig != 0) endBySignal(@fromBackingInt(sig));
}

fn forwardSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = pending.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
    killLive();
    if (in_flight.load(.seq_cst) == 0) endBySignal(@fromBackingInt(pending.load(.seq_cst)));
}

fn endBySignal(sig: std.posix.SIG) noreturn {
    const default = actionOf(std.posix.SIG.DFL);
    std.posix.sigaction(sig, &default, null);
    var unblock = std.posix.sigemptyset();
    std.posix.sigaddset(&unblock, sig);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, null);
    _ = std.c.raise(sig);
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
}

fn stopAllAtExit() callconv(.c) void {
    stopAll();
}

extern "c" fn atexit(function: *const fn () callconv(.c) void) c_int;

fn killGroup(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch {};
}

fn list(pid: std.posix.pid_t) ?usize {
    for (&listed, 0..) |*entry, index| {
        if (entry.cmpxchgStrong(0, pid, .seq_cst, .seq_cst) == null) return index;
    }
    debug_trace.logf("process_group", "child {d}: no free entry; an ending signal does not reach its group", .{pid});
    return null;
}

fn unlist(slot: ?usize) void {
    const index = slot orelse return;
    listed[index].store(0, .seq_cst);
}

fn isListed(pid: std.posix.pid_t) bool {
    for (&listed) |*entry| {
        if (entry.load(.seq_cst) == pid) return true;
    }
    return false;
}

fn groupLives(pid: std.posix.pid_t) bool {
    std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |err| return switch (err) {
        error.ProcessNotFound => false,
        else => true,
    };
    return true;
}

var seen_pid: std.atomic.Value(std.posix.pid_t) = .init(0);
var seen_listed: std.atomic.Value(bool) = .init(false);
var seen_int: ?std.posix.Sigaction.handler_fn = null;
var seen_hup: ?std.posix.Sigaction.handler_fn = null;

fn recordListing(pid: std.posix.pid_t) void {
    seen_listed.store(isListed(pid), .seq_cst);
    var int_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &int_action);
    seen_int = int_action.handler.handler;
    var hup_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &hup_action);
    seen_hup = hup_action.handler.handler;
    seen_pid.store(pid, .seq_cst);
}

test "a run lists its group and takes a default ending signal while it runs, then gives both back" {
    const default = actionOf(std.posix.SIG.DFL);
    var saved_int: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &default, &saved_int);
    defer std.posix.sigaction(.INT, &saved_int, null);
    const ignore_action = actionOf(std.posix.SIG.IGN);
    var saved_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, &ignore_action, &saved_hup);
    defer std.posix.sigaction(.HUP, &saved_hup, null);

    test_after_listing = recordListing;
    defer test_after_listing = null;
    const result = try run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "printf ok" } });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expectEqualStrings("ok", result.stdout);
    try std.testing.expect(seen_listed.load(.seq_cst));
    try std.testing.expect(seen_int == forward_handler);
    try std.testing.expect(seen_hup == std.posix.SIG.IGN);
    try std.testing.expect(!isListed(seen_pid.load(.seq_cst)));
    var int_after: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &int_after);
    try std.testing.expect(int_after.handler.handler == std.posix.SIG.DFL);
    var hup_after: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &hup_after);
    try std.testing.expect(hup_after.handler.handler == std.posix.SIG.IGN);
    try std.testing.expectEqual(@as(u32, 0), in_flight.load(.seq_cst));
}

test "stopAll kills a listed group, waits for its run to leave, and keeps later runs from starting" {
    const Stopper = struct {
        fn run(abort: *std.atomic.Value(bool)) void {
            while (seen_pid.load(.seq_cst) == 0) {
                if (abort.load(.seq_cst)) return;
                std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch return;
            }
            stopAll();
        }
    };
    seen_pid.store(0, .seq_cst);
    test_after_listing = recordListing;
    defer test_after_listing = null;
    defer stopping.store(false, .seq_cst);

    var abort: std.atomic.Value(bool) = .init(false);
    const started = io_mod.milliTimestamp();
    const result = result: {
        const thread = try std.Thread.spawn(.{}, Stopper.run, .{&abort});
        defer thread.join();
        errdefer abort.store(true, .seq_cst);
        break :result try run(std.testing.allocator, std.testing.io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 30 & sleep 30" },
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } },
        });
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);

    try std.testing.expect(io_mod.milliTimestamp() - started < 5_000);
    try std.testing.expect(result.term == .signal);
    const target_pgid = seen_pid.load(.seq_cst);
    const settle_max_polls = 600;
    const settle_poll_ms = 5;
    var left = true;
    for (0..settle_max_polls) |_| {
        if (!groupLives(target_pgid)) {
            left = false;
            break;
        }
        io_mod.sleep(settle_poll_ms * std.time.ns_per_ms);
    }
    try std.testing.expect(!left);
    try std.testing.expectEqual(@as(u32, 0), in_flight.load(.seq_cst));
    try std.testing.expectError(error.Canceled, run(std.testing.allocator, std.testing.io, .{ .argv = &.{"/bin/true"} }));
}

test "the time limit counts from the start of the run, not again after each read" {
    const started = io_mod.milliTimestamp();
    const outcome = run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "while :; do printf .; sleep 0.1; done" },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } },
    });
    try std.testing.expectError(error.Timeout, outcome);
    try std.testing.expect(io_mod.milliTimestamp() - started < 3_000);
}
