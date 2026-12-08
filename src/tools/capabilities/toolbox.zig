const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const tool_presentation = @import("../../core/tooling/tool_presentation.zig");
const core_types = @import("../../core/shared/types.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const mcp_call_capability = @import("../../core/tooling/mcp_call_capability.zig");
const capability_retrieval = @import("../../core/tooling/capability_retrieval.zig");
const tool_mcp_runtime = @import("../../core/tooling/tool_mcp_runtime.zig");
const lexical_relevance = @import("../../core/shared/lexical_relevance.zig");
const capability_search_impl = @import("capability_search.zig");
const skill_impl = @import("../skills/skill.zig");
const skill_invocation = @import("../../core/skills/skill_invocation.zig");
const toolbox_core = @import("../../core/tooling/toolbox.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;

const Action = enum { open, run, search };

const Input = struct {
    action: Action,
    target: []u8,
    resource: ?[]u8 = null,
    offset: ?u64 = null,
    server: ?[]u8 = null,
    kind: ?toolbox_core.Kind = null,
    limit: usize = capability_retrieval.default_limit,
    cursor: ?[]u8 = null,
    arguments_json: []u8,

    fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.target);
        if (self.resource) |value| alloc.free(value);
        if (self.server) |value| alloc.free(value);
        if (self.cursor) |value| alloc.free(value);
        alloc.free(self.arguments_json);
        self.* = undefined;
    }
};

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn failure(alloc: Allocator, message: []const u8) Allocator.Error!tool_dispatch.DecodeResult {
    return .{ .failure = try alloc.dupe(u8, message) };
}

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.scratch_allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(ctx.allocator, "toolbox arguments must be valid JSON"),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return failure(ctx.allocator, "toolbox arguments must be an object");
    const args = parsed.value.object;

    var action: ?Action = null;
    var target: []const u8 = "";
    for ([_]Action{ .open, .run, .search }) |candidate| {
        const value = args.get(@tagName(candidate)) orelse continue;
        if (value != .string) return failure(ctx.allocator, "toolbox open, run, and search take a string");
        if (candidate != .search and std.mem.trim(u8, value.string, " \t\r\n").len == 0) return failure(ctx.allocator, "toolbox open and run must not be empty");
        if (action != null) return failure(ctx.allocator, "toolbox takes exactly one of open, run, or search");
        action = candidate;
        target = value.string;
    }
    const chosen = action orelse return failure(ctx.allocator, "toolbox needs one of open, run, or search");

    const resource_value = args.get("resource");
    if (resource_value) |value| {
        if (chosen != .open) return failure(ctx.allocator, "toolbox resource goes with open");
        if (value != .string or value.string.len == 0) return failure(ctx.allocator, "toolbox resource must be a file name inside the skill");
    }
    const server_value = args.get("server");
    if (server_value) |value| {
        if (chosen != .search) return failure(ctx.allocator, "toolbox server goes with search");
        if (value != .string or value.string.len == 0) return failure(ctx.allocator, "toolbox server must be an MCP server's name");
    }
    const offset_value = args.get("offset");
    if (offset_value) |value| {
        if (chosen != .open) return failure(ctx.allocator, "toolbox offset goes with open");
        if (value != .integer or value.integer < 0) return failure(ctx.allocator, "toolbox offset must be a non-negative integer");
    }
    var arguments_value = args.get("arguments");
    if (arguments_value) |value| {
        if (chosen != .run) return failure(ctx.allocator, "toolbox arguments go with run");
        arguments_value = (try toolbox_core.runArguments(parsed.arena.allocator(), value)) orelse
            return failure(ctx.allocator, "toolbox arguments must be an object");
    }
    var kind: ?toolbox_core.Kind = null;
    if (args.get("kind")) |value| {
        if (chosen != .open) return failure(ctx.allocator, "toolbox kind goes with open");
        if (value != .string) return failure(ctx.allocator, "toolbox kind must be skill, mcp_server, or tool");
        kind = std.meta.stringToEnum(toolbox_core.Kind, value.string) orelse
            return failure(ctx.allocator, "toolbox kind must be skill, mcp_server, or tool");
    }
    var limit: usize = capability_retrieval.default_limit;
    if (args.get("limit")) |value| {
        if (chosen != .search) return failure(ctx.allocator, "toolbox limit goes with search");
        if (value != .integer or value.integer < 1 or value.integer > capability_retrieval.max_limit) {
            return failure(ctx.allocator, std.fmt.comptimePrint("toolbox limit must be a whole number from 1 to {d}", .{capability_retrieval.max_limit}));
        }
        limit = @intCast(value.integer);
    }
    const cursor_value = args.get("cursor");
    if (cursor_value) |value| {
        if (chosen != .search) return failure(ctx.allocator, "toolbox cursor goes with search");
        if (value != .string or value.string.len == 0) return failure(ctx.allocator, "toolbox cursor must be an earlier search's next_cursor");
        if (server_value == null) return failure(ctx.allocator, "toolbox cursor goes with a search of one server: pass the same server again");
    }
    if (chosen == .search) {
        if (std.mem.trim(u8, target, " \t\r\n").len == 0) {
            if (server_value == null) return failure(ctx.allocator, "toolbox search needs what you are looking for. To list one MCP server's tools, give its name as server and leave search empty.");
            target = "";
        }
        _ = lexical_relevance.prepare(target) catch return failure(ctx.allocator, "toolbox search is too long");
    }

    const owned_target = try ctx.allocator.dupe(u8, target);
    errdefer ctx.allocator.free(owned_target);
    const resource = if (resource_value) |value| try ctx.allocator.dupe(u8, value.string) else null;
    errdefer if (resource) |value| ctx.allocator.free(value);
    const server = if (server_value) |value| try ctx.allocator.dupe(u8, value.string) else null;
    errdefer if (server) |value| ctx.allocator.free(value);
    const cursor = if (cursor_value) |value| try ctx.allocator.dupe(u8, value.string) else null;
    errdefer if (cursor) |value| ctx.allocator.free(value);
    const arguments_json = if (arguments_value) |value| arguments: {
        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer out.deinit();
        text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
        break :arguments try out.toOwnedSlice();
    } else try ctx.allocator.dupe(u8, "{}");
    errdefer ctx.allocator.free(arguments_json);

    const input = try ctx.allocator.create(Input);
    input.* = .{
        .action = chosen,
        .target = owned_target,
        .resource = resource,
        .offset = if (offset_value) |value| @intCast(value.integer) else null,
        .server = server,
        .kind = kind,
        .limit = limit,
        .cursor = cursor,
        .arguments_json = arguments_json,
    };
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    return switch (input.action) {
        .open => open(ctx, input),
        .run => run(ctx, input),
        .search => search(ctx, input),
    };
}

