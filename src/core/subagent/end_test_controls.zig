const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

pub const max_hold_ms = 60_000;

var holds = std.atomic.Value(u32).init(0);

pub var test_hold: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

pub fn armed() bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) return test_hold != null;
    return holdFiles("FX_TEST_SUBAGENT_END_HELD", "FX_TEST_SUBAGENT_END_RELEASE") != null;
}

pub fn holdStoppedEnd(child_id: []const u8, by: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold) |hold| hold(child_id);
        return;
    }
    const files = holdFiles("FX_TEST_SUBAGENT_END_HELD", "FX_TEST_SUBAGENT_END_RELEASE") orelse return;
    holdOnFiles(&holds, files, "stopped_end child={s} by={s}", .{ child_id, by });
}

var settle_holds = std.atomic.Value(u32).init(0);

pub var test_settle_hold: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

pub fn settleArmed() bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) return test_settle_hold != null;
    return holdFiles("FX_TEST_SUBAGENT_SETTLE_HELD", "FX_TEST_SUBAGENT_SETTLE_RELEASE") != null;
}

pub fn holdBeforeSettle(child_id: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_settle_hold) |hold| hold(child_id);
        return;
    }
    const files = holdFiles("FX_TEST_SUBAGENT_SETTLE_HELD", "FX_TEST_SUBAGENT_SETTLE_RELEASE") orelse return;
    holdOnFiles(&settle_holds, files, "settle child={s}", .{child_id});
}

pub var test_hold_run: if (builtin.is_test) ?*const fn (child_id: []const u8, recorded: bool) void else void = if (builtin.is_test) null else {};

pub fn runArmed() bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) return test_hold_run != null;
    return false;
}

pub fn holdAfterRun(child_id: []const u8, recorded: bool) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold_run) |hold| hold(child_id, recorded);
    }
}

pub var test_hold_stop: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

pub fn holdInStop(child_id: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold_stop) |hold| hold(child_id);
    }
}

pub var test_hold_close_settle: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

pub fn holdBeforeCloseSettle(child_id: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_hold_close_settle) |hold| hold(child_id);
    }
}

pub var test_wait_blocking: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

pub fn noteWaitBlocking() void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_wait_blocking) |note| note();
    }
}

pub var test_in_settle_hold: if (builtin.is_test) ?*const fn (child_id: []const u8) void else void = if (builtin.is_test) null else {};

pub fn inSettleArmed() bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) return test_in_settle_hold != null;
    return false;
}

pub fn holdInSettle(child_id: []const u8) void {
    if (comptime build_options.libfx) return;
    if (builtin.is_test) {
        if (test_in_settle_hold) |hold| hold(child_id);
    }
}

pub const HoldFiles = struct { held: []const u8, release: []const u8 };

pub fn holdFiles(held_var: []const u8, release_var: []const u8) ?HoldFiles {
    return usableHoldFiles(io_mod.getenv(held_var), io_mod.getenv(release_var));
}

fn usableHoldFiles(held: ?[]const u8, release: ?[]const u8) ?HoldFiles {
    return .{
        .held = io_mod.absolutePath(held) orelse return null,
        .release = io_mod.absolutePath(release) orelse return null,
    };
}

fn holdOnFiles(counter: *std.atomic.Value(u32), files: HoldFiles, comptime fmt: []const u8, args: anytype) void {
    const n = counter.fetchAdd(1, .seq_cst) + 1;
    var marker_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const marker = std.mem.print(&marker_buf, "{s}.{d}", .{ files.held, n }) catch return;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own_release = std.mem.print(&own_buf, "{s}.{d}", .{ files.release, n }) catch return;
    var contents_buf: [256]u8 = undefined;
    const contents = std.mem.print(&contents_buf, fmt, args) catch return;
    hold_marker.write(marker, contents) catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(files.release) and !pathExists(own_release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

pub fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

test "a test build holds a stopped work's end only through its hook" {
    try std.testing.expect(!armed());
    holdStoppedEnd("child", "parent");
    try std.testing.expectEqual(@as(u32, 0), holds.load(.seq_cst));
}

test "a test build holds the host before it settles an ended work only through its hook" {
    try std.testing.expect(!settleArmed());
    holdBeforeSettle("child");
    try std.testing.expectEqual(@as(u32, 0), settle_holds.load(.seq_cst));
}

test "a test build holds the host after a turn ends and before it settles the child again only through its hook" {
    try std.testing.expect(!inSettleArmed());
    holdInSettle("child");
}

test "a hold is armed only when both of its paths are absolute" {
    const files = usableHoldFiles("/tmp/held", "/tmp/release").?;
    try std.testing.expectEqualStrings("/tmp/held", files.held);
    try std.testing.expectEqualStrings("/tmp/release", files.release);
    try std.testing.expect(usableHoldFiles(null, "/tmp/release") == null);
    try std.testing.expect(usableHoldFiles("/tmp/held", null) == null);
    try std.testing.expect(usableHoldFiles("held", "/tmp/release") == null);
    try std.testing.expect(usableHoldFiles("/tmp/held", "release") == null);
    try std.testing.expect(usableHoldFiles("./held", "../release") == null);
    try std.testing.expect(usableHoldFiles("", "") == null);
}

test "a test build holds a parent's stop only through its hook" {
    try std.testing.expect(test_hold_stop == null);
    holdInStop("child");
}

test "a test build holds the end of a user's turn before it settles a close only through its hook" {
    try std.testing.expect(test_hold_close_settle == null);
    holdBeforeCloseSettle("child");
}

test "a test build notes a blocking wait only through its hook" {
    try std.testing.expect(test_wait_blocking == null);
    noteWaitBlocking();

    const Notes = struct {
        var count: usize = 0;
        fn note() void {
            count += 1;
        }
    };
    Notes.count = 0;
    test_wait_blocking = Notes.note;
    defer test_wait_blocking = null;
    noteWaitBlocking();
    try std.testing.expectEqual(@as(usize, 1), Notes.count);
}
