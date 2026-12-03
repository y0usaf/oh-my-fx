const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

const max_hold_ms = 60_000;

var open_holds = std.atomic.Value(u32).init(0);
var finalize_holds = std.atomic.Value(u32).init(0);

pub fn holdOpen(cancel: *const std.atomic.Value(bool)) void {
    hold("FX_TEST_SESSION_OPEN_HELD", "FX_TEST_SESSION_OPEN_RELEASE", &open_holds, "session_open held", cancel);
}

pub fn holdFinalize() void {
    hold("FX_TEST_SESSION_FINALIZE_HELD", "FX_TEST_SESSION_FINALIZE_RELEASE", &finalize_holds, "session_finalize held", null);
}

fn hold(
    comptime held_env: []const u8,
    comptime release_env: []const u8,
    count: *std.atomic.Value(u32),
    marker_text: []const u8,
    cancel: ?*const std.atomic.Value(bool),
) void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const held = io_mod.getenvAbsolutePath(held_env) orelse return;
    const release = io_mod.getenvAbsolutePath(release_env) orelse return;
    const n = count.fetchAdd(1, .seq_cst) + 1;
    var marker_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const marker = std.mem.print(&marker_buf, "{s}.{d}", .{ held, n }) catch return;
    var own_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const own_release = std.mem.print(&own_buf, "{s}.{d}", .{ release, n }) catch return;
    hold_marker.write(marker, marker_text) catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(release) and !pathExists(own_release) and
        !(if (cancel) |flag| flag.load(.acquire) else false) and io_mod.milliTimestamp() < deadline)
    {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}
