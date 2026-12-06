const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const hold_marker = @import("../shared/hold_marker.zig");

const max_hold_ms = 60_000;

pub var test_hold: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

pub fn holdTimedYield() void {
    if (builtin.is_test) {
        if (test_hold) |hold| hold();
        return;
    }
    if (comptime build_options.libfx) return;
    const held = io_mod.getenvAbsolutePath("FX_TEST_SHELL_YIELD_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_SHELL_YIELD_RELEASE") orelse return;
    hold_marker.write(held, "timed_yield held") catch return;
    const deadline = io_mod.milliTimestamp() + max_hold_ms;
    while (!pathExists(release) and io_mod.milliTimestamp() < deadline) {
        io_mod.sleep(std.time.ns_per_ms);
    }
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

test "a test build holds a run's timed yield only through its hook" {
    try std.testing.expect(test_hold == null);
    holdTimedYield();
}
