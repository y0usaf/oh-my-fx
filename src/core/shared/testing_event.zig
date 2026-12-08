const std = @import("std");
const io_mod = @import("io.zig");

const limit_ms: u32 = 5000;

pub fn setWithin(event: *std.Io.Event, ms: u32) bool {
    event.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(ms),
    } }) catch return false;
    return true;
}

pub fn setInTime(event: *std.Io.Event) bool {
    return setWithin(event, limit_ms);
}
