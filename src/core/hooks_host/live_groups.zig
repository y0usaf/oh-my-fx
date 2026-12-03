const std = @import("std");

pub const max_live_groups = 64;

pub const Owner = u32;

pub const Slot = struct {
    index: usize,
    value: u64,
};

var slots: [max_live_groups]std.atomic.Value(u64) = @splat(.init(0));

var owner_counter: std.atomic.Value(u32) = .init(1);

pub fn newOwner() Owner {
    const first = owner_counter.fetchAdd(1, .monotonic);
    if (first != 0) return first;
    return owner_counter.fetchAdd(1, .monotonic);
}

fn pack(owner: Owner, pid: std.posix.pid_t) u64 {
    return (@as(u64, owner) << 32) | @as(u32, @bitCast(pid));
}

fn ownerOf(value: u64) Owner {
    return @intCast(value >> 32);
}

fn pidOf(value: u64) std.posix.pid_t {
    return @bitCast(@as(u32, @truncate(value)));
}

pub fn add(pid: std.posix.pid_t, owner: Owner) error{TooManyGroups}!Slot {
    std.debug.assert(pid > 0);
    const value = pack(owner, pid);
    for (&slots, 0..) |*slot, index| {
        if (slot.cmpxchgStrong(0, value, .acq_rel, .acquire) == null) return .{ .index = index, .value = value };
    }
    return error.TooManyGroups;
}

pub fn hasRoom() bool {
    for (&slots) |*slot| {
        if (slot.load(.acquire) == 0) return true;
    }
    return false;
}

pub fn remove(slot: Slot) void {
    _ = slots[slot.index].cmpxchgStrong(slot.value, 0, .acq_rel, .acquire);
}

pub fn killAll() void {
    for (&slots) |*slot| killSlot(slot.load(.acquire));
}

pub fn killOwned(owner: Owner) void {
    for (&slots) |*slot| {
        const value = slot.load(.acquire);
        if (value != 0 and ownerOf(value) == owner) killSlot(value);
    }
}

fn killSlot(value: u64) void {
    if (value == 0) return;
    _ = std.c.kill(-pidOf(value), std.c.SIG.KILL);
}

pub fn liveCount() usize {
    var count: usize = 0;
    for (&slots) |*slot| {
        if (slot.load(.acquire) != 0) count += 1;
    }
    return count;
}

const fake_pid: std.posix.pid_t = 0x7ffffff0;

test "add takes a free slot, remove gives it back, and a second remove does nothing" {
    const before = liveCount();
    const slot = try add(fake_pid, newOwner());
    try std.testing.expectEqual(before + 1, liveCount());
    remove(slot);
    try std.testing.expectEqual(before, liveCount());
    remove(slot);
    try std.testing.expectEqual(before, liveCount());
}

test "a full registry refuses another group, and the test frees the slots it took" {
    const before = liveCount();
    var taken: [max_live_groups]Slot = undefined;
    var count: usize = 0;
    defer for (taken[0..count]) |slot| remove(slot);
    while (count < max_live_groups - before) : (count += 1) {
        taken[count] = try add(fake_pid, newOwner());
    }
    try std.testing.expect(!hasRoom());
    try std.testing.expectError(error.TooManyGroups, add(fake_pid, newOwner()));
    try std.testing.expectEqual(max_live_groups, liveCount());
}

test "killAll ends the group of a sleeping child, which then reports a signal" {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const slot = try add(child.id.?, newOwner());
    defer remove(slot);
    killAll();
    const term = try child.wait(io);
    switch (term) {
        .signal => |signal| try std.testing.expectEqual(std.posix.SIG.KILL, signal),
        else => return error.ChildNotSignaled,
    }
}

fn spawnSleeper(io: std.Io) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

fn expectEndedBy(io: std.Io, child: *std.process.Child, expected: std.posix.SIG) !void {
    switch (try child.wait(io)) {
        .signal => |signal| try std.testing.expectEqual(expected, signal),
        else => return error.ChildNotSignaled,
    }
}

test "killOwned ends only the groups of its owner" {
    const io = std.testing.io;
    const owner_a = newOwner();
    const owner_b = newOwner();
    var child_a = try spawnSleeper(io);
    const slot_a = try add(child_a.id.?, owner_a);
    defer remove(slot_a);
    var child_b = try spawnSleeper(io);
    const slot_b = try add(child_b.id.?, owner_b);
    defer remove(slot_b);

    killOwned(owner_a);
    try expectEndedBy(io, &child_a, .KILL);
    _ = std.c.kill(-child_b.id.?, std.c.SIG.TERM);
    try expectEndedBy(io, &child_b, .TERM);
}