fn isSkillLocation(target: []const u8) bool {
    return std.mem.startsWith(u8, target, "skill:") or std.Io.Dir.path.isAbsolute(target);
}

fn hasSkill(ctx: tool_dispatch.DispatchContext, name: []const u8) bool {
    if (isSkillLocation(name)) return true;
    const locations = ctx.skill_locations orelse return false;
    for (locations.skills) |skill| {
        if (std.mem.eql(u8, skill.name, name)) return true;
    }
    return false;
}

const small_server_tools: usize = 10;
const small_server_bytes: usize = 8 * 1024;

fn open(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (input.kind) |kind| return switch (kind) {
        .skill => openSkillOrNothing(ctx, input),
        .tool => (try openTool(ctx, input)) orelse nothingNamed(ctx, "tool", input.target),
        .mcp_server => (try openServer(ctx, input)) orelse (try changedServer(ctx, input.target)) orelse nothingNamed(ctx, "MCP server", input.target),
    };
    if (hasSkill(ctx, input.target)) {
        if (alsoListedAs(ctx, input.target)) |other| return tool_dispatch.failureWithScalar(
            ctx,
            "{f} is in the toolbox menu as a skill and as {s}. Open it again with kind \"skill\" or kind \"{s}\".",
            .{ model_context_encoding.scalar(input.target), if (other == .mcp_server) "an MCP server" else "a tool", @tagName(other) },
        );
        return openSkillOrNothing(ctx, input);
    }
    if (try openTool(ctx, input)) |result| return result;
    if (try openServer(ctx, input)) |result| return result;
    if (try changedServer(ctx, input.target)) |result| return result;
    return openSkillOrNothing(ctx, input);
}

