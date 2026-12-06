const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");

var closing: std.atomic.Value(bool) = .init(false);
var marking: std.atomic.Value(bool) = .init(false);
var processes_stopped: std.atomic.Value(bool) = .init(false);

threadlocal var runs_close = false;

const hold_poll_ms: u64 = 50;
var held_for_test: std.atomic.Value(u32) = .init(0);

pub fn enterClose() void {
    runs_close = true;
}

pub fn close() void {
    closing.store(true, .seq_cst);
}

pub fn isClosing() bool {
    return closing.load(.seq_cst);
}

pub fn runsClose() bool {
    return runs_close;
}

pub fn beginMarks() void {
    marking.store(true, .seq_cst);
}

pub fn marksBegan() bool {
    return marking.load(.seq_cst);
}

pub fn stopProcesses() void {
    processes_stopped.store(true, .seq_cst);
}

pub fn holdToolEnd() void {
    if (processes_stopped.load(.seq_cst)) holdWhileClosing("tool_end");
}

pub fn holdWhileClosing(what: []const u8) void {
    if (!closing.load(.seq_cst)) return;
    std.debug.assert(!runs_close);
    debug_trace.logf("app", "event=close_hold step={s}", .{what});
    if (builtin.is_test) _ = held_for_test.fetchAdd(1, .seq_cst);
    while (closing.load(.seq_cst)) io_mod.sleep(hold_poll_ms * std.time.ns_per_ms);
}

pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    runs_close = false;
    closing.store(false, .seq_cst);
    marking.store(false, .seq_cst);
    processes_stopped.store(false, .seq_cst);
    held_for_test.store(0, .seq_cst);
}

pub fn heldForTest() u32 {
    if (comptime !builtin.is_test) @compileError("heldForTest is test-only");
    return held_for_test.load(.seq_cst);
}

test "a hold waits only while the latch is set" {
    resetForTest();
    defer resetForTest();
    holdWhileClosing("test");
    try std.testing.expectEqual(@as(u32, 0), heldForTest());

    const Closer = struct {
        fn run() void {
            close();
        }
    };
    const closer = try std.Thread.spawn(.{}, Closer.run, .{});
    closer.join();
    const Holder = struct {
        returned: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            holdWhileClosing("test");
            self.returned.store(true, .seq_cst);
        }
    };
    var holder = Holder{};
    const thread = try std.Thread.spawn(.{}, Holder.run, .{&holder});
    while (heldForTest() == 0) {
        std.Thread.yield() catch {};
    }
    const returned_while_closing = holder.returned.load(.seq_cst);
    resetForTest();
    thread.join();
    try std.testing.expect(!returned_while_closing);
    try std.testing.expect(holder.returned.load(.seq_cst));
}
