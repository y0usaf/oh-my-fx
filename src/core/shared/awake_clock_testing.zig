const std = @import("std");
const io_mod = @import("io.zig");

pub const FakeAwakeClock = struct {
    previous: ?std.Io,

    var vtable: std.Io.VTable = undefined;
    var base: std.Io = undefined;
    var awake_ns: std.atomic.Value(i64) = .init(0);
    var delivery: ?Delivery = null;
    var watched: std.atomic.Value(usize) = .init(0);
    var wakes: std.atomic.Value(u32) = .init(0);

    const Delivery = struct { at_ms: i64, release: *std.atomic.Value(bool), done: ?*std.Io.Event };

    const real_wake_limit_ms: i64 = 1_000;

    pub fn install() FakeAwakeClock {
        base = io_mod.getIo();
        vtable = base.vtable.*;
        vtable.now = now;
        vtable.sleep = sleep;
        vtable.futexWait = futexWait;
        vtable.futexWake = futexWake;
        awake_ns.store(0, .seq_cst);
        delivery = null;
        watched.store(0, .seq_cst);
        wakes.store(0, .seq_cst);
        return .{ .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }) };
    }

    pub fn deinit(self: *FakeAwakeClock) void {
        delivery = null;
        io_mod.restoreIoForTest(self.previous);
    }

    pub fn elapsedMs() i64 {
        return @divTrunc(awake_ns.load(.seq_cst), std.time.ns_per_ms);
    }

    pub fn deliverAt(at_ms: i64, release: *std.atomic.Value(bool), done: *std.Io.Event) void {
        delivery = .{ .at_ms = at_ms, .release = release, .done = done };
    }

    pub fn releaseAt(at_ms: i64, release: *std.atomic.Value(bool)) void {
        delivery = .{ .at_ms = at_ms, .release = release, .done = null };
    }

    fn takeDue(end_ns: i64) ?Delivery {
        const due = delivery orelse return null;
        if (due.at_ms * std.time.ns_per_ms > end_ns) return null;
        delivery = null;
        return due;
    }

    fn realMs() i64 {
        const timestamp = base.vtable.now(base.userdata, .awake);
        return @intCast(@divTrunc(timestamp.nanoseconds, std.time.ns_per_ms));
    }

    fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        if (clock == .awake) return .fromNanoseconds(awake_ns.load(.seq_cst));
        return base.vtable.now(userdata, clock);
    }

    fn sleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const ns: i64 = switch (timeout) {
            .duration => |duration| @intCast(duration.raw.nanoseconds),
            .none, .deadline => return error.Canceled,
        };
        const end_ns = awake_ns.load(.seq_cst) + ns;
        if (takeDue(end_ns)) |due| {
            due.release.store(true, .seq_cst);
            if (due.done) |done| {
                const give_up_ms = realMs() + real_wake_limit_ms;
                while (!done.isSet() and realMs() < give_up_ms) std.Thread.yield() catch {};
            }
        }
        awake_ns.store(end_ns, .seq_cst);
    }

    fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const ns: i64 = switch (timeout) {
            .duration => |duration| if (duration.clock == .awake)
                @intCast(duration.raw.nanoseconds)
            else
                return base.vtable.futexWait(userdata, ptr, expected, timeout),
            .none, .deadline => return base.vtable.futexWait(userdata, ptr, expected, timeout),
        };
        if (@atomicLoad(u32, ptr, .acquire) != expected) return;
        const end_ns = awake_ns.load(.seq_cst) + ns;
        if (takeDue(end_ns)) |due| {
            watched.store(@intFromPtr(ptr), .seq_cst);
            const wakes_before = wakes.load(.seq_cst);
            due.release.store(true, .seq_cst);
            awake_ns.store(due.at_ms * std.time.ns_per_ms, .seq_cst);
            const give_up_ms = realMs() + real_wake_limit_ms;
            while (wakes.load(.seq_cst) == wakes_before and realMs() < give_up_ms) std.Thread.yield() catch {};
            if (wakes.load(.seq_cst) != wakes_before) return;
        }
        awake_ns.store(end_ns, .seq_cst);
    }

    fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
        if (@intFromPtr(ptr) == watched.load(.seq_cst)) _ = wakes.fetchAdd(1, .seq_cst);
        base.vtable.futexWake(userdata, ptr, max_waiters);
    }
};
