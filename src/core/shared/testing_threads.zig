const std = @import("std");

pub const Starter = struct {
    fail_at: ?usize = null,
    attempts: usize = 0,

    pub fn spawn(
        self: *Starter,
        comptime function: anytype,
        args: anytype,
    ) std.Thread.SpawnError!std.Thread {
        const index = self.attempts;
        self.attempts += 1;
        if (self.fail_at == index) return error.SystemResources;
        return std.Thread.spawn(.{}, function, args);
    }
};

test "a starter fails only the start it is told to" {
    var starter: Starter = .{ .fail_at = 1 };
    const Idle = struct {
        fn run() void {}
    };
    const first = try starter.spawn(Idle.run, .{});
    defer first.join();
    try std.testing.expectError(error.SystemResources, starter.spawn(Idle.run, .{}));
    const third = try starter.spawn(Idle.run, .{});
    defer third.join();
    try std.testing.expectEqual(@as(usize, 3), starter.attempts);
}
