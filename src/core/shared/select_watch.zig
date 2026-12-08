const std = @import("std");

pub const Outcome = enum { stopped, cancelled, deadline };

const poll_interval: std.Io.Timeout = .{ .duration = .{
    .raw = .fromMilliseconds(5),
    .clock = .awake,
} };

pub fn Watch(comptime Condition: type) type {
    return struct {
        stopped: std.Io.Event = .unset,

        const Self = @This();

        pub fn run(watch: *Self, io: std.Io, condition: Condition) std.Io.Cancelable!Outcome {
            while (true) {
                if (condition.cancelled()) return .cancelled;
                if (condition.expired(io)) return .deadline;
                watch.stopped.waitTimeout(io, poll_interval) catch |err| switch (err) {
                    error.Timeout => continue,
                    error.Canceled => |e| return e,
                };
                return .stopped;
            }
        }

        pub fn stop(watch: *Self, io: std.Io) void {
            watch.stopped.set(io);
        }

        pub fn finish(watch: *Self, select: anytype) void {
            watch.stop(select.io);
            const event = select.queue.getOneUncancelable(select.io) catch |err| switch (err) {
                error.Closed => return,
            };
            std.debug.assert(event == .watch);
            std.debug.assert(select.cancel() == null);
        }
    };
}

const TestCondition = struct {
    flag: *const std.atomic.Value(bool),
    deadline_ns: ?i96 = null,

    pub fn cancelled(condition: TestCondition) bool {
        return condition.flag.load(.acquire);
    }

    pub fn expired(condition: TestCondition, io: std.Io) bool {
        const deadline = condition.deadline_ns orelse return false;
        return std.Io.Clock.awake.now(io).nanoseconds >= deadline;
    }
};
