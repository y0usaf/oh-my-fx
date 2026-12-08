const std = @import("std");
const build_options = @import("build_options");
const builtin_tools = @import("tools.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tool_projection = @import("../core/tooling/tool_projection.zig");
const tool_set_contract = @import("../core/tooling/tool_set.zig");

pub const ShellVariant = builtin_tools.ShellVariant;

pub fn buildModelToolProjection(
    alloc: std.mem.Allocator,
    registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    mode_id: []const u8,
    options: tool_projection.Options,
    variant: ShellVariant,
) !tool_projection.EffectiveToolProjection {
    const tools = (try swappedTools(alloc, tool_set, variant)) orelse
        return registry.buildModelToolProjection(alloc, tool_set, mode_id, options);
    defer alloc.free(tools);
    return registry.buildModelToolProjection(alloc, withTools(tool_set, tools), mode_id, options);
}

pub fn buildModelToolProjectionForSet(
    alloc: std.mem.Allocator,
    tool_set: tool_set_contract.ToolSet,
    options: tool_projection.Options,
    variant: ShellVariant,
) !tool_projection.EffectiveToolProjection {
    const tools = (try swappedTools(alloc, tool_set, variant)) orelse
        return tool_projection.buildModelToolProjectionForSet(alloc, tool_set, options);
    defer alloc.free(tools);
    return tool_projection.buildModelToolProjectionForSet(alloc, withTools(tool_set, tools), options);
}

fn swappedTools(
    alloc: std.mem.Allocator,
    tool_set: tool_set_contract.ToolSet,
    variant: ShellVariant,
) !?[]tool_dispatch.Tool {
    if (comptime !build_options.builtin_tools) return null;
    if (!variant.process_only and !variant.runner) return null;
    const shell_index = shellIndex(tool_set) orelse return null;
    const tools = try alloc.dupe(tool_dispatch.Tool, tool_set.registry.tools);
    tools[shell_index] = builtin_tools.shellSpecFor(variant);
    return tools;
}

fn shellIndex(tool_set: tool_set_contract.ToolSet) ?usize {
    for (tool_set.registry.tools, 0..) |tool, index| {
        if (tool.executor_kind == .terminal and std.mem.eql(u8, tool.name, "shell")) return index;
    }
    return null;
}

fn withTools(tool_set: tool_set_contract.ToolSet, tools: []const tool_dispatch.Tool) tool_set_contract.ToolSet {
    return .{
        .registry = .{ .tools = tools },
        .order = tool_set.order,
        .read_only_tool_names = tool_set.read_only_tool_names,
    };
}

fn hasProperty(function: model_tool_schema.FunctionSchema, name: []const u8) bool {
    return function.input_schema.hasProperty(name);
}
