const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const builtin_skills = @import("../../builtins/skills.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    source: []u8,
    skill: ?[]u8,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.source);
        if (self.skill) |skill| alloc.free(skill);
        self.* = .{ .source = &.{}, .skill = null };
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.scratch_allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try ctx.allocator.dupe(u8, "install_skill arguments must be valid JSON") },
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try ctx.allocator.dupe(u8, "install_skill arguments must be an object") };
    }

    const source_value = parsed.value.object.get("source") orelse {
        return .{ .failure = try ctx.allocator.dupe(u8, "install_skill field \"source\" is required") };
    };
    if (source_value != .string) {
        return .{ .failure = try ctx.allocator.dupe(u8, "install_skill field \"source\" must be a string") };
    }

    const skill_value = parsed.value.object.get("skill");
    const skill: ?[]u8 = if (skill_value) |value| blk: {
        if (value != .string) {
            return .{ .failure = try ctx.allocator.dupe(u8, "install_skill field \"skill\" must be a string") };
        }
        break :blk try ctx.allocator.dupe(u8, value.string);
    } else null;
    errdefer if (skill) |owned| ctx.allocator.free(owned);

    const source = try ctx.allocator.dupe(u8, source_value.string);
    errdefer ctx.allocator.free(source);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .source = source, .skill = skill };

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    const output = executeFromSource(ctx.allocator, ctx.skills_dir, input.source, input.skill) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "install_skill failed: {s}", .{@errorName(err)}) },
    };
    return .{ .success = output };
}

pub fn matchesRunCommand(command: []const u8) bool {
    return builtin_skills.looksLikeInstallCommand(command);
}

pub fn executeRunCommand(
    ctx: tool_dispatch.DispatchContext,
    command: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const output = executeFromSource(ctx.allocator, ctx.skills_dir, command, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try tool_result_errors.formatToolExecutionErrorJson(
            ctx.allocator,
            "shell",
            err,
        ) },
    };
    return .{ .success = output };
}

pub fn execute(arena: Allocator, skills_dir: []const u8, args_json: []const u8) ![]u8 {
    if (skills_dir.len == 0) return fmt_rt.allocPrint(arena, "Skill installation is unavailable in this runtime.", .{});

    const args = try tool_args.parseToolArgsObject(arena, args_json);
    const source = try tool_args.requiredStringArg(args, "source");
    const filter = tool_args.optionalStringArg(args, "skill");
    return executeFromSource(arena, skills_dir, source, filter);
}

pub fn executeFromSource(alloc: Allocator, skills_dir: []const u8, source: []const u8, filter: ?[]const u8) ![]u8 {
    if (skills_dir.len == 0) return fmt_rt.allocPrint(alloc, "Skill installation is unavailable in this runtime.", .{});

    var result = try builtin_skills.installFromSource(alloc, skills_dir, source, filter);
    defer result.deinit(alloc);

    if (result.installed.items.len == 0) return formatNoMatchOutput(alloc, source);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try fmt_rt.print(&out.writer, "Installed {d} skill(s) into fx.\n", .{result.installed.items.len});
    for (result.installed.items) |name| {
        try out.writer.writeAll("- ");
        try model_context_encoding.writeScalar(&out.writer, name);
        try out.writer.writeByte('\n');
    }

    return try out.toOwnedSlice();
}

fn formatNoMatchOutput(alloc: Allocator, source: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    out.writer.writeAll("No matching skills were installed into fx from ") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(&out.writer, source) catch return error.OutOfMemory;
    out.writer.writeByte('.') catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}
