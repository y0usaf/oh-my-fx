const std = @import("std");
const mcp = @import("../../mcp/mcp.zig");
const process_group = @import("../shared/process_group.zig");

pub const spawner: mcp.stdio.Spawner = .{
    .spawn = spawn,
    .release = release,
    .spawn_outliving = spawnOutliving,
};

fn spawn(_: ?*anyopaque, io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!mcp.stdio.Spawned {
    const spawned = process_group.spawn(io, options, .{}) catch |err| return switch (err) {
        error.TooManyChildren => error.SystemResources,
        else => |e| e,
    };
    return .{ .child = spawned.child, .token = .{ spawned.slot.index, spawned.slot.value } };
}

fn release(_: ?*anyopaque, token: mcp.stdio.Token) void {
    if (token[1] == 0) return;
    process_group.release(.{ .index = @intCast(token[0]), .value = @intCast(token[1]) });
}

fn spawnOutliving(_: ?*anyopaque, io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    return process_group.spawnOutliving(io, options, .mcp_stop_helper);
}
