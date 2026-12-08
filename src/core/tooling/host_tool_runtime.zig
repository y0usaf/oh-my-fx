const std = @import("std");
const stream_provider = @import("../agent/stream_provider.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_set = @import("tool_set.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const max_name_bytes: usize = 64;
pub const max_description_bytes: usize = 64 * 1024;
pub const max_schema_bytes: usize = 64 * 1024;

pub const ParseError = Allocator.Error || error{
    InvalidHostTool,
    InvalidHostToolName,
    DuplicateHostToolName,
    UnsupportedProviderTool,
    HostToolDescriptionTooLarge,
    HostToolSchemaTooLarge,
};

pub const Runtime = struct {
    backing: ?Allocator = null,
    arena: ?*std.heap.ArenaAllocator = null,
    tools: []const tool_dispatch.Tool = &.{},
    order: []const []const u8 = &.{},
    dynamic_tools: []const stream_provider.DynamicFunctionTool = &.{},

    pub fn init(backing: Allocator, value: ?std.json.Value) ParseError!Runtime {
        return initWithProviderRegistry(backing, value, .{});
    }

    pub fn initWithProviderRegistry(
        backing: Allocator,
        value: ?std.json.Value,
        provider_registry: tool_dispatch.Registry,
    ) ParseError!Runtime {
        const tools_value = value orelse return .{};
        if (tools_value != .array) return error.InvalidHostTool;
        if (tools_value.array.items.len == 0) return .{};

        var dynamic_count: usize = 0;
        for (tools_value.array.items) |entry| {
            if (entry != .object) return error.InvalidHostTool;
            const provider_executed = if (entry.object.get("providerExecuted")) |value_| switch (value_) {
                .bool => |enabled| enabled,
                else => return error.InvalidHostTool,
            } else false;
            if (!provider_executed) dynamic_count += 1;
        }

        const arena = try backing.create(std.heap.ArenaAllocator);
        errdefer backing.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(backing);
        errdefer mem_utils.deinit_arena(arena.*);
        const alloc = arena.allocator();

        const tools = try alloc.alloc(tool_dispatch.Tool, tools_value.array.items.len);
        const order = try alloc.alloc([]const u8, tools.len);
        const dynamic_tools = try alloc.alloc(stream_provider.DynamicFunctionTool, dynamic_count);
        var dynamic_index: usize = 0;

        for (tools_value.array.items, 0..) |entry, index| {
            const name_value = entry.object.get("name") orelse return error.InvalidHostTool;
            if (name_value != .string) return error.InvalidHostTool;
            if (!validName(name_value.string)) return error.InvalidHostToolName;
            for (order[0..index]) |prior| {
                if (std.mem.eql(u8, prior, name_value.string)) {
                    return error.DuplicateHostToolName;
                }
            }

            const provider_executed = if (entry.object.get("providerExecuted")) |value_| value_.bool else false;
            if (provider_executed) {
                const registered = provider_registry.lookup(name_value.string) orelse
                    return error.UnsupportedProviderTool;
                if (!registered.provider_executed or registered.write_provider_advertisement_fn == null) {
                    return error.UnsupportedProviderTool;
                }
                order[index] = registered.name;
                tools[index] = registered.*;
                continue;
            }

            const description_value = entry.object.get("description") orelse return error.InvalidHostTool;
            const schema_value = entry.object.get("inputSchema") orelse return error.InvalidHostTool;
            const idempotent = if (entry.object.get("idempotent")) |value_| switch (value_) {
                .bool => |declared| declared,
                else => return error.InvalidHostTool,
            } else false;
            const writes = if (entry.object.get("writes")) |value_| switch (value_) {
                .bool => |declared| declared,
                else => return error.InvalidHostTool,
            } else !idempotent;
            if (description_value != .string or schema_value != .object) return error.InvalidHostTool;
            if (description_value.string.len > max_description_bytes) {
                return error.HostToolDescriptionTooLarge;
            }

            const name = try alloc.dupe(u8, name_value.string);
            const description = try alloc.dupe(u8, description_value.string);
            var schema_out: std.Io.Writer.Allocating = .init(alloc);
            defer schema_out.deinit();
            text_utils.writeJsonCompact(schema_value, &schema_out.writer) catch
                return error.OutOfMemory;
            if (schema_out.written().len > max_schema_bytes) {
                return error.HostToolSchemaTooLarge;
            }
            const schema_json = try schema_out.toOwnedSlice();
            const schema = std.json.parseFromSliceLeaky(
                std.json.Value,
                alloc,
                schema_json,
                .{},
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidHostTool,
            };

            order[index] = name;
            dynamic_tools[dynamic_index] = .{
                .name = name,
                .description = description,
                .input_schema = schema,
            };
            dynamic_index += 1;
            tools[index] = .{
                .name = name,
                .description = "",
                .model_schema = .{ .name = name, .description = "" },
                .model_visible = false,
                .host_concurrent = !writes,
                .host_idempotent = idempotent,
                .executor_kind = .host,
                .activity_kind = .command,
                .action_label = "Running",
                .completed_action_label = "Ran",
                .decode = decode,
                .call = call,
                .reads_only_fn = readsOnly,
                .irreversible_fn = irreversible,
            };
        }

        return .{
            .backing = backing,
            .arena = arena,
            .tools = tools,
            .order = order,
            .dynamic_tools = dynamic_tools,
        };
    }

    pub fn deinit(self: *Runtime) void {
        if (self.arena) |arena| {
            const backing = self.backing.?;
            mem_utils.deinit_arena(arena.*);
            backing.destroy(arena);
        }
        self.* = .{};
    }

    pub fn toolSet(self: *const Runtime) tool_set.ToolSet {
        return .{
            .registry = .{ .tools = self.tools },
            .order = self.order,
            .read_only_tool_names = self.order,
        };
    }
};

pub fn providerProjection(tool: tool_dispatch.Tool) tool_dispatch.Tool {
    std.debug.assert(tool.provider_executed);
    std.debug.assert(tool.write_provider_advertisement_fn != null);
    var projected = tool;
    projected.validate = null;
    projected.decode = decode;
    projected.call = call;
    projected.reads_only_fn = readsOnly;
    projected.irreversible_fn = irreversible;
    return projected;
}

const RawInput = struct {
    json: []u8,
};

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
        else => return false,
    };
    return true;
}

fn rawInputDeinit(raw: *anyopaque, alloc: Allocator) void {
    const input: *RawInput = @ptrCast(@alignCast(raw));
    alloc.free(input.json);
    alloc.destroy(input);
}

fn decode(
    ctx: tool_dispatch.DispatchContext,
    arguments_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.scratch_allocator, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToolArguments,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidToolArguments;

    const input = try ctx.allocator.create(RawInput);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .json = try ctx.allocator.dupe(u8, arguments_json) };
    return .{ .input = .{ .ptr = input, .deinit_fn = rawInputDeinit } };
}

fn call(
    ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const provider = ctx.host_tool_provider orelse return .{
        .failure = try ctx.allocator.dupe(u8, "Host tool executor is unavailable"),
    };
    return provider.call(
        ctx.allocator,
        ctx.tool_call_name,
        ctx.tool_call_id,
        input.as(RawInput).json,
        ctx.max_tool_result_bytes,
        ctx.cancel_flag,
    );
}

fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn irreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}
