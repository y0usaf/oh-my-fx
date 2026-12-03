const std = @import("std");
const io_mod = @import("../shared/io.zig");

const default_idle_ms: u32 = 600_000;

pub fn idleMs() u32 {
    return parseIdleMs(io_mod.getenv("FX_TEST_MCP_IDLE_MS"));
}

fn parseIdleMs(text: ?[]const u8) u32 {
    const value = text orelse return default_idle_ms;
    const ms = std.fmt.parseInt(u32, value, 10) catch return default_idle_ms;
    return if (ms > 0) ms else default_idle_ms;
}

test "the idle limit is ten minutes unless a positive number of milliseconds is given" {
    try std.testing.expectEqual(@as(u32, 600_000), parseIdleMs(null));
    try std.testing.expectEqual(@as(u32, 300), parseIdleMs("300"));
    try std.testing.expectEqual(@as(u32, 600_000), parseIdleMs("0"));
    try std.testing.expectEqual(@as(u32, 600_000), parseIdleMs("-5"));
    try std.testing.expectEqual(@as(u32, 600_000), parseIdleMs("abc"));
    try std.testing.expectEqual(@as(u32, 600_000), parseIdleMs(""));
    try std.testing.expectEqual(@as(u32, 600_000), parseIdleMs("99999999999"));
}
