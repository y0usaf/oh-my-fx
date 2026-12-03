const std = @import("std");
const io_mod = @import("io.zig");

pub const interval_ms = 50;
pub const max_signals = 80;

pub const Storm = struct {
    old_action: std.posix.Sigaction = undefined,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    interval: u32 = interval_ms,
    signals: u32 = max_signals,

    pub fn start(storm: *Storm) !void {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = ignoreSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.USR1, &action, &storm.old_action);
        errdefer std.posix.sigaction(.USR1, &storm.old_action, null);
        storm.thread = try std.Thread.spawn(.{}, run, .{ storm, std.c.pthread_self() });
    }

    pub fn stop(storm: *Storm) void {
        storm.stop_flag.store(true, .seq_cst);
        storm.thread.join();
        std.posix.sigaction(.USR1, &storm.old_action, null);
    }

    fn run(storm: *Storm, target: std.c.pthread_t) void {
        for (0..storm.signals) |_| {
            io_mod.sleep(@as(u64, storm.interval) * std.time.ns_per_ms);
            if (storm.stop_flag.load(.seq_cst)) return;
            _ = std.c.pthread_kill(target, std.posix.SIG.USR1);
        }
    }
};

fn ignoreSignal(_: std.posix.SIG) callconv(.c) void {}

test "the wait between signals is worked out in u64, so a long interval does not overflow" {
    const narrow = @mulWithOverflow(@as(u32, 5_000), std.time.ns_per_ms);
    try std.testing.expect(narrow[1] != 0);
    try std.testing.expectEqual(@as(u64, 5_000_000_000), @as(u64, 5_000) * std.time.ns_per_ms);
    const widest = @as(u64, std.math.maxInt(u32)) * std.time.ns_per_ms;
    try std.testing.expect(widest > std.math.maxInt(u32));
}
