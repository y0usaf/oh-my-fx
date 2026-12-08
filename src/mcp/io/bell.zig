const std = @import("std");

pub const Bell = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    rung: bool = false,

    pub fn init(b: *Bell, io: std.Io) void {
        b.* = .{ .io = io };
    }

    pub fn ring(b: *Bell) void {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.rung = true;
        b.cond.signal(b.io);
    }

    pub fn wait(b: *Bell, timeout_ms: ?u32) error{Canceled}!void {
        const timeout: std.Io.Timeout = if (timeout_ms) |ms|
            .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }
        else
            .none;
        const deadline = timeout.toDeadline(b.io);
        try b.mutex.lock(b.io);
        defer b.mutex.unlock(b.io);
        while (!b.rung) b.cond.waitTimeout(b.io, &b.mutex, deadline) catch |err| switch (err) {
            error.Timeout => return,
            error.Canceled => return error.Canceled,
        };
        b.rung = false;
    }
};
