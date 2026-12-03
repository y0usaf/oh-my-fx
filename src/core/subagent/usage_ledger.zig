const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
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

fn testLedger(alloc: Allocator, enabled: bool) !Ledger {
    var ledger: Ledger = .{};
    errdefer ledger.deinit(alloc);
    if (enabled) ledger.enable();
    try ledger.begin(alloc, "child_a", "alpha");
    return ledger;
}

test "a ledger that is off keeps nothing" {
    const alloc = std.testing.allocator;
    var ledger = try testLedger(alloc, false);
    defer ledger.deinit(alloc);

    ledger.add("child_a", .{ .input_tokens = 10, .output_tokens = 1 });

    const entries = try ledger.snapshot(alloc);
    defer freeEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "a ledger lists children in the order they first ran and adds each reply to its own child" {
    const alloc = std.testing.allocator;
    var ledger = try testLedger(alloc, true);
    defer ledger.deinit(alloc);

    try ledger.begin(alloc, "child_b", null);
    try ledger.begin(alloc, "child_c", "gamma");
    try ledger.begin(alloc, "child_a", "alpha");

    ledger.add("child_b", .{ .input_tokens = 3, .output_tokens = 1 });
    ledger.add("child_a", .{ .input_tokens = 10, .output_tokens = 2, .cache_read_tokens = 5 });
    ledger.add("child_a", .{ .input_tokens = 20, .output_tokens = 3 });
    ledger.add("child_unknown", .{ .input_tokens = 99 });

    const entries = try ledger.snapshot(alloc);
    defer freeEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 3), entries.len);

    try std.testing.expectEqualStrings("child_a", entries[0].id);
    try std.testing.expectEqualStrings("alpha", entries[0].name.?);
    try std.testing.expectEqual(@as(?u64, 30), entries[0].usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 5), entries[0].usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 5), entries[0].usage.cache_read_tokens);

    try std.testing.expectEqualStrings("child_b", entries[1].id);
    try std.testing.expect(entries[1].name == null);
    try std.testing.expectEqual(@as(?u64, 3), entries[1].usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, null), entries[1].usage.cache_read_tokens);

    try std.testing.expectEqualStrings("child_c", entries[2].id);
    try std.testing.expectEqual(@as(?u64, null), entries[2].usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, null), entries[2].usage.output_tokens);
}

test "a snapshot is a copy that later usage does not change" {
    const alloc = std.testing.allocator;
    var ledger = try testLedger(alloc, true);
    defer ledger.deinit(alloc);
    ledger.add("child_a", .{ .input_tokens = 10 });

    const before = try ledger.snapshot(alloc);
    defer freeEntries(alloc, before);
    ledger.add("child_a", .{ .input_tokens = 5 });
    try ledger.begin(alloc, "child_b", "beta");

    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqual(@as(?u64, 10), before[0].usage.input_tokens);
    const after = try ledger.snapshot(alloc);
    defer freeEntries(alloc, after);
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expectEqual(@as(?u64, 15), after[0].usage.input_tokens);
}

test "a ledger frees what it holds when an allocation fails" {
    const Sweep = struct {
        fn run(alloc: Allocator) !void {
            var ledger = try testLedger(alloc, true);
            defer ledger.deinit(alloc);
            try ledger.begin(alloc, "child_b", null);
            ledger.add("child_a", .{ .input_tokens = 1 });
            const entries = try ledger.snapshot(alloc);
            freeEntries(alloc, entries);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}
