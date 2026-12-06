const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const request_recovery = @import("request_recovery.zig");
const session_adapter = @import("../../session/session_adapter.zig");
const process_group = @import("../../shared/process_group.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const hold_marker = @import("../../shared/hold_marker.zig");
const test_markers = @import("../../shared/test_markers.zig");
const close_latch = @import("../../shared/close_latch.zig");

pub const signal_exit_base = 128;

pub const Finish = std.posix.Sigaction.handler_fn;

var end_claim: std.atomic.Value(i32) = .init(open);
const open: i32 = 0;
const exit_claimed: i32 = -1;
const input_closed: i32 = std.math.maxInt(i32);

var wake_write: std.atomic.Value(std.posix.fd_t) = .init(-1);
var host_finish: std.atomic.Value(?Finish) = .init(null);

var started = false;

const hold_poll_ms: u64 = 50;
var held_claims_for_test: std.atomic.Value(u32) = .init(0);

pub fn handler(sig: std.posix.SIG) callconv(.c) void {
    const claimed = end_claim.cmpxchgStrong(open, @intCast(@backingInt(sig)), .seq_cst, .seq_cst) orelse {
        const byte = [1]u8{1};
        _ = std.c.write(wake_write.load(.acquire), &byte, 1);
        return;
    };
    if (claimed == exit_claimed) {
        if (host_finish.load(.acquire)) |finish| finish(sig);
    }
}

pub fn closeTaken() bool {
    return end_claim.load(.seq_cst) > open;
}

pub fn claimExit() void {
    claimOrHold(exit_claimed);
}

pub fn claimClose(sig: ?std.posix.SIG) void {
    claimOrHold(if (sig) |taken| @intCast(@backingInt(taken)) else input_closed);
}

fn claimOrHold(claim: i32) void {
    const claimed = end_claim.cmpxchgStrong(open, claim, .seq_cst, .seq_cst) orelse return;
    if (claimed == exit_claimed) return;
    if (builtin.is_test) _ = held_claims_for_test.fetchAdd(1, .seq_cst);
    debug_trace.logf("app", "event=close_claim_held claim={d} taken={d}", .{ claim, claimed });
    while (end_claim.load(.seq_cst) > open) io_mod.sleep(hold_poll_ms * std.time.ns_per_ms);
}

pub fn saveAndStop() usize {
    close_latch.enterClose();
    const saved = request_recovery.RequestRecovery.closeActive();
    close_latch.beginMarks();
    const marked = session_adapter.closeOpenTurns();
    debug_trace.logf("app", "event=closing_turns_marked turns_marked={d}", .{marked});
    stopEveryProcess();
    return saved;
}

fn stopEveryProcess() void {
    close_latch.stopProcesses();
    const left = process_group.stopEvery(process_group.stop_every_wait_ms, .{});
    if (left != 0) debug_trace.logf("app", "event=close_children_left count={d} reason=stop_wait_ended", .{left});
}

pub fn start(finish: Finish) bool {
    if (started) return true;
    const wake = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return false;
    const thread = std.Thread.spawn(.{}, closerMain, .{ wake[0], finish }) catch |err| {
        debug_trace.logf("app", "closer unavailable err={s}", .{@errorName(err)});
        _ = std.c.close(wake[0]);
        _ = std.c.close(wake[1]);
        return false;
    };
    thread.detach();
    host_finish.store(finish, .release);
    wake_write.store(wake[1], .release);
    started = true;
    return true;
}

const all_close_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };

pub const Installed = struct {
    old: [all_close_signals.len]?std.posix.Sigaction = @splat(null),

    pub fn restore(self: *Installed) void {
        for (all_close_signals, &self.old) |sig, *old| {
            const action = old.* orelse continue;
            std.posix.sigaction(sig, &action, null);
            old.* = null;
        }
    }
};

pub fn installAll(finish: Finish) Installed {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = if (start(finish)) handler else finish },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var installed: Installed = .{};
    for (all_close_signals, &installed.old) |sig, *old| {
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        if (current.handler.handler == std.posix.SIG.IGN) continue;
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, &action, &previous);
        old.* = previous;
    }
    return installed;
}

fn closerMain(wake_read: std.posix.fd_t, finish: Finish) void {
    defer _ = std.c.close(wake_read);
    var byte: [1]u8 = undefined;
    while (true) {
        const read = std.c.read(wake_read, &byte, 1);
        if (read == 1) break;
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        return;
    }
    const sig_number = end_claim.load(.seq_cst);
    const sig: std.posix.SIG = @fromBackingInt(@intCast(sig_number));
    const saved = saveAndStop();
    debug_trace.logf("app", "event=closing signal={d} records_saved={d}", .{ sig_number, saved });
    holdBeforeFinish();
    finish(sig);
    if (!builtin.is_test) std.c._exit(signal_exit_base + sig_number);
}

fn holdBeforeFinish() void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const held = io_mod.getenvAbsolutePath("FX_TEST_CLOSER_FINISH_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_CLOSER_FINISH_RELEASE") orelse return;
    hold_marker.write(held, "closer_finish_held") catch return;
    const deadline = io_mod.milliTimestamp() + 60 * std.time.ms_per_s;
    while (!test_markers.pathExists(release) and io_mod.milliTimestamp() < deadline) io_mod.sleep(std.time.ns_per_ms);
}

pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const write_end = wake_write.swap(-1, .seq_cst);
    if (write_end >= 0) _ = std.c.close(write_end);
    host_finish.store(null, .seq_cst);
    started = false;
    end_claim.store(open, .seq_cst);
    held_claims_for_test.store(0, .seq_cst);
}

pub fn heldClaimsForTest() u32 {
    if (comptime !builtin.is_test) @compileError("heldClaimsForTest is test-only");
    return held_claims_for_test.load(.seq_cst);
}

const TestFinish = struct {
    var signal: std.atomic.Value(i32) = .init(0);
    var calls: std.atomic.Value(u32) = .init(0);

    fn finish(sig: std.posix.SIG) callconv(.c) void {
        signal.store(@intCast(@backingInt(sig)), .seq_cst);
        _ = calls.fetchAdd(1, .seq_cst);
    }

    fn waitForSignal() i32 {
        while (signal.load(.seq_cst) == 0) std.Thread.yield() catch {};
        return signal.load(.seq_cst);
    }
};

fn resetAll() void {
    resetForTest();
    request_recovery.RequestRecovery.resetClosingForTest();
    process_group.resetStopForTest();
    TestFinish.signal.store(0, .seq_cst);
    TestFinish.calls.store(0, .seq_cst);
}

test "a close signal on a thread that never synchronized with the start reaches the host's finish" {
    resetAll();
    defer resetAll();
    const Signaller = struct {
        fn run() void {
            while (wake_write.load(.monotonic) < 0) std.atomic.spinLoopHint();
            handler(.TERM);
        }
    };
    const signaller = try std.Thread.spawn(.{}, Signaller.run, .{});
    try std.testing.expect(start(TestFinish.finish));
    signaller.join();
    try std.testing.expectEqual(@as(i32, @backingInt(std.posix.SIG.TERM)), TestFinish.waitForSignal());
}

const Claimer = struct {
    const Claim = enum { exit, hang_up, end_of_input };

    claim: Claim,
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *Claimer) void {
        switch (self.claim) {
            .exit => claimExit(),
            .hang_up => claimClose(.HUP),
            .end_of_input => claimClose(null),
        }
        self.returned.store(true, .seq_cst);
    }

    fn holds(self: *Claimer) bool {
        while (heldClaimsForTest() == 0 and !self.returned.load(.seq_cst)) {
            std.Thread.yield() catch {};
        }
        return heldClaimsForTest() == 1 and !self.returned.load(.seq_cst);
    }
};

test "claimExit and claimClose hold once a close signal was taken, before the closer's save began" {
    for ([_]Claimer.Claim{ .exit, .hang_up, .end_of_input }) |claim| {
        resetAll();
        defer resetAll();
        handler(.HUP);
        var claimer = Claimer{ .claim = claim };
        const thread = try std.Thread.spawn(.{}, Claimer.run, .{&claimer});
        const held = claimer.holds();
        resetForTest();
        thread.join();
        try std.testing.expect(held);
    }
}

test "a close signal after the host claimed its exit ends fx by that signal at once" {
    resetAll();
    defer resetAll();
    try std.testing.expect(start(TestFinish.finish));
    claimExit();
    handler(.TERM);
    try std.testing.expectEqual(@as(i32, @backingInt(std.posix.SIG.TERM)), TestFinish.signal.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), TestFinish.calls.load(.seq_cst));
}

fn testFinish(_: std.posix.SIG) callconv(.c) void {}

test "installAll hands the closer each close signal, leaves one that starts ignored, and restore gives each back" {
    const at_default: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    const ignored: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    const starts = [_]std.posix.Sigaction{ at_default, ignored, at_default };
    var saved: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, starts, &saved) |sig, start_action, *old| std.posix.sigaction(sig, &start_action, old);
    defer for (all_close_signals, &saved) |sig, *old| std.posix.sigaction(sig, old, null);
    defer resetForTest();

    var installed = installAll(testFinish);
    var during: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, &during) |sig, *now| std.posix.sigaction(sig, null, now);
    installed.restore();
    var after: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, &after) |sig, *now| std.posix.sigaction(sig, null, now);

    try std.testing.expect(during[0].handler.handler == handler);
    try std.testing.expect(during[1].handler.handler == std.posix.SIG.IGN);
    try std.testing.expect(during[2].handler.handler == handler);
    for (after, starts) |now, start_action| try std.testing.expect(now.handler.handler == start_action.handler.handler);
}

test "a close signal after a close that fx started itself changes nothing" {
    for ([_]?std.posix.SIG{ null, .HUP }) |close| {
        resetAll();
        defer resetAll();
        try std.testing.expect(start(TestFinish.finish));
        claimClose(close);
        handler(.TERM);
        try std.testing.expectEqual(@as(u32, 0), TestFinish.calls.load(.seq_cst));
        try std.testing.expectEqual(@as(u32, 0), heldClaimsForTest());
    }
}
