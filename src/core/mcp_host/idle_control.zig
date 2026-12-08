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
