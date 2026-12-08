const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const toolbox = @import("toolbox.zig");
const profiles = @import("../profiles/profiles.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const permissions = @import("../permissions/permissions.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_set_contract = @import("tool_set.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Options = struct {
    permission_mode: types.PermissionMode = .auto,
    permission_rules: types.PermissionRuleSet = .{},
    subagent_available: bool = false,
    monitor_available: bool = false,
    subagent_profiles: []const profiles.Entry = &.{},
    behind_toolbox: []const []const u8 = &toolbox.default_behind,
};

const max_profile_description_bytes = 160;

const BuildKind = enum { full, read_only };

pub const EffectiveToolProjection = struct {
    advertised_names: []const []const u8,
    advertised_functions: []const model_tool_schema.FunctionSchema,
    custom_guidance: []u8,
    toolbox_builtins: []const []const u8,

    pub fn deinit(self: *EffectiveToolProjection, alloc: Allocator) void {
        alloc.free(self.advertised_names);
        alloc.free(self.toolbox_builtins);
        alloc.free(self.advertised_functions);
        alloc.free(self.custom_guidance);
        self.* = undefined;
    }
};

pub fn containsName(names: []const []const u8, expected: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, expected)) return true;
    return false;
}

pub fn buildModelToolProjectionForSet(alloc: Allocator, tool_set: tool_set_contract.ToolSet, options: Options) !EffectiveToolProjection {
    return buildToolProjection(alloc, tool_set, .full, options);
}

pub fn buildReadOnlyModelToolProjectionForSet(alloc: Allocator, tool_set: tool_set_contract.ToolSet, options: Options) !EffectiveToolProjection {
    return buildToolProjection(alloc, tool_set, .read_only, options);
}

fn buildToolProjection(alloc: Allocator, tool_set: tool_set_contract.ToolSet, kind: BuildKind, options: Options) !EffectiveToolProjection {
    var advertised_names: std.ArrayList([]const u8) = .empty;
    errdefer advertised_names.deinit(alloc);
    var advertised_functions: std.ArrayList(model_tool_schema.FunctionSchema) = .empty;
    errdefer advertised_functions.deinit(alloc);
    var guidance_out: std.Io.Writer.Allocating = .init(alloc);
    errdefer guidance_out.deinit();

    var first_custom_guidance = true;

    for (tool_set.order) |tool_name| {
        const tool = tool_set.registry.lookup(tool_name) orelse continue;
        try appendBuiltinTool(alloc, &advertised_names, &advertised_functions, &guidance_out.writer, &first_custom_guidance, tool.*, kind, tool_set, options);
    }

    if (kind == .full) {
        for (tool_set.registry.tools) |tool| {
            if (isCanonicalToolName(tool_set, tool.name)) continue;
            try appendBuiltinTool(alloc, &advertised_names, &advertised_functions, &guidance_out.writer, &first_custom_guidance, tool, kind, tool_set, options);
        }
    }

    const custom_guidance = try guidance_out.toOwnedSlice();
    errdefer alloc.free(custom_guidance);
    const names = try advertised_names.toOwnedSlice(alloc);
    errdefer alloc.free(names);
    const functions = try advertised_functions.toOwnedSlice(alloc);
    errdefer alloc.free(functions);
    const toolbox_builtins = try offeredBehindToolbox(alloc, tool_set, kind, options);
    return .{
        .advertised_names = names,
        .advertised_functions = functions,
        .custom_guidance = custom_guidance,
        .toolbox_builtins = toolbox_builtins,
    };
}

fn offeredBehindToolbox(alloc: Allocator, tool_set: tool_set_contract.ToolSet, kind: BuildKind, options: Options) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(alloc);
    for (options.behind_toolbox) |name| {
        const tool = tool_set.registry.lookup(name) orelse continue;
        if (builtinOffered(tool.*, kind, tool_set, options)) try names.append(alloc, name);
    }
    return names.toOwnedSlice(alloc);
}

