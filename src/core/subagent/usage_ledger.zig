const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Entry = struct {
    id: []u8,
    name: ?[]u8,
    usage: types.Usage = .{},

    fn clone(self: Entry, alloc: Allocator) Allocator.Error!Entry {
        const id = try alloc.dupe(u8, self.id);
        errdefer alloc.free(id);
        const name: ?[]u8 = if (self.name) |value| try alloc.dupe(u8, value) else null;
        return .{ .id = id, .name = name, .usage = self.usage };
    }

    fn deinit(self: Entry, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.name) |name| alloc.free(name);
    }
};

pub fn freeEntries(alloc: Allocator, entries: []Entry) void {
    for (entries) |entry| entry.deinit(alloc);
    alloc.free(entries);
}

pub const Ledger = struct {
    mutex: std.Io.Mutex = .init,
    enabled: bool = false,
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Ledger, alloc: Allocator) void {
        for (self.entries.items) |entry| entry.deinit(alloc);
        self.entries.deinit(alloc);
    }

    pub fn enable(self: *Ledger) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.enabled = true;
    }

    pub fn begin(self: *Ledger, alloc: Allocator, id: []const u8, name: ?[]const u8) Allocator.Error!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.enabled or self.find(id) != null) return;
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        const owned_name: ?[]u8 = if (name) |value| try alloc.dupe(u8, value) else null;
        errdefer if (owned_name) |value| alloc.free(value);
        try self.entries.append(alloc, .{ .id = owned_id, .name = owned_name });
    }

    pub fn add(self: *Ledger, id: []const u8, usage: types.Usage) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const entry = self.find(id) orelse {
            if (self.enabled) debug_trace.logf("subagent", "usage_ledger dropped a reply's usage: child={s} has no entry", .{id});
            return;
        };
        entry.usage.add(usage);
    }

    pub fn snapshot(self: *Ledger, alloc: Allocator) Allocator.Error![]Entry {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const copy = try alloc.alloc(Entry, self.entries.items.len);
        var copied: usize = 0;
        errdefer {
            for (copy[0..copied]) |entry| entry.deinit(alloc);
            alloc.free(copy);
        }
        for (self.entries.items) |entry| {
            copy[copied] = try entry.clone(alloc);
            copied += 1;
        }
        return copy;
    }

    fn find(self: *Ledger, id: []const u8) ?*Entry {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry;
        }
        return null;
    }
};
