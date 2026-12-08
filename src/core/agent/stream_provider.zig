const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const observation = @import("runtime/observation.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const image_attachments = @import("../images/image_attachments.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const request_deadlines = @import("../../gateway/request_deadlines.zig");

const Allocator = std.mem.Allocator;

pub const StreamCallback = *const fn (ctx: *anyopaque, chunk: []const u8) void;
pub const ToolInputProgressCallback = *const fn (ctx: *anyopaque, id: []const u8, arguments: []const u8) void;
pub const ToolStartCallback = *const fn (
    ctx: *anyopaque,
    tool_id: []const u8,
    tool_name: []const u8,
    label_value: ?[]const u8,
    arguments_json: ?[]const u8,
) void;

pub const Event = union(enum) {
    content_delta: []const u8,
    reasoning_delta: []const u8,
    tool_started: struct {
        id: []const u8,
        name: []const u8,
        label: ?[]const u8 = null,
        arguments_json: ?[]const u8 = null,
    },
    tool_input_delta: []const u8,
    tool_input_progress: struct {
        id: []const u8,
        arguments: []const u8,
    },
};

pub const EventSink = struct {
    context: *anyopaque,
    emit_fn: *const fn (context: *anyopaque, event: Event) void,

    pub fn emit(self: EventSink, event: Event) void {
        self.emit_fn(self.context, event);
    }

    pub fn onContentChunk(context: *anyopaque, chunk: []const u8) void {
        fromContext(context).emit(.{ .content_delta = chunk });
    }

    pub fn onReasoningChunk(context: *anyopaque, chunk: []const u8) void {
        fromContext(context).emit(.{ .reasoning_delta = chunk });
    }

    pub fn onToolInputChunk(context: *anyopaque, chunk: []const u8) void {
        fromContext(context).emit(.{ .tool_input_delta = chunk });
    }

    pub fn onToolInputProgress(context: *anyopaque, id: []const u8, arguments: []const u8) void {
        fromContext(context).emit(.{ .tool_input_progress = .{ .id = id, .arguments = arguments } });
    }

    pub fn onToolStart(
        context: *anyopaque,
        id: []const u8,
        name: []const u8,
        label: ?[]const u8,
        arguments_json: ?[]const u8,
    ) void {
        fromContext(context).emit(.{ .tool_started = .{ .id = id, .name = name, .label = label, .arguments_json = arguments_json } });
    }

    fn fromContext(context: *anyopaque) *EventSink {
        return @ptrCast(@alignCast(context));
    }
};

pub const Admission = struct {
    context: ?*anyopaque = null,
    admit_fn: ?*const fn (context: *anyopaque) anyerror!void = null,

    pub fn admit(self: Admission) !void {
        const admit_fn = self.admit_fn orelse return error.ProviderAdmissionMissing;
        try admit_fn(self.context orelse return error.ProviderAdmissionMissing);
    }
};

pub const DeliveryCertainty = struct {
    state: std.atomic.Value(State) = .init(.definitely_unsent),

    pub const State = enum(u8) {
        definitely_unsent,
        possibly_sent,
    };

    pub fn init() DeliveryCertainty {
        return .{};
    }

    pub fn markPossiblySent(self: *DeliveryCertainty) void {
        self.state.store(.possibly_sent, .seq_cst);
    }

    pub fn load(self: *const DeliveryCertainty) State {
        return self.state.load(.seq_cst);
    }
};

pub const ProviderAttemptOwner = enum {
    transport,
    agent,
};

pub const NetworkFailureCause = enum {
    transport_interrupted,
    connectivity_lost,
    stream_stalled,
    unreadable_reply,
    unnamed_os_error,
};

pub const NetworkFailureEvidence = struct {
    cause: NetworkFailureCause,
    delivery: DeliveryCertainty.State,
};

pub const ExpiredWait = struct {
    wait: request_deadlines.Wait,
    connection: []const u8,
    bound_ms: u64,
};

pub const AttemptEvidence = struct {
    provider_admitted: bool = false,
    network_failure: ?NetworkFailureEvidence = null,
    expired_wait: ?ExpiredWait = null,
};

pub fn expiredWaitCause(buf: []u8, expired: ExpiredWait) ?[]const u8 {
    if (expired.wait != .awaiting_head) return null;
    var bound_buf: [32]u8 = undefined;
    const bound = if (expired.bound_ms % 1000 == 0)
        fmt_rt.bufPrint(&bound_buf, "{d} s", .{expired.bound_ms / 1000}) catch return null
    else
        fmt_rt.bufPrint(&bound_buf, "{d} ms", .{expired.bound_ms}) catch return null;
    return fmt_rt.bufPrint(
        buf,
        "{s} did not send a first response within {s}; raise {s}",
        .{ expired.connection, bound, expired.wait.setting() },
    ) catch null;
}

pub fn expiredWaitDiagnostic(expired: ExpiredWait) ?types.ModelFailureDiagnostic {
    var cause_buf: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
    const cause = expiredWaitCause(&cause_buf, expired) orelse return null;
    var text_buf: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
    const text = fmt_rt.bufPrint(&text_buf, "{s} for this connection in settings", .{cause}) catch return null;
    return types.ModelFailureDiagnostic.init(text);
}

pub const CooperativePulse = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) anyerror!void,

    pub fn pulse(self: CooperativePulse) anyerror!void {
        try self.run(self.ctx);
    }
};

