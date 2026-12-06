const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

pub const Scan = *const fn () usize;

const supported = !builtin.single_threaded and builtin.target.os.tag != .wasi and builtin.target.os.tag != .freestanding;

const retry_ms: u64 = 5;

var wake_write: std.atomic.Value(std.posix.fd_t) = .init(-1);
var wakes_in_flight: std.atomic.Value(u32) = .init(0);
var stop_asked: std.atomic.Value(bool) = .init(false);
var scans_started: std.atomic.Value(u64) = .init(0);
var scans_done: std.atomic.Value(u64) = .init(0);
var missing: std.atomic.Value(usize) = .init(0);

var start_mutex: std.Io.Mutex = .init;
var marker: ?std.Io.Future(void) = null;
var holders: u32 = 0;

pub fn start(scan: Scan) bool {
    if (comptime !supported) return false;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    if (marker != null) return true;
    const pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |err| {
        debug_trace.logf("session", "event=cancel_marker_unavailable err={s}", .{@errorName(err)});
        return false;
    };
    setNonBlocking(pipe[1]) catch {
        debug_trace.logf("session", "event=cancel_marker_unavailable err=FileControlFailed", .{});
        _ = std.c.close(pipe[0]);
        _ = std.c.close(pipe[1]);
        return false;
    };
    stop_asked.store(false, .seq_cst);
    marker = io.concurrent(markerMain, .{ pipe[0], scan }) catch |err| {
        debug_trace.logf("session", "event=cancel_marker_unavailable err={s}", .{@errorName(err)});
        _ = std.c.close(pipe[0]);
        _ = std.c.close(pipe[1]);
        return false;
    };
    if (builtin.is_test) _ = pipe_ends_open.fetchAdd(2, .seq_cst);
    wake_write.store(pipe[1], .release);
    return true;
}

fn closePipeEnd(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
    if (builtin.is_test) _ = pipe_ends_open.fetchSub(1, .seq_cst);
}

pub fn hold() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    holders += 1;
}

pub fn release() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    std.debug.assert(holders > 0);
    holders -= 1;
    if (holders == 0) stopLocked(io);
}

fn stopLocked(io: std.Io) void {
    var running = marker orelse return;
    stop_asked.store(true, .seq_cst);
    const fd = wake_write.swap(-1, .seq_cst);
    while (wakes_in_flight.load(.seq_cst) != 0) std.Thread.yield() catch {};
    if (fd >= 0) closePipeEnd(fd);
    running.await(io);
    marker = null;
}

pub fn wake() void {
    if (comptime !supported) return;
    _ = wakes_in_flight.fetchAdd(1, .seq_cst);
    defer _ = wakes_in_flight.fetchSub(1, .seq_cst);
    const fd = wake_write.load(.seq_cst);
    if (fd < 0) return;
    const byte = [1]u8{1};
    _ = std.c.write(fd, &byte, 1);
}

pub fn waitMarked(scan: Scan, deadline_ms: i64) bool {
    if (comptime !supported) return scan() == 0;
    if (wake_write.load(.acquire) < 0) return scan() == 0;
    while (true) {
        const wanted = scans_started.load(.seq_cst) + 1;
        wake();
        while (scans_done.load(.seq_cst) < wanted) {
            if (io_mod.awakeMilliTimestamp() >= deadline_ms) return false;
            sleepMs(1);
        }
        if (missing.load(.seq_cst) == 0) return true;
        if (io_mod.awakeMilliTimestamp() >= deadline_ms) return false;
    }
}

fn setNonBlocking(fd: std.posix.fd_t) error{FileControlFailed}!void {
    const posix = std.posix;
    const flags = while (true) {
        const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK");
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags | nonblock))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.FileControlFailed,
    };
}

fn markerMain(wake_read: std.posix.fd_t, scan: Scan) void {
    if (builtin.is_test) _ = markers_running.fetchAdd(1, .seq_cst);
    defer if (builtin.is_test) {
        _ = markers_running.fetchSub(1, .seq_cst);
    };
    defer closePipeEnd(wake_read);
    var buffer: [64]u8 = undefined;
    while (!stop_asked.load(.seq_cst)) {
        const read = std.c.read(wake_read, &buffer, buffer.len);
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        if (read <= 0) return;
        while (!stop_asked.load(.seq_cst)) {
            _ = scans_started.fetchAdd(1, .seq_cst);
            const left = scan();
            missing.store(left, .seq_cst);
            _ = scans_done.fetchAdd(1, .seq_cst);
            if (left == 0) break;
            waitRetry(wake_read);
        }
    }
}

