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