pub const VisionMode = enum {
    unavailable,
    optional,
    required,
};

pub const BuildBudget = struct {
    deadline: ?std.Io.Clock.Timestamp = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const StructuredResponseFormat = struct {
    name: []const u8,
    description: []const u8,
    schema: std.json.Value,
};

pub const DynamicFunctionTool = struct {
    name: []const u8,
    description: []const u8,
    input_schema: std.json.Value,
    mcp_binding: ?types.McpToolBinding = null,
};

pub const ToolSelection = struct {
    registry: tool_dispatch.Registry = .{},
    advertised_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    additional_functions: []const model_tool_schema.FunctionSchema = &.{},
    selected_dynamic: []const DynamicFunctionTool = &.{},

    pub fn advertisedFunction(self: ToolSelection, name: []const u8) ?model_tool_schema.FunctionSchema {
        for (self.advertised_functions) |function| {
            if (std.mem.eql(u8, function.name, name)) return function;
        }
        return null;
    }
};

pub const CredentialLease = types.CredentialLease;

pub const RequestData = struct {
    model: []const u8,
    instructions: []const types.ChatMessage = &.{},
    messages: []const types.ChatMessage,
    current_turn_messages: []const types.ChatMessage = &.{},
    tools: ToolSelection = .{},
    tool_choice: types.ToolChoice,
    vision_mode: VisionMode = .unavailable,
    provider_options: model_capabilities.ResolvedProviderOptions,
    max_output_tokens: ?u32 = null,
    budget: ?BuildBudget = null,
    verified_images: ?[]const image_attachments.VerifiedSnapshot = null,
    response_format: ?StructuredResponseFormat = null,

    pub fn validatePrompt(self: RequestData) error{InvalidProviderPrompt}!void {
        try validate_prompt_lanes(self.instructions, self.messages);
    }
};

pub fn validate_prompt_lanes(
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
) error{InvalidProviderPrompt}!void {
    for (instructions) |instruction| {
        if (instruction.role != .system or
            instruction.content == null or
            instruction.images.len != 0 or
            instruction.tool_call_id != null or
            instruction.tool_name != null or
            instruction.tool_calls.len != 0 or
            instruction.provider_replay != null or
            instruction.tool_result_status != null or
            instruction.tool_result_memory != null or
            instruction.permission_feedback or
            instruction.context_note)
        {
            return error.InvalidProviderPrompt;
        }
    }
    for (messages) |message| {
        if (message.role == .system or message.context_note) return error.InvalidProviderPrompt;
    }
}

pub fn carryContextNotes(arena: Allocator, messages: []const types.ChatMessage) Allocator.Error![]const types.ChatMessage {
    const changes = for (messages) |message| {
        if (message.context_note) break true;
        if (message.role == .tool) if (message.content) |content| if (model_context_encoding.hasCarriedTag(content)) break true;
    } else false;
    if (!changes) return messages;
    var carried: std.ArrayList(types.ChatMessage) = try .initCapacity(arena, messages.len);
    var carrier: ?usize = null;
    for (messages) |message| {
        if (message.context_note) {
            const index = carrier orelse joins: {
                if (carried.items.len > 0) {
                    const previous = carried.items[carried.items.len - 1];
                    if (previous.role == .user and !previous.permission_feedback) break :joins carried.items.len - 1;
                }
                const bytes = if (message.content) |content| content.len else 0;
                debug_trace.logf("agent", "context_note_sent_alone reason=no_tool_result_or_user_message_before_it bytes={d}", .{bytes});
                carried.appendAssumeCapacity(.{ .role = .user, .content = message.content });
                continue;
            };
            const result = &carried.items[index];
            const note = message.content orelse "";
            result.content = if (result.content) |output| try std.mem.concat(arena, u8, &.{ output, "\n\n", note }) else note;
            continue;
        }
        var sent = message;
        if (message.role == .tool) {
            if (message.content) |content| sent.content = try model_context_encoding.escapeCarried(arena, content);
            carrier = carried.items.len;
        } else if (!(message.role == .user and message.permission_feedback)) {
            carrier = null;
        }
        carried.appendAssumeCapacity(sent);
    }
    return carried.items;
}

pub const AgentTrace = struct {
    kind: Kind,
    parent_session_id: ?[]const u8 = null,

    pub const Kind = enum { main, subagent };
};

pub const ModelRequest = struct {
    observer: ?*observation.Observer = null,
    parent_call_id: ?[]const u8 = null,
    purpose: observation.ModelPurpose = .agent,
    credential: types.CredentialLease,
    session_id: ?[]const u8 = null,
    agent_trace: ?AgentTrace = null,
    model: []const u8,
    retry_count: usize,
    instructions: []const types.ChatMessage = &.{},
    messages: []const types.ChatMessage,
    current_turn_messages: []const types.ChatMessage = &.{},
    tools: ToolSelection = .{},
    tool_choice: types.ToolChoice,
    vision_mode: VisionMode = .unavailable,
    provider_options: model_capabilities.ResolvedProviderOptions,
    max_output_tokens: ?u32 = null,
    budget: ?BuildBudget = null,
    verified_images: ?[]const image_attachments.VerifiedSnapshot = null,
    response_format: ?StructuredResponseFormat = null,
    prepared_request_body: ?[]const u8 = null,
    trace_ctx: debug_trace.TraceContext,
    content_capture_limit: ?usize,
    deadline: ?std.Io.Clock.Timestamp = null,
    cooperative_pulse: ?CooperativePulse = null,
    delivery: *DeliveryCertainty,
    attempt_evidence: *AttemptEvidence,
    events: EventSink,
    admission: Admission = .{},
    cancel_flag: *std.atomic.Value(bool),
    provider_attempt_owner: ProviderAttemptOwner = .transport,

    pub fn data(self: ModelRequest) RequestData {
        return .{
            .model = self.model,
            .instructions = self.instructions,
            .messages = self.messages,
            .current_turn_messages = self.current_turn_messages,
            .tools = self.tools,
            .tool_choice = self.tool_choice,
            .vision_mode = self.vision_mode,
            .provider_options = self.provider_options,
            .max_output_tokens = self.max_output_tokens,
            .budget = self.budget,
            .verified_images = self.verified_images,
            .response_format = self.response_format,
        };
    }
};

pub const ResultOwnership = enum {
    borrowed,
    owned,
};

pub const FailureKind = enum {
    invalid_request,
    unauthorized,
    forbidden,
    request_too_large,
    rate_limited,
    quota_exhausted,
    server_error,
    bad_gateway,
    unavailable,
    gateway_timeout,
    provider_error,

    pub fn fromHttpStatus(status: std.http.Status) FailureKind {
        return switch (status) {
            .bad_request => .invalid_request,
            .unauthorized => .unauthorized,
            .forbidden => .forbidden,
            .payload_too_large => .request_too_large,
            .too_many_requests => .rate_limited,
            .internal_server_error => .server_error,
            .bad_gateway => .bad_gateway,
            .service_unavailable => .unavailable,
            .gateway_timeout => .gateway_timeout,
            else => if (types.isRetryableServerStatus(@backingInt(status))) .server_error else .provider_error,
        };
    }
};

pub const FailureDiagnostics = struct {
    schema: ?[]u8 = null,
    request_shape: ?[]u8 = null,
};

pub const Completed = struct {
    completion: types.ModelCompletion = .{},
    ownership: ResultOwnership = .borrowed,
};

pub const Failure = struct {
    kind: FailureKind,
    daily_limit: bool = false,
    needs_account_change: bool = false,
    detail: ?[]u8 = null,
    interactive_detail: ?[]u8 = null,
    diagnostics: FailureDiagnostics = .{},
    retry_after_seconds: ?u64 = null,
    http_status: ?std.http.Status = null,
    renews_credential_on_replay: bool = false,
    ownership: ResultOwnership = .borrowed,
};

pub fn isContextOverflow(failure: Failure) bool {
    if (failure.kind == .request_too_large) return true;
    if (failure.kind != .invalid_request) return false;
    const detail = failure.detail orelse return false;
    inline for (.{
        "context_length_exceeded",
        "exceeds the context window",
        "exceeded the context window",
        "maximum context length",
        "maximum prompt length",
        "input is too long",
        "prompt is too long",
        "too many input tokens",
    }) |needle| {
        if (text_utils.containsIgnoreCase(detail, needle)) return true;
    }
    return false;
}

pub const Result = union(enum) {
    completed: Completed,
    failed: Failure,

    pub fn dupe(self: Result, alloc: Allocator) Allocator.Error!Result {
        switch (self) {
            .failed => |failure| {
                var copy = Result{ .failed = failure };
                copy.failed.ownership = .owned;
                copy.failed.detail = null;
                copy.failed.interactive_detail = null;
                copy.failed.diagnostics = .{};
                errdefer copy.deinit(alloc);
                if (failure.detail) |value| copy.failed.detail = try alloc.dupe(u8, value);
                if (failure.interactive_detail) |value| copy.failed.interactive_detail = try alloc.dupe(u8, value);
                if (failure.diagnostics.schema) |value| copy.failed.diagnostics.schema = try alloc.dupe(u8, value);
                if (failure.diagnostics.request_shape) |value| copy.failed.diagnostics.request_shape = try alloc.dupe(u8, value);
                return copy;
            },
            .completed => |completed| {
                var copy = Result{ .completed = completed };
                copy.completed.ownership = .owned;
                const dst = &copy.completed.completion;
                const src = completed.completion;
                const strings = .{ "content", "generation_id", "resolved_provider", "served_model", "provider_failure_detail", "provider_state_json" };
                inline for (strings) |field| @field(dst, field) = null;
                dst.tool_calls = &.{};
                errdefer copy.deinit(alloc);
                inline for (strings) |field| {
                    if (@field(src, field)) |value| @field(dst, field) = try alloc.dupe(u8, value);
                }
                dst.tool_calls = try types.dupeToolCallSlice(alloc, src.tool_calls);
                return copy;
            },
        }
    }

    pub fn deinit(self: *Result, alloc: Allocator) void {
        switch (self.*) {
            .completed => |completed| if (completed.ownership == .owned) {
                if (completed.completion.content) |content| alloc.free(@constCast(content));
                if (completed.completion.generation_id) |id| alloc.free(@constCast(id));
                if (completed.completion.resolved_provider) |provider| alloc.free(@constCast(provider));
                if (completed.completion.served_model) |model| alloc.free(@constCast(model));
                types.freeToolCallSlice(alloc, @constCast(completed.completion.tool_calls));
                if (completed.completion.provider_failure_detail) |detail| alloc.free(@constCast(detail));
                if (completed.completion.provider_state_json) |state| alloc.free(@constCast(state));
            },
            .failed => |failure| if (failure.ownership == .owned) {
                if (failure.detail) |detail| alloc.free(detail);
                if (failure.interactive_detail) |detail| alloc.free(detail);
                if (failure.diagnostics.schema) |schema| alloc.free(schema);
                if (failure.diagnostics.request_shape) |shape| alloc.free(shape);
            },
        }
        self.* = undefined;
    }
};

pub inline fn failResult(err: anytype) @TypeOf(err)!Result {
    return @errorCast(failResultDynamic(err));
}

noinline fn failResultDynamic(err: anyerror) anyerror!Result {
    return err;
}

pub const StreamFn = *const fn (
    context: ?*anyopaque,
    alloc: Allocator,
    request: ModelRequest,
) anyerror!Result;

pub const BuildRequestFn = *const fn (
    context: ?*anyopaque,
    alloc: Allocator,
    request: RequestData,
) anyerror![]u8;

pub const Provider = struct {
    context: ?*anyopaque = null,
    stream_fn: StreamFn,
    trace_name: []const u8 = "",
    build_request_fn: ?BuildRequestFn = null,
    project_replay_fn: ?*const fn (Allocator, ?types.ProviderReplay, []const types.ToolCall, bool, bool) anyerror!?types.ProviderReplay = null,
    max_request_bytes: ?usize = null,
    provider_compaction_fn: ?*const fn (model: []const u8) ?model_capabilities.ProviderCompaction = null,
    binds_reasoning_fn: ?*const fn (model: []const u8) bool = null,
    holds_compaction_block_fn: ?*const fn (alloc: Allocator, parts_json: []const u8) bool = null,
    effort_updates_fn: ?*const fn (model: []const u8) bool = null,
    from_openai_or_anthropic_fn: ?*const fn (model: []const u8) bool = null,

    pub fn fromOpenAIOrAnthropic(self: Provider, model: []const u8) bool {
        const made = self.from_openai_or_anthropic_fn orelse return false;
        return made(model);
    }

    pub fn effortUpdates(self: Provider, model: []const u8) bool {
        const takes = self.effort_updates_fn orelse return false;
        return takes(model);
    }

    pub fn providerCompaction(self: Provider, model: []const u8) ?model_capabilities.ProviderCompaction {
        const find = self.provider_compaction_fn orelse return null;
        return find(model);
    }

    pub fn bindsReasoning(self: Provider, model: []const u8) bool {
        if (self.binds_reasoning_fn) |binds| return binds(model);
        return self.providerCompaction(model) != null;
    }

    pub fn holdsCompactionBlock(self: Provider, alloc: Allocator, parts_json: []const u8) bool {
        const holds = self.holds_compaction_block_fn orelse return false;
        return holds(alloc, parts_json);
    }
    pub fn projectReplay(self: Provider, arena: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, text: bool, reasoning: bool) !?types.ProviderReplay {
        if (replay == null) return null;
        const project = self.project_replay_fn orelse return error.ProviderReplayProjectionUnavailable;
        return project(arena, replay, calls, text, reasoning);
    }

    pub fn stream(self: Provider, alloc: Allocator, request: ModelRequest) !Result {
        try request.data().validatePrompt();
        return self.stream_fn(self.context, alloc, request);
    }

    pub fn buildRequest(
        self: Provider,
        alloc: Allocator,
        request: RequestData,
    ) !?[]u8 {
        try request.validatePrompt();
        const build = self.build_request_fn orelse return null;
        return try build(self.context, alloc, request);
    }
};

fn unavailableStream(_: ?*anyopaque, _: Allocator, _: ModelRequest) anyerror!Result {
    return failResult(error.AgentStreamProviderUnavailable);
}

pub const unavailable_provider = Provider{
    .stream_fn = unavailableStream,
};
