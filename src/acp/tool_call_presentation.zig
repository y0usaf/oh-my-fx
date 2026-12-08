const std = @import("std");
const toolbox = @import("../core/tooling/toolbox.zig");
const acp_types = @import("types.zig");
const server = @import("server.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tool_presentation = @import("../core/tooling/tool_presentation.zig");
const tool_result_errors = @import("../core/tooling/tool_result_errors.zig");
const tool_set_contract = @import("../core/tooling/tool_set.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const builtin_tools = @import("../builtins/tools.zig");
const host_target = @import("../core/hosts/target.zig");
const types = @import("../core/shared/types.zig");
const catalog_state = @import("../core/mcp/catalog_state.zig");
const json_decode = @import("../core/shared/json_decode.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;

pub fn acpToolName(tool_name: []const u8) []const u8 {
    return if (tool_presentation.isProviderSearchAlias(tool_name)) "web_search" else tool_name;
}

pub fn mapToolKind(tool_name: []const u8) acp_types.ToolCallKind {
    if (tool_presentation.isProviderSearchAlias(tool_name)) return .search;
    if (std.mem.eql(u8, tool_name, "glob_files")) return .read;
    if (std.mem.eql(u8, tool_name, "grep_files")) return .search;
    if (std.mem.eql(u8, tool_name, "read_file")) return .read;
    if (std.mem.eql(u8, tool_name, "web_fetch")) return .fetch;
    if (std.mem.eql(u8, tool_name, "web_search")) return .search;
    if (std.mem.eql(u8, tool_name, "write_file")) return .edit;
    if (std.mem.eql(u8, tool_name, "edit_file")) return .edit;
    if (std.mem.eql(u8, tool_name, "shell")) return .execute;
    if (std.mem.eql(u8, tool_name, "terminal")) return .execute;
    if (std.mem.eql(u8, tool_name, "run_command")) return .execute;
    if (std.mem.eql(u8, tool_name, "install_skill")) return .other;
    return .other;
}

pub fn describeToolTitle(registry: tool_dispatch.Registry, arena: Allocator, call: ToolCall) ![]const u8 {
    if (registry.lookup(call.name)) |tool| {
        if (try tool_presentation.formatSubagentPlainAction(arena, call, .identity)) |title| return title;
        if (tool.executor_kind == .read_tool_result) {
            return tool_presentation.formatPlainAction(arena, .{ .tool_registry = registry, .call = call });
        }
    }
    if (tool_presentation.isProviderSearchAlias(call.name)) {
        return tool_presentation.formatPlainAction(arena, .{
            .tool_registry = registry,
            .call = call,
        });
    }
    if (tool_dispatch.toolCallPresentation(registry, call)) |presentation| {
        return arena.print("{s}", .{presentation.action_label});
    }
    return arena.print("{s}", .{call.name});
}

pub fn shownCall(arena: Allocator, call: ToolCall) Allocator.Error!ToolCall {
    const run = (try toolbox.carriedCall(arena, call.name, call.arguments_json)) orelse return call;
    var shown = call;
    shown.name = run.name;
    shown.arguments_json = run.arguments_json;
    return shown;
}

pub const ToolCallPresentation = struct {
    title: []const u8,
    meta: acp_types.ToolCallMeta,
};

pub fn describeToolCall(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
    mcp_identity: ?catalog_state.ToolIdentity,
) Allocator.Error!ToolCallPresentation {
    if (registry.lookup(call.name)) |tool| {
        return .{
            .title = try describeTitleOrGeneric(registry, arena, call),
            .meta = .{ .internal = tool.internal },
        };
    }
    if (mcp_identity) |identity| {
        return .{
            .title = identity.title orelse identity.tool,
            .meta = .{ .mcp = .{ .server = identity.server, .tool = identity.tool } },
        };
    }
    return .{ .title = try describeTitleOrGeneric(registry, arena, call), .meta = .{} };
}

fn describeTitleOrGeneric(registry: tool_dispatch.Registry, arena: Allocator, call: ToolCall) Allocator.Error![]const u8 {
    return describeToolTitle(registry, arena, call) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "Tool call",
    };
}

pub fn activeToolSet(state: *const server.ServerState) tool_set_contract.ToolSet {
    if (state.host_tools.tools.len > 0) return state.host_tools.toolSet();
    if (comptime host_target.is_wasm) return tool_set_contract.empty;
    return if (state.cfg.allowsNativeTools()) builtin_tools.advertisement_set else tool_set_contract.empty;
}

pub fn activeToolRegistry(state: *const server.ServerState) tool_dispatch.Registry {
    return activeToolSet(state).registry;
}

const ShellResultView = struct {
    state: []const u8,
    output_delta: []const u8,
    output_truncated: bool = false,
    notice: ?[]const u8 = null,
};

const shell_output_cut_marker = "... output truncated ...";

pub fn shellUpdateContentText(
    alloc: Allocator,
    tool_name: []const u8,
    output: []const u8,
) Allocator.Error!?[]u8 {
    if (!std.mem.eql(u8, tool_name, "shell")) return null;
    const parsed = json_decode.parseFromSlice(
        ShellResultView,
        alloc,
        output,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const view = parsed.value;
    const preview = toolUpdateContentText(false, view.output_delta);
    const cut = preview.ptr == view.output_delta.ptr and
        (view.output_truncated or preview.len < view.output_delta.len);
    const marker_break: []const u8 = if (cut and preview.len > 0 and preview[preview.len - 1] != '\n') "\n" else "";
    return try std.mem.concat(alloc, u8, &.{
        view.notice orelse "",
        if (view.notice != null) "\n" else "",
        preview,
        marker_break,
        if (cut) shell_output_cut_marker else "",
    });
}

pub fn toolUpdateContentText(is_failure: bool, output: []const u8) []const u8 {
    if (!text_utils.isModelSafeText(output)) {
        debug_trace.logf(
            "acp",
            "tool update omitted binary or non-utf8 output bytes={d}",
            .{output.len},
        );
        return "binary or non-utf8 tool output omitted";
    }
    if (is_failure and
        (tool_result_errors.isToolPermissionDeniedOutput(output) or
            tool_result_errors.isToolReviewHeldOutput(output)))
    {
        return output;
    }
    return text_utils.utf8PrefixByBytes(output, 200);
}
