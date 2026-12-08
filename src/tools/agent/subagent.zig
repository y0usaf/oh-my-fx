const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const model_contract = @import("../../core/subagent/model_contract.zig");
const refusal = @import("../../core/subagent/refusal.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    request: model_contract.Request,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        self.request.deinit(alloc);
        self.* = undefined;
    }
};

const DecodeError = error{
    OutOfMemory,
    InvalidFieldType,
    MissingField,
    UnknownField,
    ConflictingFields,
    InvalidEnum,
};

pub const message_fields = [_][]const u8{ "action", "agent", "instructions", "message", "report", "model", "effort", "profile" };
pub const wait_fields = [_][]const u8{ "action", "agent" };
pub const status_fields = [_][]const u8{ "action", "agent" };
pub const stop_fields = [_][]const u8{ "action", "agent" };
pub const close_fields = [_][]const u8{ "action", "agent", "agents" };
pub const approve_fields = [_][]const u8{ "action", "agent" };
pub const deny_fields = [_][]const u8{ "action", "agent", "message" };

const Problem = struct {
    field: []const u8 = "",
    action: []const u8 = "",
};

pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refused(ctx, .invalid_json),
    };
    defer parsed.deinit();

    var problem: Problem = .{};
    const request_input = parseRoot(arena, parsed.value, &problem) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("subagent", "request decode rejected code={s} field={s}", .{ decodeErrorCode(err), problem.field });
        const correction = try problemText(arena, err, problem);
        return try decodeFailure(ctx, decodeErrorCode(err), correction);
    };
    const request = model_contract.validateRequest(ctx.allocator, request_input) catch |err| {
        const refused_with = try refusal.fromValidation(err);
        debug_trace.logf("subagent", "request validation rejected code={s}", .{refused_with.code()});
        return refused(ctx, refused_with);
    };
    errdefer {
        var owned = request;
        owned.deinit(ctx.allocator);
    }

    const input = try ctx.allocator.create(Input);
    input.* = .{ .request = request };
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn decodeFailure(
    ctx: tool_dispatch.DispatchContext,
    code: []const u8,
    correction: []const u8,
) !tool_dispatch.DecodeResult {
    return .{ .failure = try model_contract.encodeResultAlloc(ctx.allocator, .{
        .ok = false,
        .result = correction,
        .error_code = code,
    }) };
}

fn refused(ctx: tool_dispatch.DispatchContext, why: refusal.Refusal) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    return .{ .failure = try why.body(ctx.allocator) };
}

fn problemText(arena: Allocator, err: DecodeError, problem: Problem) Allocator.Error![]const u8 {
    const fields = "message takes agent, message, instructions, report, model, effort, and profile; wait and status take an optional agent; stop and approve take agent; close takes agent or agents; deny takes agent and an optional message.";
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidEnum => "action must be \"message\", \"wait\", \"status\", \"stop\", \"close\", \"approve\", or \"deny\".",
        error.MissingField => if (std.mem.eql(u8, problem.field, "action"))
            "action is required: \"message\" with agent and message, \"wait\", \"status\", or \"stop\" or \"close\" or \"approve\" or \"deny\" with agent."
        else if (std.mem.eql(u8, problem.action, "stop"))
            "stop needs agent."
        else if (std.mem.eql(u8, problem.action, "close"))
            "close needs agent or agents."
        else if (std.mem.eql(u8, problem.action, "approve"))
            "approve needs agent."
        else if (std.mem.eql(u8, problem.action, "deny"))
            "deny needs agent."
        else
            "message needs agent and message.",
        error.UnknownField => if (problem.action.len == 0)
            try fmt_rt.allocPrint(arena, "{s} cannot sit beside request. Put every field at the top level without request.", .{problem.field})
        else
            try fmt_rt.allocPrint(arena, "{s} does not apply to {s}. " ++ fields, .{ problem.field, problem.action }),
        error.ConflictingFields => "close takes either agent or agents, not both.",
        error.InvalidFieldType => if (problem.field.len == 0)
            "subagent arguments must be a JSON object."
        else if (std.mem.eql(u8, problem.field, "request"))
            "request must be an object. Put the fields at the top level instead."
        else if (std.mem.eql(u8, problem.field, "agents"))
            "agents must be a list of strings."
        else
            try fmt_rt.allocPrint(arena, "{s} must be a string.", .{problem.field}),
    };
}

fn decodeErrorCode(err: DecodeError) []const u8 {
    return switch (err) {
        error.OutOfMemory => unreachable,
        error.InvalidFieldType => "invalid_field_type",
        error.MissingField => "missing_field",
        error.UnknownField => "unknown_field",
        error.ConflictingFields => "conflicting_fields",
        error.InvalidEnum => "invalid_enum",
    };
}

