const std = @import("std");
const process_group = @import("../shared/process_group.zig");

pub const Owner = process_group.Owner;

const owner_limit = process_group.owner_limit;

var owner_counter: std.atomic.Value(u32) = .init(1);

pub fn newOwner() Owner {
    while (true) {
        const owner = owner_counter.fetchAdd(1, .monotonic) % owner_limit;
        if (owner != 0) return owner;
    }
}

pub fn killAll() void {
    process_group.killTurnChildren();
}

pub fn killOwned(owner: Owner) void {
    process_group.killOwned(owner);
}

fn spawnSleeper(io: std.Io, owner: Owner) !process_group.Spawned {
    return process_group.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }, .{ .owner = owner });
}

fn expectEndedBy(io: std.Io, child: *std.process.Child, expected: std.posix.SIG) !void {
    switch (try child.wait(io)) {
        .signal => |signal| try std.testing.expectEqual(expected, signal),
        else => return error.ChildNotSignaled,
    }
}

test "killAll ends the group of a sleeping hook, which then reports a signal" {
    const io = std.testing.io;
    var spawned = try spawnSleeper(io, newOwner());
    defer process_group.release(spawned.slot);
    killAll();
    try expectEndedBy(io, &spawned.child, .KILL);
}

test "killOwned ends only the groups of its owner" {
    const io = std.testing.io;
    const owner_a = newOwner();
    const owner_b = newOwner();
    var a = try spawnSleeper(io, owner_a);
    defer process_group.release(a.slot);
    var b = try spawnSleeper(io, owner_b);
    defer process_group.release(b.slot);

    killOwned(owner_a);
    try expectEndedBy(io, &a.child, .KILL);
    _ = std.c.kill(-b.child.id.?, std.c.SIG.TERM);
    try expectEndedBy(io, &b.child, .TERM);
}
