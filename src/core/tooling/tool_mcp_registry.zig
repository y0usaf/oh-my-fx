const std = @import("std");
const core_types = @import("../shared/types.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const result_store = @import("../session/result_store.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");

const Allocator = std.mem.Allocator;

pub const Resolution = union(enum) {
    registered: tool_dispatch.Tool,
    not_selected,
    unsupported,
};

pub fn resolve(
    advertised_dynamic_tool_names: []const []const u8,
    runtime: tool_mcp_runtime.RuntimeCapabilities,
    name: []const u8,
) Resolution {
    if (runtime.context == null) return .unsupported;
    if (!tool_mcp_runtime.isAdvertisedDynamicToolName(
        advertised_dynamic_tool_names,
        name,
    )) {
        return if (core_types.isMcpToolName(name)) .not_selected else .unsupported;
    }
    if (runtime.call_tool == null) return .unsupported;
    return .{ .registered = dynamicTool(name) };
}

const DynamicInput = struct {
    arguments_json: []u8,
};

fn dynamicTool(name: []const u8) tool_dispatch.Tool {
    return .{
        .name = name,
        .description = "Selected dynamic MCP tool.",
        .model_schema = .{
            .name = name,
            .description = "Selected dynamic MCP tool.",
        },
        .executor_kind = .mcp_tool,
        .activity_kind = .mcp,
        .decode = decode,
        .call = call,
        .reads_only_fn = readsOnly,
        .irreversible_fn = isIrreversible,
    };
}

fn decode(
    ctx: tool_dispatch.DispatchContext,
    arguments_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const input = try ctx.allocator.create(DynamicInput);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .arguments_json = try ctx.allocator.dupe(u8, arguments_json),
    };
    return .{ .input = .{
        .ptr = input,
        .deinit_fn = deinitInput,
    } };
}

fn deinitInput(raw_input: *anyopaque, alloc: Allocator) void {
    const input: *DynamicInput = @ptrCast(@alignCast(raw_input));
    alloc.free(input.arguments_json);
    alloc.destroy(input);
}

fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime_context = ctx.mcp_ctx orelse return unsupported(ctx);
    const call_tool = ctx.mcp_call_tool orelse return unsupported(ctx);
    const input = erased.as(DynamicInput);
    var options = ctx.mcp_call_options;
    options.view = .model;
    var output = call_tool(
        runtime_context,
        ctx.allocator,
        ctx.tool_call_name,
        input.arguments_json,
        resultBytes(ctx),
        options,
    ) catch |err| {
        if (ctx.mcp_execution_error_sink) |sink| sink.* = err;
        return .{ .failure = try ctx.allocator.dupe(u8, "") };
    } orelse return unsupported(ctx);
    const status = output.status;
    const images = output.takeImages();
    const body = @constCast(output.takeModelOutput(ctx.allocator));
    if (images.len > 0) return .{ .rich = .{ .text = body, .images = images, .is_error = status != .success } };
    return switch (status) {
        .success => .{ .success = body },
        .tool_failure, .protocol_failure => .{ .failure = body },
    };
}

fn resultBytes(ctx: tool_dispatch.DispatchContext) usize {
    if (ctx.session_child_capability != null or ctx.tool_result_dir != null) return result_store.stored_text_max_bytes;
    return ctx.max_tool_result_bytes;
}

pub fn unsupportedOutputTexts(
    alloc: Allocator,
    name: []const u8,
    carried_by: ?[]const u8,
) Allocator.Error!model_context_encoding.ModelAndDisplay {
    if (carried_by != null) {
        return model_context_encoding.formatModelAndDisplay(
            alloc,
            "{f} is no longer available. Use toolbox search to find current tools.",
            .{model_context_encoding.scalar(name)},
        );
    }
    return tool_dispatch.unsupportedToolOutputTexts(alloc, .{}, name);
}

fn unsupported(
    ctx: tool_dispatch.DispatchContext,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const texts = try unsupportedOutputTexts(ctx.allocator, ctx.tool_call_name, ctx.tool_call_carried_by);
    tool_dispatch.recordFailureDisplayOutput(ctx, texts.display);
    return .{ .failure = texts.model };
}

fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}
