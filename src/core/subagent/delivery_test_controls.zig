const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const end_test_controls = @import("end_test_controls.zig");
const hold_marker = @import("../shared/hold_marker.zig");

const Hold = struct { n: u32, deadline_ms: i64 };
var active: ?Hold = null;
var holds: u32 = 0;

pub var test_defer: if (builtin.is_test) ?*const fn (child_id: []const u8) bool else void = if (builtin.is_test) null else {};

pub fn deferred(child_id: []const u8) bool {
    if (comptime build_options.libfx) return false;
    if (builtin.is_test) {
        const hook = test_defer orelse return false;
        return hook(child_id);
    }
    const files = end_test_controls.holdFiles("FX_TEST_REPORT_DELIVERY_HELD", "FX_TEST_REPORT_DELIVERY_RELEASE") orelse return false;
    return deferOnFiles(files, child_id);
}

fn deferOnFiles(files: end_test_controls.HoldFiles, child_id: []const u8) bool {
    const hold = active orelse begin: {
        const started: Hold = .{ .n = holds + 1, .deadline_ms = io_mod.milliTimestamp() + end_test_controls.max_hold_ms };
        writeHeldMarker(files, started.n, child_id) catch return false;
        holds = started.n;
        active = started;
        break :begin started;
    };
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own_release = std.mem.print(&own_buf, "{s}.{d}", .{ files.release, hold.n }) catch return false;
    const released = end_test_controls.pathExists(files.release) or end_test_controls.pathExists(own_release);
    if (!released and io_mod.milliTimestamp() < hold.deadline_ms) return true;
    active = null;
    return false;
}

fn writeHeldMarker(files: end_test_controls.HoldFiles, n: u32, child_id: []const u8) !void {
    var marker_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const marker = try std.mem.print(&marker_buf, "{s}.{d}", .{ files.held, n });
    var contents_buf: [256]u8 = undefined;
    const contents = try std.mem.print(&contents_buf, "report_delivery child={s}", .{child_id});
    try hold_marker.write(marker, contents);
}