fn alsoListedAs(ctx: tool_dispatch.DispatchContext, name: []const u8) ?toolbox_core.Kind {
    if (isSkillLocation(name)) return null;
    for (ctx.toolbox_mcp_servers) |server| if (std.mem.eql(u8, server, name)) return .mcp_server;
    for (ctx.toolbox_behind) |tool| if (std.mem.eql(u8, tool, name)) return .tool;
    return null;
}

fn changedServer(ctx: tool_dispatch.DispatchContext, name: []const u8) Allocator.Error!?tool_dispatch.ToolResult {
    if (!tool_dispatch.mcpViewChanged(ctx)) return null;
    const listed = for (ctx.toolbox_mcp_servers) |server| {
        if (std.mem.eql(u8, server, name)) break true;
    } else false;
    if (!listed) return null;
    return try tool_dispatch.failureWithScalar(
        ctx,
        "MCP server {f} is not available to this work: {s}",
        .{ model_context_encoding.scalar(name), tool_mcp_runtime.servers_changed_reason },
    );
}

fn nothingNamed(ctx: tool_dispatch.DispatchContext, noun: []const u8, name: []const u8) Allocator.Error!tool_dispatch.ToolResult {
    return tool_dispatch.failureWithScalar(
        ctx,
        "No {s} named {f} is in the toolbox menu. Use toolbox search to find it.",
        .{ noun, model_context_encoding.scalar(name) },
    );
}

