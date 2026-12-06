const std = @import("std");
const builtin = @import("builtin");
const types = @import("../shared/types.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const supported = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

pub const max_result_bytes: usize = 16 * 1024 * 1024;

pub const Authorization = union(enum) {
    allow: struct { binding: ?types.McpToolBinding = null },
    deny: []const u8,
};

pub const CallStatus = enum { ok, tool_error, failed, busy };

pub const room_wait_ms: u32 = 120_000;

pub fn roomWaitMs() u32 {
    return parseRoomWaitMs(io_mod.getenv("FX_TEST_MCP_CALL_ROOM_WAIT_MS"));
}

fn parseRoomWaitMs(text: ?[]const u8) u32 {
    const value = text orelse return room_wait_ms;
    const ms = std.fmt.parseInt(u32, value, 10) catch return room_wait_ms;
    return if (ms > 0) ms else room_wait_ms;
}

pub fn formatWait(ms: u32, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (ms % 60_000 == 0) return writer.print("{d} minute{s}", .{ ms / 60_000, if (ms == 60_000) "" else "s" });
    if (ms % 1000 == 0) return writer.print("{d} s", .{ms / 1000});
    return writer.print("{d} ms", .{ms});
}

pub const CallOutcome = struct {
    status: CallStatus,
    bytes: []const u8,
};

pub const Lookup = union(enum) {
    list: []const u8,
    search: []const u8,
    help: []const u8,
};

pub const Capability = struct {
    context: *anyopaque,
    agent: []const u8,
    authorize_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        request_id: []const u8,
        tool: []const u8,
        arguments_json: []const u8,
    ) anyerror!Authorization,
    call_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        request_id: []const u8,
        tool: []const u8,
        arguments_json: []const u8,
        allowed: @FieldType(Authorization, "allow"),
        cancel: *std.atomic.Value(bool),
    ) anyerror!CallOutcome,
    lookup_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        lookup: Lookup,
        cancel: *std.atomic.Value(bool),
    ) anyerror!CallOutcome,

    pub fn authorize(self: Capability, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8) anyerror!Authorization {
        return self.authorize_fn(self.context, arena, request_id, tool, arguments_json);
    }

    pub fn call(self: Capability, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8, allowed: @FieldType(Authorization, "allow"), cancel: *std.atomic.Value(bool)) anyerror!CallOutcome {
        return self.call_fn(self.context, arena, request_id, tool, arguments_json, allowed, cancel);
    }

    pub fn lookup(self: Capability, arena: Allocator, question: Lookup, cancel: *std.atomic.Value(bool)) anyerror!CallOutcome {
        return self.lookup_fn(self.context, arena, question, cancel);
    }
};

test "the room wait is 2 minutes unless a test names a positive one" {
    try std.testing.expectEqual(room_wait_ms, parseRoomWaitMs(null));
    try std.testing.expectEqual(@as(u32, 250), parseRoomWaitMs("250"));
    try std.testing.expectEqual(room_wait_ms, parseRoomWaitMs("0"));
    try std.testing.expectEqual(room_wait_ms, parseRoomWaitMs("soon"));
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try formatWait(room_wait_ms, &writer);
    try std.testing.expectEqualStrings("2 minutes", writer.buffered());
}
