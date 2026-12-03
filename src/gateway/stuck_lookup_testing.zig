const std = @import("std");
const io_mod = @import("../core/shared/io.zig");

pub const max_stall_ms = 3_000;

pub const StuckLookups = struct {
    previous: ?std.Io,

    var vtable: std.Io.VTable = undefined;
    var entered: std.atomic.Value(u32) = .init(0);
    var active: std.atomic.Value(u32) = .init(0);
    var released: std.atomic.Value(bool) = .init(false);

    pub fn install() StuckLookups {
        const base = io_mod.getIo();
        vtable = base.vtable.*;
        vtable.netLookup = netLookup;
        entered.store(0, .seq_cst);
        released.store(false, .seq_cst);
        return .{ .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }) };
    }

    pub fn release(_: *const StuckLookups) void {
        released.store(true, .seq_cst);
    }

    pub fn deinit(self: *StuckLookups) void {
        self.release();
        while (active.load(.acquire) != 0) io_mod.sleep(std.time.ns_per_ms);
        io_mod.restoreIoForTest(self.previous);
        self.* = undefined;
    }

    pub fn cancelOnceStuck(_: *const StuckLookups, flag: *std.atomic.Value(bool)) !std.Thread {
        return std.Thread.spawn(.{}, setOnceEntered, .{flag});
    }

    fn setOnceEntered(flag: *std.atomic.Value(bool)) void {
        var waited_ms: usize = 0;
        while (entered.load(.seq_cst) == 0 and waited_ms < max_stall_ms) : (waited_ms += 1) {
            io_mod.sleep(std.time.ns_per_ms);
        }
        flag.store(true, .seq_cst);
    }

    fn netLookup(
        userdata: ?*anyopaque,
        _: std.Io.net.HostName,
        resolved: *std.Io.Queue(std.Io.net.HostName.LookupResult),
        _: std.Io.net.HostName.LookupOptions,
    ) std.Io.net.HostName.LookupError!void {
        const io: std.Io = .{ .userdata = userdata, .vtable = &vtable };
        _ = active.fetchAdd(1, .acq_rel);
        defer _ = active.fetchSub(1, .acq_rel);
        defer resolved.close(io);
        _ = entered.fetchAdd(1, .seq_cst);
        var cancel_pending = false;
        var waited_ms: usize = 0;
        while (!released.load(.seq_cst) and waited_ms < max_stall_ms) : (waited_ms += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) {
                error.Canceled => cancel_pending = true,
            };
        }
        if (cancel_pending) io.recancel();
        return error.UnknownHostName;
    }
};

pub fn elapsedMsSince(started: std.Io.Clock.Timestamp) i64 {
    return started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
}