fn builtinOffered(tool: tool_dispatch.Tool, kind: BuildKind, tool_set: tool_set_contract.ToolSet, options: Options) bool {
    if (!tool.model_visible) return false;
    if (!includeBuiltinForKind(tool.name, kind, tool_set)) return false;
    if (std.mem.eql(u8, tool.name, "subagent") and !options.subagent_available) return false;
    if (std.mem.eql(u8, tool.name, "monitor") and !options.monitor_available) return false;
    if (std.mem.eql(u8, tool.name, "vision")) return false;
    if (options.permission_mode != .yolo) {
        if (tool.provider_executed and !providerExecutionIsAllowed(tool.name, options.permission_rules)) return false;
        if (permissions.rulesHideTool(options.permission_rules, tool.name)) return false;
    }
    return true;
}
fn appendBuiltinTool(
    alloc: Allocator,
    advertised_names: *std.ArrayList([]const u8),
    advertised_functions: *std.ArrayList(model_tool_schema.FunctionSchema),
    guidance_writer: *std.Io.Writer,
    first_custom_guidance: *bool,
    tool: tool_dispatch.Tool,
    kind: BuildKind,
    tool_set: tool_set_contract.ToolSet,
    options: Options,
) !void {
    if (!builtinOffered(tool, kind, tool_set, options)) return;
    if (toolNameInSet(options.behind_toolbox, tool.name)) return;
    try advertised_names.append(alloc, tool.name);
    if (!tool.provider_executed and tool.write_provider_advertisement_fn == null) {
        try advertised_functions.append(alloc, tool.model_schema);
    }
    if (std.mem.eql(u8, tool.name, "subagent") and options.subagent_profiles.len > 0) {
        if (first_custom_guidance.*) {
            first_custom_guidance.* = false;
        } else {
            try guidance_writer.writeAll("\n\n");
        }
        try writeProfileGuidance(guidance_writer, options.subagent_profiles);
    }
    if (tool.write_provider_advertisement_fn != null) {
        if (first_custom_guidance.*) {
            first_custom_guidance.* = false;
        } else {
            try guidance_writer.writeAll("\n\n");
        }
        try guidance_writer.writeAll(tool.description);
    }
}

fn writeProfileGuidance(writer: *std.Io.Writer, entries: []const profiles.Entry) !void {
    try writer.writeAll("Agent profiles for the subagent tool's profile, a child's tools, permission mode, model, and prompt. Name one only when the task needs it; without one the child starts in the main profile and gets from you anything it leaves unset:");
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, profiles.main_name)) continue;
        try fmt_rt.print(writer, "\n- {s}", .{entry.name});
        switch (entry.source) {
            .project => try writer.writeAll(" (from this repository)"),
            .mod => if (entry.mod_name) |mod_name|
                try fmt_rt.print(writer, " (from mod {s})", .{mod_name})
            else
                try writer.writeAll(" (from a mod)"),
            .home, .builtin => {},
        }
        try writer.writeAll(": ");
        const shown = entry.description[0..@min(entry.description.len, max_profile_description_bytes)];
        for (shown) |byte| try writer.writeByte(if (byte < 0x20 or byte == 0x7f) ' ' else byte);
        if (entry.description.len > shown.len) try writer.writeAll("...");
    }
}

fn providerExecutionIsAllowed(tool_name: []const u8, rules: types.PermissionRuleSet) bool {
    const permission = permissions.permissionNameForTool(tool_name);
    return switch (permissions.ruleDecisionForPermissionPattern(rules, permission, tool_name, .none)) {
        .none, .allow => true,
        .ask, .deny => false,
    };
}

fn includeBuiltinForKind(tool_name: []const u8, kind: BuildKind, tool_set: tool_set_contract.ToolSet) bool {
    const names = builtinNamesForKind(kind, tool_set) orelse return true;
    return toolNameInSet(names, tool_name);
}

fn builtinNamesForKind(kind: BuildKind, tool_set: tool_set_contract.ToolSet) ?[]const []const u8 {
    return switch (kind) {
        .full => null,
        .read_only => tool_set.read_only_tool_names,
    };
}

fn toolNameInSet(names: []const []const u8, needle: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, needle)) return true;
    }
    return false;
}

fn isCanonicalToolName(tool_set: tool_set_contract.ToolSet, name: []const u8) bool {
    for (tool_set.order) |tool_name| {
        if (std.mem.eql(u8, tool_name, name)) return true;
    }
    return false;
}
