const std = @import("std");
const types = @import("types.zig");

pub const Role = enum {
    system,
    user,
    assistant,
    tool,
};

pub const ToolCall = types.ToolCall;

pub const Content = union(enum) {
    text: []const u8,

    pub fn asText(self: Content) []const u8 {
        return switch (self) {
            .text => |value| value,
        };
    }
};

pub const Message = struct {
    role: Role,
    content: ?Content = null,
    images: []const types.ImageAttachment = &.{},
    tool_calls: []const ToolCall = &.{},
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    tool_result_status: ?types.PersistedToolStatus = null,
    tool_result_memory: ?types.ToolResultMemory = null,
    permission_feedback: bool = false,
    owns_content: bool = false,
    owns_tool_calls: bool = false,

    pub fn systemText(text: []const u8) Message {
        return .{
            .role = .system,
            .content = .{ .text = text },
        };
    }

    pub fn systemOwned(text: []u8) Message {
        return .{
            .role = .system,
            .content = .{ .text = text },
            .owns_content = true,
        };
    }

    pub fn userText(text: []const u8) Message {
        return .{
            .role = .user,
            .content = .{ .text = text },
        };
    }

    pub fn userOwned(text: []u8) Message {
        return .{
            .role = .user,
            .content = .{ .text = text },
            .owns_content = true,
        };
    }

    pub fn assistantOwned(content: ?[]const u8, tool_calls: []const ToolCall) Message {
        return .{
            .role = .assistant,
            .content = if (content) |text| .{ .text = text } else null,
            .tool_calls = tool_calls,
            .owns_content = content != null,
            .owns_tool_calls = tool_calls.len > 0,
        };
    }

    pub fn assistantBorrowed(content: ?[]const u8, tool_calls: []const ToolCall) Message {
        return .{
            .role = .assistant,
            .content = if (content) |text| .{ .text = text } else null,
            .tool_calls = tool_calls,
        };
    }

    pub fn toolOwned(
        content: []u8,
        tool_call_id: []const u8,
        tool_name: []const u8,
        status: types.PersistedToolStatus,
    ) Message {
        return .{
            .role = .tool,
            .content = .{ .text = content },
            .tool_call_id = tool_call_id,
            .tool_name = tool_name,
            .tool_result_status = status,
            .owns_content = true,
        };
    }

    pub fn deinit(self: *Message, alloc: std.mem.Allocator) void {
        if (self.owns_content) {
            if (self.content) |content| alloc.free(content.asText());
        }
        if (self.owns_tool_calls) freeToolCalls(alloc, self.tool_calls);
        self.* = .{ .role = .user };
    }
};

pub const Request = struct {
    messages: []const Message,
    tool_choice: types.ToolChoice = .auto,

    pub fn init(messages: []const Message) Request {
        return .{ .messages = messages };
    }

    pub fn initWithToolChoice(messages: []const Message, tool_choice: types.ToolChoice) Request {
        return .{ .messages = messages, .tool_choice = tool_choice };
    }
};

pub fn freeToolCalls(alloc: std.mem.Allocator, tool_calls: []const ToolCall) void {
    for (tool_calls) |call| {
        alloc.free(call.id);
        alloc.free(call.name);
        alloc.free(call.arguments_json);
        if (call.provisional_id) |provisional_id| alloc.free(provisional_id);
        if (call.provider_result) |provider_result| alloc.free(provider_result);
    }
    if (tool_calls.len > 0) alloc.free(tool_calls);
}
