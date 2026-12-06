const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

const max_hold_ms = 60_000;

var holds = std.atomic.Value(u32).init(0);

pub var test_hold: if (builtin.is_test) ?*const fn (count: usize) void else void = if (builtin.is_test) null else {};

pub var test_write_sink: if (builtin.is_test) ?*const fn (events_ptr: ?*const anyopaque, len: usize) void else void = if (builtin.is_test) null else {};

pub fn recordWriteBatch(events: anytype) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_write_sink) |sink| sink(if (events.len > 0) @ptrCast(events.ptr) else null, events.len);
    }
}

pub fn holdDueRecords(count: usize) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold) |hold| hold(count);
        return;
    }
    const held = io_mod.getenvAbsolutePath("FX_TEST_SESSION_WRITE_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_SESSION_WRITE_RELEASE") orelse return;
    const n = holds.fetchAdd(1, .seq_cst) + 1;
    var marker_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const marker = std.mem.print(&marker_buf, "{s}.{d}", .{ held, n }) catch return;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own_release = std.mem.print(&own_buf, "{s}.{d}", .{ release, n }) catch return;
    var count_buf: [32]u8 = undefined;
    const contents = std.mem.print(&count_buf, "records_due count={d}", .{count}) catch return;
    hold_marker.write(marker, contents) catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(release) and !pathExists(own_release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

pub fn noteCancelMarkSynced() void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const path = io_mod.getenvAbsolutePath("FX_TEST_CANCEL_MARK_SYNCED") orelse return;
    hold_marker.write(path, "cancel_mark_synced") catch {};
}

pub fn cancelMarkDeferred() bool {
    if (comptime build_options.libfx or builtin.is_test) return false;
    const value = io_mod.getenv("FX_TEST_CANCEL_MARK_DEFERRED") orelse return false;
    return std.mem.eql(u8, value, "1");
}

pub fn toolCallsWriteFails() bool {
    if (comptime build_options.libfx or builtin.is_test) return false;
    const value = io_mod.getenv("FX_TEST_SESSION_TOOL_CALLS_FAIL") orelse return false;
    return std.mem.eql(u8, value, "1");
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

test "a test build holds only through its hook" {
    holdDueRecords(3);
    try std.testing.expectEqual(@as(u32, 0), holds.load(.seq_cst));
}
