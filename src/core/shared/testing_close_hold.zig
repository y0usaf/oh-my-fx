const std = @import("std");
const close_latch = @import("close_latch.zig");

pub fn heldAfterSave(comptime function: anytype, args: anytype) !bool {
    close_latch.resetForTest();
    defer close_latch.resetForTest();
    close_latch.close();

    const Call = struct {
        returned: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), call_args: @TypeOf(args)) void {
            @call(.auto, function, call_args);
            self.returned.store(true, .seq_cst);
        }
    };
    var call: Call = .{};
    const thread = try std.Thread.spawn(.{}, Call.run, .{ &call, args });
    while (close_latch.heldForTest() == 0 and !call.returned.load(.seq_cst)) {
        std.Thread.yield() catch {};
    }
    const held = !call.returned.load(.seq_cst);
    close_latch.resetForTest();
    thread.join();
    return held;
}

test "a call that passes no door is not counted as held" {
    const Idle = struct {
        fn run() void {}
    };
    try std.testing.expect(!try heldAfterSave(Idle.run, .{}));
}

test "a call that holds at the close's latch is counted as held" {
    const Hold = struct {
        fn run() void {
            close_latch.holdWhileClosing("test");
        }
    };
    try std.testing.expect(try heldAfterSave(Hold.run, .{}));
}
