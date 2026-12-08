const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");

pub const max_server_json_depth: usize = 128;

const Place = enum { result, tool, form, data };

const Frame = union(enum) {
    array: struct { items: []const std.json.Value, next: usize },
    object: std.json.ObjectMap.Iterator,
};

pub fn within(value: std.json.Value, max: usize) bool {
    std.debug.assert(max <= max_server_json_depth);
    var stack: [max_server_json_depth]Frame = undefined;
    var len: usize = 0;
    var pending: ?std.json.Value = value;
    while (true) {
        if (pending) |entered| {
            pending = null;
            switch (entered) {
                .array => |array| {
                    if (len == max) return false;
                    stack[len] = .{ .array = .{ .items = array.items, .next = 0 } };
                    len += 1;
                },
                .object => |object| {
                    if (len == max) return false;
                    stack[len] = .{ .object = object.iterator() };
                    len += 1;
                },
                else => {},
            }
        }
        if (len == 0) return true;
        switch (stack[len - 1]) {
            .array => |*frame| {
                if (frame.next < frame.items.len) {
                    pending = frame.items[frame.next];
                    frame.next += 1;
                } else len -= 1;
            },
            .object => |*iterator| {
                if (iterator.next()) |entry| pending = entry.value_ptr.* else len -= 1;
            },
        }
    }
}

pub fn traceRefused(place: Place) void {
    debug_trace.logf("mcp", "MCP server JSON refused code=NestingTooDeep limit={d} at={t}", .{ max_server_json_depth, place });
}

pub fn require(value: std.json.Value, place: Place) error{NestingTooDeep}!void {
    if (within(value, max_server_json_depth)) return;
    traceRefused(place);
    return error.NestingTooDeep;
}
