const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const end_test_controls = @import("end_test_controls.zig");
const hold_marker = @import("../shared/hold_marker.zig");

pub const default_wait_limit_ms: u64 = 10_000;

var holds = std.atomic.Value(u32).init(0);
var failed_starts = std.atomic.Value(u32).init(0);

pub var test_hold: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

pub var test_wait_limit_ms: if (builtin.is_test) ?u64 else void = if (builtin.is_test) null else {};

pub var test_fail_spawn: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

pub fn spawnFails() bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) return test_fail_spawn;
    const raw = io_mod.getenv("FX_TEST_SUBAGENT_START_FAIL") orelse return false;
    const limit = std.fmt.parseInt(u32, raw, 10) catch return false;
    return failed_starts.fetchAdd(1, .seq_cst) < limit;
}

pub var test_fail_next_work: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

pub fn nextWorkFails() bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) return test_fail_next_work;
    return false;
}

pub var test_fail_leftover_at: if (builtin.is_test) ?usize else void = if (builtin.is_test) null else {};

pub fn leftoverInsertFails(index: usize) bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) return if (test_fail_leftover_at) |at| at == index else false;
    return false;
}

pub var test_failed_start_ended: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

pub fn failedStartEnded(child_id: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_failed_start_ended) |hook| hook(child_id);
    }
}

pub fn armed() bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) return test_hold != null;
    return end_test_controls.holdFiles("FX_TEST_SUBAGENT_START_HELD", "FX_TEST_SUBAGENT_START_RELEASE") != null;
}

pub fn holdStart(child_id: []const u8, cancel: *const std.atomic.Value(bool)) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold) |hold| hold(child_id);
        return;
    }
    const files = end_test_controls.holdFiles("FX_TEST_SUBAGENT_START_HELD", "FX_TEST_SUBAGENT_START_RELEASE") orelse return;
    const n = holds.fetchAdd(1, .seq_cst) + 1;
    var marker_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const marker = std.mem.print(&marker_buf, "{s}.{d}", .{ files.held, n }) catch return;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own_release = std.mem.print(&own_buf, "{s}.{d}", .{ files.release, n }) catch return;
    var contents_buf: [256]u8 = undefined;
    const contents = std.mem.print(&contents_buf, "start child={s}", .{child_id}) catch return;
    hold_marker.write(marker, contents) catch return;
    const deadline = io_mod.milliTimestamp() + end_test_controls.max_hold_ms;
    while (!cancel.load(.seq_cst) and !end_test_controls.pathExists(files.release) and !end_test_controls.pathExists(own_release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

pub var test_start_wait_begins: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

pub fn startWaitBegins(child_id: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_start_wait_begins) |hook| hook(child_id);
    }
}

pub fn waitLimitMs() u64 {
    if (comptime build_options.libfx) return default_wait_limit_ms;
    if (builtin.is_test) return test_wait_limit_ms orelse default_wait_limit_ms;
    const raw = io_mod.getenv("FX_TEST_SUBAGENT_START_WAIT_MS") orelse return default_wait_limit_ms;
    return std.fmt.parseInt(u64, raw, 10) catch default_wait_limit_ms;
}

test "a test build holds a work's start and sets the wait limit only through its hooks" {
    try std.testing.expect(!armed());
    var cancel = std.atomic.Value(bool).init(false);
    holdStart("child", &cancel);
    try std.testing.expectEqual(@as(u32, 0), holds.load(.seq_cst));
    try std.testing.expectEqual(default_wait_limit_ms, waitLimitMs());
    test_wait_limit_ms = 25;
    defer test_wait_limit_ms = null;
    try std.testing.expectEqual(@as(u64, 25), waitLimitMs());
    try std.testing.expect(test_failed_start_ended == null);
    failedStartEnded("child");
    try std.testing.expect(!spawnFails());
    test_fail_spawn = true;
    defer test_fail_spawn = false;
    try std.testing.expect(spawnFails());
}

test "a test build fails the save of a waiting message's work only through its hook" {
    try std.testing.expect(!nextWorkFails());
    test_fail_next_work = true;
    defer test_fail_next_work = false;
    try std.testing.expect(nextWorkFails());
}

test "a test build fails the queueing of a leftover message only through its hook" {
    try std.testing.expect(!leftoverInsertFails(0));
    test_fail_leftover_at = 1;
    defer test_fail_leftover_at = null;
    try std.testing.expect(!leftoverInsertFails(0));
    try std.testing.expect(leftoverInsertFails(1));
}