fn waitRetry(wake_read: std.posix.fd_t) void {
    var fds = [_]std.posix.pollfd{.{ .fd = wake_read, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = std.posix.poll(&fds, @intCast(retry_ms)) catch {};
}

fn sleepMs(ms: u64) void {
    io_mod.getIo().sleep(.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}

pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    stopLocked(io);
    holders = 0;
}

var markers_running: std.atomic.Value(u32) = .init(0);
var pipe_ends_open: std.atomic.Value(u32) = .init(0);

pub fn scansDoneForTest() u64 {
    if (comptime !builtin.is_test) @compileError("scansDoneForTest is test-only");
    return scans_done.load(.seq_cst);
}

pub fn missingForTest() usize {
    if (comptime !builtin.is_test) @compileError("missingForTest is test-only");
    return missing.load(.seq_cst);
}

const TestScan = struct {
    var left: std.atomic.Value(usize) = .init(0);
    var calls: std.atomic.Value(usize) = .init(0);

    fn scan() usize {
        _ = calls.fetchAdd(1, .seq_cst);
        const now = left.load(.seq_cst);
        if (now > 0) left.store(now - 1, .seq_cst);
        return left.load(.seq_cst);
    }
};

test "waitMarked waits for a scan after its call and for every mark" {
    resetForTest();
    defer resetForTest();
    TestScan.left.store(3, .seq_cst);
    TestScan.calls.store(0, .seq_cst);
    try std.testing.expect(start(TestScan.scan));
    try std.testing.expect(waitMarked(TestScan.scan, io_mod.awakeMilliTimestamp() + 10_000));
    try std.testing.expectEqual(@as(usize, 0), TestScan.left.load(.seq_cst));
    try std.testing.expect(TestScan.calls.load(.seq_cst) >= 3);
}

test "a wake never waits, even on a full pipe, so a signal handler may call it" {
    resetForTest();
    defer resetForTest();
    TestScan.left.store(0, .seq_cst);
    try std.testing.expect(start(TestScan.scan));
    const fd = wake_write.load(.seq_cst);
    const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try std.testing.expect(@as(usize, @intCast(rc)) & nonblock != 0);
    for (0..200_000) |_| wake();
}

test "waitMarked without a marker scans on the calling thread" {
    resetForTest();
    TestScan.left.store(1, .seq_cst);
    TestScan.calls.store(0, .seq_cst);
    try std.testing.expect(waitMarked(TestScan.scan, io_mod.awakeMilliTimestamp() + 10_000));
    try std.testing.expectEqual(@as(usize, 1), TestScan.calls.load(.seq_cst));
}

const StuckScan = struct {
    fn scan() usize {
        return 1;
    }
};

test "waitMarked gives up at its deadline when a mark cannot be written" {
    resetForTest();
    defer resetForTest();
    try std.testing.expect(start(StuckScan.scan));
    const began = io_mod.awakeMilliTimestamp();
    try std.testing.expect(!waitMarked(StuckScan.scan, began + 50));
    try std.testing.expect(io_mod.awakeMilliTimestamp() - began < 5_000);
}

test "a stop ends the marker and closes its pipe at once, even while a scan waits to retry" {
    resetForTest();
    defer resetForTest();
    try std.testing.expect(start(StuckScan.scan));
    try std.testing.expectEqual(@as(u32, 2), pipe_ends_open.load(.seq_cst));
    const before = scans_started.load(.seq_cst);
    wake();
    while (scans_started.load(.seq_cst) < before + 2) {
        std.Thread.yield() catch {};
    }
    resetForTest();
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), pipe_ends_open.load(.seq_cst));
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), wake_write.load(.seq_cst));
    wake();
}

test "the end of the last session that watches a cancel stops the marker, and an earlier end does not" {
    resetForTest();
    defer resetForTest();
    hold();
    hold();
    TestScan.left.store(0, .seq_cst);
    try std.testing.expect(start(TestScan.scan));
    const write_end = wake_write.load(.seq_cst);
    release();
    try std.testing.expectEqual(write_end, wake_write.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 2), pipe_ends_open.load(.seq_cst));
    release();
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), wake_write.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), pipe_ends_open.load(.seq_cst));
    hold();
    defer release();
    try std.testing.expect(start(TestScan.scan));
    try std.testing.expect(wake_write.load(.seq_cst) >= 0);
}
