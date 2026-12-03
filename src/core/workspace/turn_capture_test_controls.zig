const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

const max_hold_ms = 60_000;

pub fn holdStartCapture() void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const held = io_mod.getenvAbsolutePath("FX_TEST_WORKSPACE_CAPTURE_START_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_WORKSPACE_CAPTURE_START_RELEASE") orelse return;
    hold_marker.write(held, "start_capture held") catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}