fn openTool(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const runner = ctx.toolbox_run orelse return null;
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const described = runner.describe(arena_state.allocator(), input.target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    const description = described orelse return null;
    switch (description) {
        .definition => |definition| {
            if (definition.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
            return .{ .success = try fmt_rt.allocPrint(
                ctx.allocator,
                "{s}\nRun it with toolbox run: \"{s}\" and arguments matching this schema.",
                .{ definition.json, input.target },
            ) };
        },
        .unavailable => |why| {
            if (why.display) |plain| {
                tool_dispatch.recordFailureDisplayOutput(ctx, try ctx.allocator.dupe(u8, plain));
            }
            return .{ .failure = try ctx.allocator.dupe(u8, why.model) };
        },
    }
}

fn openServer(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!?tool_dispatch.ToolResult {
    const capability = ctx.mcp_call_capability orelse return null;
    if (try smallServerTools(ctx, input.target)) |page| {
        defer ctx.allocator.free(page);
        return .{ .success = try fmt_rt.allocPrint(
            ctx.allocator,
            "Tools of MCP server {s}, each with its arguments:\n{s}\n" ++
                "Run one with toolbox run: its name and arguments matching its schema.",
            .{ input.target, page },
        ) };
    }
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const flag = ctx.cancel_flag orelse &cancel;
    const listed = capability.lookup(arena, .{ .list = input.target }, flag) catch |err| return try lookupError(ctx, input.target, err);
    if (listed.status != .ok) return null;
    return .{ .success = try fmt_rt.allocPrint(
        ctx.allocator,
        "Tools of MCP server {s}, one per line with what it does:\n{s}\n" ++
            "Search this server for the tools you need, with toolbox search and server \"{s}\", which gives their arguments. " ++
            "Then run one with toolbox run. Or open one tool by its name.",
        .{ input.target, std.mem.trimEnd(u8, listed.bytes, "\n"), input.target },
    ) };
}

fn smallServerTools(ctx: tool_dispatch.DispatchContext, server: []const u8) tool_dispatch.DispatchError!?[]u8 {
    const listed = for (ctx.toolbox_mcp_servers) |name| {
        if (std.mem.eql(u8, name, server)) break true;
    } else false;
    if (!listed) return null;
    const runtime_context = ctx.mcp_ctx orelse return null;
    const search_tools = ctx.mcp_search_tools orelse return null;
    const everything = lexical_relevance.prepare("") catch return null;
    var limits = ctx.context_limits;
    limits.mcp_search_result_bytes.value = .{ .bytes = @min(small_server_bytes, limits.mcp_search_result_bytes.effectiveBytes()) };
    var result = search_tools(runtime_context, ctx.allocator, .{
        .query = &everything,
        .kind = .mcp,
        .server = server,
        .limit = small_server_tools + 1,
        .load_schemas = false,
        .schemas_in_result = true,
    }, ctx.mcp_permission_rules, limits, ctx.mcp_access, ctx.cancel_flag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => return null,
    };
    defer result.deinit(ctx.allocator);
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    if (!try wholeWithArguments(arena_state.allocator(), result.model_output)) return null;
    if (result.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
    return try ctx.allocator.dupe(u8, result.model_output);
}

fn wholeWithArguments(arena: Allocator, page: []const u8) Allocator.Error!bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, page, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (parsed != .object) return false;
    if (parsed.object.get("state") != null or parsed.object.get("context_limit") != null) return false;
    const tools = parsed.object.get("tools") orelse return false;
    const total = parsed.object.get("total_matches") orelse return false;
    if (tools != .array or total != .integer) return false;
    if (tools.array.items.len == 0 or tools.array.items.len > small_server_tools) return false;
    if (total.integer != @as(i64, @intCast(tools.array.items.len))) return false;
    for (tools.array.items) |tool| {
        if (tool != .object or tool.object.get("arguments") == null) return false;
    }
    return true;
}

fn openSkillOrNothing(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const result = try openSkill(ctx, input);
    if (result != .failure or !skill_invocation.isNotFound(result.failure)) return result;
    result.deinit(ctx.allocator);
    return tool_dispatch.failureWithScalar(
        ctx,
        "Nothing named {f} is in the toolbox menu. Use toolbox search to find it.",
        .{model_context_encoding.scalar(input.target)},
    );
}

fn openSkill(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const location = try skillLocation(ctx, arena_state.allocator(), input);
    var args: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer args.deinit();
    writeSkillArgs(&args.writer, input, location) catch return error.OutOfMemory;
    const decoded = try skill_impl.decode(ctx, args.written());
    switch (decoded) {
        .failure => |reason| return .{ .failure = reason },
        .input => |skill_input| {
            defer skill_input.deinit(ctx.allocator);
            return skill_impl.call(ctx, skill_input);
        },
    }
}

fn skillLocation(ctx: tool_dispatch.DispatchContext, arena: Allocator, input: *const Input) Allocator.Error!?[]const u8 {
    if (input.offset != null) return null;
    if (ctx.context_limits.skill_chunk_bytes.source != .compiled_default) return null;
    if (isSkillLocation(input.target)) return input.target;
    const locations = ctx.skill_locations orelse return null;
    var found: ?[]const u8 = null;
    for (locations.skills) |skill| {
        if (!std.mem.eql(u8, skill.name, input.target)) continue;
        if (found != null) return null;
        found = skill.path;
    }
    return locations.locationOf(arena, found orelse return null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn writeSkillArgs(w: *std.Io.Writer, input: *const Input, location: ?[]const u8) std.Io.Writer.Error!void {
    try w.writeAll(if (location != null) "{\"location\":" else "{\"name\":");
    try text_utils.writeJsonCompact(location orelse input.target, w);
    if (input.resource) |resource| {
        try w.writeAll(",\"resource\":");
        try text_utils.writeJsonCompact(resource, w);
    }
    if (input.offset) |offset| try fmt_rt.print(w, ",\"offset\":{d}", .{offset});
    try w.writeByte('}');
}

fn run(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runner = ctx.toolbox_run orelse return tool_dispatch.failureWithScalar(
        ctx,
        "{f} can't run here: this host runs no tools through toolbox.",
        .{model_context_encoding.scalar(input.target)},
    );
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const why = runner.explainTexts(arena_state.allocator(), input.target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => return tool_dispatch.failureWithScalar(
            ctx,
            "{f} didn't run ({s}). Open it with toolbox to check its name and arguments, then run it again.",
            .{ model_context_encoding.scalar(input.target), @errorName(err) },
        ),
    };
    if (why.display) |plain| {
        tool_dispatch.recordFailureDisplayOutput(ctx, try ctx.allocator.dupe(u8, plain));
    }
    return .{ .failure = try ctx.allocator.dupe(u8, why.model) };
}

fn search(ctx: tool_dispatch.DispatchContext, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const prepared = lexical_relevance.prepare(input.target) catch
        return .{ .failure = try ctx.allocator.dupe(u8, "toolbox search is too long") };
    const found = try capability_search_impl.search(ctx, .{
        .query = &prepared,
        .kind = if (input.server == null) .all else .mcp,
        .server = input.server,
        .limit = input.limit,
        .cursor = input.cursor,
        .relevance_policy = .intent,
        .load_schemas = false,
        .schemas_in_result = true,
    });
    if (input.server != null) return found;
    const runner = ctx.toolbox_run orelse return found;
    const text = switch (found) {
        .success => |body| body,
        .failure, .rich => return found,
    };
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const matches = runner.searchBuiltins(arena, &prepared) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return found,
    };
    if (matches.len == 0) return found;
    const merged = (try withBuiltins(ctx.allocator, arena, text, matches, runner)) orelse return found;
    ctx.allocator.free(text);
    return .{ .success = merged };
}

fn withBuiltins(alloc: Allocator, arena: Allocator, result: []const u8, matches: []const tool_dispatch.ToolboxMatch, runner: tool_dispatch.ToolboxRun) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, result, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    var tools: std.json.Array = .init(arena);
    for (matches) |match| {
        var entry: std.json.ObjectMap = .empty;
        try entry.put(arena, "name", .{ .string = match.name });
        try entry.put(arena, "description", .{ .string = match.description });
        if (try builtinArguments(arena, runner, match.name)) |arguments| try entry.put(arena, "arguments", arguments);
        try tools.append(.{ .object = entry });
    }
    try parsed.object.put(arena, "tools", .{ .array = tools });
    for ([_][]const u8{ "counts", "total_matches" }) |field| {
        if (parsed.object.getPtr(field)) |counts| if (counts.* == .object) {
            try counts.object.put(arena, "tools", .{ .integer = @intCast(matches.len) });
        };
    }
    if (parsed.object.get("state")) |state| {
        if (state == .string and std.mem.eql(u8, state.string, "no_match")) _ = parsed.object.orderedRemove("state");
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    text_utils.writeJsonCompact(parsed, &out.writer) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn builtinArguments(arena: Allocator, runner: tool_dispatch.ToolboxRun, name: []const u8) Allocator.Error!?std.json.Value {
    const described = runner.describe(arena, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const definition = switch (described orelse return null) {
        .definition => |value| value,
        .unavailable => return null,
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, definition.json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    return parsed.object.get("inputSchema");
}

fn lookupError(ctx: tool_dispatch.DispatchContext, target: []const u8, err: anyerror) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => error.Cancelled,
        else => tool_dispatch.failureWithScalar(
            ctx,
            "fx couldn't look up {f} ({s}). Its MCP server may be starting, stopped, or signed out. Find it with toolbox search, or ask the user to check it with fx mcp.",
            .{ model_context_encoding.scalar(target), @errorName(err) },
        ),
    };
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    if (args.get("open") != null and (args.get("resource") != null or args.get("offset") != null)) {
        return skill_impl.presentation(args);
    }
    if (args.get("run")) |value| if (value == .string) {
        const mcp = core_types.isMcpToolName(value.string);
        return .{
            .activity_kind = if (mcp) .mcp else .write,
            .action_label = if (mcp) tool_presentation.mcp_running_label else "Running",
            .completed_action_label = if (mcp) tool_presentation.mcp_ran_label else "Ran",
            .label_arg_kind = .run,
            .label_arg_default = "tool",
        };
    };
    if (args.get("search")) |value| if (value == .string) {
        const lists = std.mem.trim(u8, value.string, " \t\r\n").len == 0 and args.get("server") != null;
        return .{
            .activity_kind = .read,
            .action_label = "Searching toolbox",
            .completed_action_label = "Searched toolbox",
            .label_arg_kind = if (lists) .server else .search,
            .label_arg_default = "toolbox",
        };
    };
    if (args.get("open")) |value| if (value == .string) return .{
        .activity_kind = .read,
        .action_label = "Opening",
        .completed_action_label = "Opened",
        .label_arg_kind = .open,
        .label_arg_default = "toolbox",
    };
    return null;
}

pub fn readsOnly(erased: tool_dispatch.ToolInput) bool {
    return erased.as(Input).action != .run;
}

pub fn isIrreversible(erased: tool_dispatch.ToolInput) bool {
    return erased.as(Input).action == .run;
}
