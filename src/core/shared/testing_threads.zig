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