fn parseRoot(arena: Allocator, value: std.json.Value, problem: *Problem) DecodeError!model_contract.RequestInput {
    const root = try objectValue(value);
    const request = if (root.get("request")) |request_value| blk: {
        try rejectUnknown(root, &.{"request"}, problem);
        problem.field = "request";
        const object = try objectValue(request_value);
        problem.field = "";
        break :blk object;
    } else root;
    const action = try requiredString(request, "action", problem);

    if (std.mem.eql(u8, action, "message")) {
        problem.action = "message";
        try rejectOutsideAction(request, &message_fields, problem);
        return .{ .message = .{
            .agent = try requiredString(request, "agent", problem),
            .instructions = try optionalFilledString(request, "instructions", problem),
            .message = try requiredString(request, "message", problem),
            .report = try optionalFilledString(request, "report", problem),
            .model = try optionalFilledString(request, "model", problem),
            .effort = try optionalFilledString(request, "effort", problem),
            .profile = try optionalFilledString(request, "profile", problem),
        } };
    }
    if (std.mem.eql(u8, action, "wait")) {
        problem.action = "wait";
        try rejectOutsideAction(request, &wait_fields, problem);
        if (try optionalFilledString(request, "agent", problem)) |agent| {
            debug_trace.logf(
                "subagent",
                "wait ignored agent=\"{f}\": wait returns the next report from any subagent",
                .{std.zig.fmtString(agent)},
            );
        }
        return .wait;
    }
    if (std.mem.eql(u8, action, "status")) {
        problem.action = "status";
        try rejectOutsideAction(request, &status_fields, problem);
        return .{ .status = .{ .agent = try optionalFilledString(request, "agent", problem) } };
    }
    if (std.mem.eql(u8, action, "stop")) {
        problem.action = "stop";
        try rejectOutsideAction(request, &stop_fields, problem);
        return .{ .stop = .{ .agent = try requiredString(request, "agent", problem) } };
    }
    if (std.mem.eql(u8, action, "close")) {
        problem.action = "close";
        try rejectOutsideAction(request, &close_fields, problem);
        const has_agent = request.get("agent") != null;
        const has_agents = request.get("agents") != null;
        if (has_agent and has_agents) {
            problem.field = "agents";
            return error.ConflictingFields;
        }
        if (has_agents) {
            problem.field = "agents";
            const raw_agents = request.get("agents").?;
            if (raw_agents != .array) return error.InvalidFieldType;
            const items = raw_agents.array.items;
            const names = try arena.alloc([]const u8, items.len);
            for (items, names) |item, *out| {
                out.* = try stringValue(item);
            }
            return .{ .close = .{ .agents = names } };
        }
        return .{ .close = .{ .agent = try requiredString(request, "agent", problem) } };
    }
    if (std.mem.eql(u8, action, "approve")) {
        problem.action = "approve";
        try rejectOutsideAction(request, &approve_fields, problem);
        return .{ .approve = .{ .agent = try requiredString(request, "agent", problem) } };
    }
    if (std.mem.eql(u8, action, "deny")) {
        problem.action = "deny";
        try rejectOutsideAction(request, &deny_fields, problem);
        return .{ .deny = .{
            .agent = try requiredString(request, "agent", problem),
            .message = try optionalFilledString(request, "message", problem),
        } };
    }
    return error.InvalidEnum;
}

fn objectValue(value: std.json.Value) DecodeError!std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidFieldType;
}

fn stringValue(value: std.json.Value) DecodeError![]const u8 {
    return if (value == .string) value.string else error.InvalidFieldType;
}

fn requiredString(
    object: std.json.ObjectMap,
    key: []const u8,
    problem: *Problem,
) DecodeError![]const u8 {
    problem.field = key;
    const value = object.get(key) orelse return error.MissingField;
    return stringValue(value);
}

fn optionalString(
    object: std.json.ObjectMap,
    key: []const u8,
    problem: *Problem,
) DecodeError!?[]const u8 {
    problem.field = key;
    const value = object.get(key) orelse return null;
    return try stringValue(value);
}

fn optionalFilledString(
    object: std.json.ObjectMap,
    key: []const u8,
    problem: *Problem,
) DecodeError!?[]const u8 {
    const text = try optionalString(object, key, problem) orelse return null;
    return if (tool_args.isEmptyArgumentValue(.{ .string = text })) null else text;
}

fn rejectUnknown(
    object: std.json.ObjectMap,
    allowed: []const []const u8,
    problem: *Problem,
) DecodeError!void {
    var fields = object.iterator();
    while (fields.next()) |entry| {
        if (listsField(allowed, entry.key_ptr.*)) continue;
        problem.field = entry.key_ptr.*;
        return error.UnknownField;
    }
}

fn rejectOutsideAction(
    request: std.json.ObjectMap,
    allowed: []const []const u8,
    problem: *Problem,
) DecodeError!void {
    var fields = request.iterator();
    while (fields.next()) |entry| {
        const name = entry.key_ptr.*;
        if (listsField(allowed, name)) continue;
        if (listsField(message_fields[1..], name) and tool_args.isEmptyArgumentValue(entry.value_ptr.*)) continue;
        problem.field = name;
        return error.UnknownField;
    }
}

fn listsField(names: []const []const u8, name: []const u8) bool {
    for (names) |listed| {
        if (std.mem.eql(u8, listed, name)) return true;
    }
    return false;
}

pub fn validate(
    _: tool_dispatch.DispatchContext,
    _: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const provider = ctx.subagent_provider orelse {
        const unavailable: refusal.Refusal = .host_unavailable;
        const body = try unavailable.body(ctx.allocator);
        return .{ .failure = body };
    };
    const request = &erased.as(Input).request;
    debug_trace.logf(
        "subagent",
        "request accepted action={s} agent={s} model_override={s} effort_override={s}",
        .{
            @tagName(request.action()),
            request.agentName() orelse "none",
            request.override().model orelse "none",
            if (request.override().effort) |effort| effort.label() else "none",
        },
    );
    const result = try provider.execute(
        ctx.allocator,
        request,
        ctx.tool_call_id,
    );
    if (result.started) tool_dispatch.reportToolResultMemory(ctx, .{ .subagent_started = true });
    return switch (result.status) {
        .success => .{ .success = result.body },
        .failure => .{ .failure = result.body },
    };
}

pub fn readsOnly(erased: tool_dispatch.ToolInput) bool {
    return switch (erased.as(Input).request) {
        .wait, .status => true,
        .message, .stop, .close, .approve, .deny => false,
    };
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}
