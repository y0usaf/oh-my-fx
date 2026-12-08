const std = @import("std");
const mcp = @import("../../mcp/mcp.zig");
const tools_feature = @import("../mcp/features/tools.zig");

const Allocator = std.mem.Allocator;
const tools = mcp.tools;

pub const Read = union(enum) {
    tool: tools_feature.Tool,
    left_out: struct { why: tools.Drop, err: tools_feature.Error },
};

pub fn read(a: Allocator, raw: []const u8) Allocator.Error!Read {
    const parsed = tools_feature.parseToolJson(a, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refused| return .{ .left_out = .{ .why = reasonOf(refused), .err = refused } },
    };
    return .{ .tool = parsed };
}

pub fn judge(gpa: *const Allocator) tools.Judge {
    return .{ .context = gpa, .refuses = refuses };
}

fn refuses(context: *const anyopaque, raw: []const u8) Allocator.Error!?tools.Drop {
    const gpa: *const Allocator = @ptrCast(@alignCast(context));
    var scratch: std.heap.ArenaAllocator = .init(gpa.*);
    defer scratch.deinit();
    return switch (try read(scratch.allocator(), raw)) {
        .tool => null,
        .left_out => |left_out| left_out.why,
    };
}

pub const Reading = struct {
    kept: u32 = 0,
    dropped: tools.Dropped = .{},
};

pub fn reading(gpa: Allocator, list: *const tools.List) Allocator.Error!Reading {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var out: Reading = .{};
    for (0..list.len()) |k| {
        _ = scratch.reset(.retain_capacity);
        switch (try read(scratch.allocator(), list.get(k).raw)) {
            .tool => out.kept +|= 1,
            .left_out => |left_out| out.dropped.add(left_out.why, 1),
        }
    }
    return out;
}

fn reasonOf(err: tools_feature.Error) tools.Drop {
    return switch (err) {
        error.SchemaLimitExceeded, error.NestingTooDeep, error.MetadataLimitExceeded => .over_limit,
        else => .unusable,
    };
}

pub fn listOf(gpa: Allocator, raws: []const []const u8) !tools.List {
    var store: tools.Store = .{};
    defer store.deinit(gpa);
    _ = try gather(gpa, &store, raws);
    store.publish();
    const taken = store.current;
    store.current = .{};
    return taken;
}

fn gather(gpa: Allocator, store: *tools.Store, raws: []const []const u8) !tools.Added {
    var wrapped: std.ArrayList(u8) = .empty;
    defer wrapped.deinit(gpa);
    try wrapped.appendSlice(gpa, "{\"tools\":[");
    for (raws, 0..) |raw, k| {
        if (k > 0) try wrapped.append(gpa, ',');
        try wrapped.appendSlice(gpa, raw);
    }
    try wrapped.appendSlice(gpa, "]}");
    return store.addPage(gpa, try tools.parsePage(wrapped.items));
}

pub fn wide(gpa: Allocator, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"type\":\"object\",\"properties\":{");
    for (0..n) |k| {
        if (k > 0) try out.append(gpa, ',');
        try out.print(gpa, "\"p{d}\":{{}}", .{k});
    }
    try out.appendSlice(gpa, "}}");
    return out.toOwnedSlice(gpa);
}
