const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const sse = @import("sse.zig");
const function_tools = @import("function_tools.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const model_provider = @import("../core/config/model_provider.zig");
const text_utils = @import("../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const ThinkingLevel = enum { minimal, low, medium, high, xhigh };

pub const Options = struct {
    provider: model_provider.ProviderId,
    thinking_level: ?ThinkingLevel = null,
};

pub const Error = error{
    OutOfMemory,
    InvalidProviderPrompt,
    InvalidModel,
    UnsupportedProviderOption,
    UnsupportedVision,
    UnsupportedResponseFormat,
    UnsupportedReplay,
    InvalidProviderState,
    ReplayTooLarge,
    UnsupportedToolProvenance,
    InvalidOutputLimit,
    InvalidToolSelection,
    InvalidToolSchema,
    InvalidToolCallId,
    InvalidToolName,
    InvalidToolArguments,
    InvalidToolHistory,
    ImageUnavailable,
    RequiredToolMissing,
    UnexpectedToolCall,
    InvalidEvent,
    MalformedInteractionsEvent,
    ConflictingIdentity,
    InvalidFinishReason,
    InconsistentFinishReason,
    IncompleteStream,
    StreamClosed,
    EventTooLarge,
    StreamTooLarge,
    TooManyEvents,
    TooManySteps,
    TooManyTools,
    IdentityTooLarge,
    ArgumentsTooLarge,
    ContentTooLarge,
    JsonTooDeep,
    Cancelled,
    ReadFailed,
};

const max_history_arguments_bytes: usize = 1024 * 1024;
const max_error_detail_bytes: usize = 64 * 1024;

fn validate_request(request: stream_provider.RequestData, has_thinking_level: bool) Error!void {
    try request.validatePrompt();
    configured_provider.validate_model_id(request.model) catch return error.InvalidModel;
    const options = request.provider_options;
    if (options.reasoning != null and !has_thinking_level) return error.UnsupportedProviderOption;
    if (options.fast or options.ultrafast or options.prompt_caching or options.cache_markers != .none) return error.UnsupportedProviderOption;
    if (options.provider_order.len != 0) return error.UnsupportedProviderOption;
    if (request.response_format) |format| if (format.schema != .object) return error.UnsupportedResponseFormat;
    if (request.verified_images) |images| if (images.len != 0) {
        if (request.response_format == null or function_tools.last_user_index(request.messages) == null) return error.UnsupportedVision;
    };
    if (request.max_output_tokens == 0) return error.InvalidOutputLimit;
    for (request.messages) |message| {
        if (message.images.len != 0 and message.role != .user) return error.InvalidProviderPrompt;
        if (message.provider_replay != null and message.role != .assistant) return error.InvalidProviderState;
        if (message.role != .assistant and message.tool_calls.len != 0) return error.InvalidToolHistory;
        if (message.role != .tool and message.tool_call_id != null) return error.InvalidToolHistory;
        if (message.role != .assistant and message.content == null) return error.InvalidProviderPrompt;
        if (message.role == .assistant and message.content == null and message.tool_calls.len == 0 and message.provider_replay == null) return error.InvalidProviderPrompt;
    }
}

fn check_json_depth(text: []const u8) Error!void {
    if (json_depth.exceeds(text)) return error.JsonTooDeep;
}

fn validate_arguments(alloc: Allocator, text: []const u8) Error!void {
    try check_json_depth(text);
    if (try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, text) != .valid) return error.InvalidToolArguments;
}

fn validate_history(alloc: Allocator, messages: []const types.ChatMessage) Error!void {
    var pending: collections.StringArrayMap([]const u8) = .empty;
    defer pending.deinit(alloc);
    for (messages) |message| {
        if (message.role == .tool) {
            const id = message.tool_call_id orelse return error.InvalidToolCallId;
            const name = pending.get(id) orelse return error.InvalidToolHistory;
            if (message.tool_name) |tool_name| if (!std.mem.eql(u8, tool_name, name)) return error.InvalidToolHistory;
            _ = pending.remove(id);
            continue;
        }
        if (pending.count() != 0) return error.InvalidToolHistory;
        if (message.tool_calls.len > function_tools.max_selected_tools) return error.TooManyTools;
        for (message.tool_calls) |call| {
            if (call.provenance != .fx_local or call.provider_result != null) return error.UnsupportedToolProvenance;
            if (call.id.len == 0 or call.final_identity != .valid) return error.InvalidToolCallId;
            try function_tools.validate_name(call.name);
            if (call.arguments_json.len > max_history_arguments_bytes) return error.ArgumentsTooLarge;
            try validate_arguments(alloc, call.arguments_json);
            const entry = try pending.getOrPut(alloc, call.id);
            if (entry.found_existing) return error.InvalidToolHistory;
            entry.value_ptr.* = call.name;
        }
    }
    if (pending.count() != 0) return error.InvalidToolHistory;
}

fn parse_replay(alloc: Allocator, raw: []const u8) Error!std.json.Parsed(std.json.Value) {
    if (raw.len > types.ProviderReplay.max_bytes) return error.ReplayTooLarge;
    try check_json_depth(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderState,
    };
    errdefer parsed.deinit();
    if (parsed.value != .array or parsed.value.array.items.len == 0) return error.InvalidProviderState;
    for (parsed.value.array.items) |step| try validate_replay_step(step);
    return parsed;
}

fn validate_replay_step(step: std.json.Value) Error!void {
    if (step != .object) return error.InvalidProviderState;
    const fields = step.object;
    const kind = fields.get("type") orelse return error.InvalidProviderState;
    if (kind != .string or !std.mem.eql(u8, kind.string, "thought")) return error.InvalidProviderState;
    const signature = fields.get("signature") orelse return error.InvalidProviderState;
    if (signature != .string) return error.InvalidProviderState;
    var expected_keys: usize = 2;
    if (fields.get("summary")) |summary| {
        expected_keys += 1;
        if (summary != .array) return error.InvalidProviderState;
        for (summary.array.items) |item| {
            if (item != .object) return error.InvalidProviderState;
            const item_fields = item.object;
            if (item_fields.keys().len != 2) return error.InvalidProviderState;
            const item_type = item_fields.get("type") orelse return error.InvalidProviderState;
            const item_text = item_fields.get("text") orelse return error.InvalidProviderState;
            if (item_type != .string or !std.mem.eql(u8, item_type.string, "text")) return error.InvalidProviderState;
            if (item_text != .string) return error.InvalidProviderState;
        }
    }
    if (fields.keys().len != expected_keys) return error.InvalidProviderState;
}

pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, _: []const types.ToolCall, _: bool, _: bool) Error!?types.ProviderReplay {
    const value = replay orelse return null;
    var parsed = try parse_replay(alloc, value.parts_json);
    parsed.deinit();
    return value;
}

pub fn build_request(alloc: Allocator, input: stream_provider.RequestData, options: Options) Error![]u8 {
    try validate_request(input, options.thinking_level != null);
    const projected = try types.projectProviderReplay(alloc, input.messages, .{ .provider = options.provider, .model = input.model });
    defer if (projected) |messages| alloc.free(messages);
    var request = input;
    request.messages = projected orelse input.messages;
    try validate_history(alloc, request.messages);
    var functions = try function_tools.select_functions(alloc, request.tools, request.tool_choice, request.vision_mode);
    defer functions.deinit(alloc);
    var projection = tool_call_ids.Projection.init(alloc, request.messages) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToolCallId,
    };
    defer projection.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    write_request(&out.writer, alloc, request, options, functions.items, &projection) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        error.InvalidProviderState, error.ReplayTooLarge, error.JsonTooDeep, error.ImageUnavailable, error.InvalidProviderPrompt, error.InvalidToolHistory => |failure| return failure,
        else => return error.InvalidToolSchema,
    };
    return out.toOwnedSlice();
}

fn write_request(
    writer: *std.Io.Writer,
    alloc: Allocator,
    request: stream_provider.RequestData,
    options: Options,
    functions: []const function_tools.Function,
    projection: *const tool_call_ids.Projection,
) !void {
    try write_json_string(writer, "{\"model\":", request.model);
    try writer.writeAll(",\"store\":false,\"stream\":true");
    try write_system(writer, alloc, request.instructions);
    try write_input(writer, alloc, request, projection);
    if (functions.len != 0) {
        try writer.writeAll(",\"tools\":[");
        for (functions, 0..) |function, index| {
            if (index != 0) try writer.writeByte(',');
            try write_json_string(writer, "{\"type\":\"function\",\"name\":", function.name);
            try writer.writeAll(",\"description\":");
            try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, function.description);
            try writer.writeAll(",\"parameters\":");
            switch (function.schema) {
                .builtin => |schema| try model_tool_schema.writeObjectSchema(alloc, writer, schema),
                .dynamic => |schema| try text_utils.writeJsonCompact(schema, writer),
            }
            try writer.writeByte('}');
        }
        try writer.writeByte(']');
    }
    if (request.response_format) |format| {
        try writer.writeAll(",\"response_format\":{\"type\":\"text\",\"mime_type\":\"application/json\",\"schema\":");
        try text_utils.writeJsonCompact(format.schema, writer);
        try writer.writeByte('}');
    }
    try write_generation_config(writer, request, options, functions.len != 0);
    try writer.writeByte('}');
}

fn write_generation_config(
    writer: *std.Io.Writer,
    request: stream_provider.RequestData,
    options: Options,
    has_tools: bool,
) !void {
    try writer.writeAll(",\"generation_config\":{");
    if (options.thinking_level) |level| {
        try write_json_string(writer, "\"thinking_level\":", @tagName(level));
        try writer.writeByte(',');
    }
    try writer.writeAll("\"thinking_summaries\":\"auto\"");
    if (has_tools) {
        const choice: types.ToolChoice = if (request.vision_mode == .required) .required else request.tool_choice;
        try writer.writeAll(",\"tool_choice\":");
        try writer.writeAll(switch (choice) {
            .auto => "\"auto\"",
            .required => "\"any\"",
            .none => "\"none\"",
        });
    }
    if (request.max_output_tokens) |limit| try writer.print(",\"max_output_tokens\":{d}", .{limit});
    try writer.writeByte('}');
}

fn write_system(writer: *std.Io.Writer, alloc: Allocator, instructions: []const types.ChatMessage) !void {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (instructions) |instruction| {
        const text = instruction.content orelse continue;
        if (text.len == 0) continue;
        if (joined.items.len != 0) try joined.appendSlice(alloc, "\n\n");
        try joined.appendSlice(alloc, text);
    }
    if (joined.items.len == 0) return;
    try write_json_string(writer, ",\"system_instruction\":", joined.items);
}

fn write_input(writer: *std.Io.Writer, alloc: Allocator, request: stream_provider.RequestData, projection: *const tool_call_ids.Projection) !void {
    try writer.writeAll(",\"input\":[");
    var first = true;
    const verified = request.verified_images orelse &.{};
    const verified_at = if (verified.len != 0) function_tools.last_user_index(request.messages) else null;
    for (request.messages, 0..) |message, index| switch (message.role) {
        .user => try write_user(writer, alloc, &first, message, if (verified_at == index) verified else &.{}),
        .assistant => try write_assistant(writer, alloc, &first, message, projection),
        .tool => try write_tool_result(writer, &first, request.messages, index, projection),
        .system => return error.InvalidProviderPrompt,
    };
    try writer.writeByte(']');
}

fn write_user(
    writer: *std.Io.Writer,
    alloc: Allocator,
    first: *bool,
    message: types.ChatMessage,
    verified: []const image_attachments.VerifiedSnapshot,
) !void {
    const text = message.content orelse "";
    const has_images = message.images.len != 0 or verified.len != 0;
    try write_comma(writer, first);
    try writer.writeAll("{\"type\":\"user_input\",\"content\":[");
    var first_part = true;
    if (text.len != 0 or !has_images) {
        try write_comma(writer, &first_part);
        try write_text_block(writer, text);
    }
    for (message.images) |image| {
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, image, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ImageUnavailable,
        };
        defer snapshot.deinit(alloc);
        try write_comma(writer, &first_part);
        try write_image_block(writer, snapshot.media_type, snapshot.bytes);
    }
    for (verified) |snapshot| {
        try write_comma(writer, &first_part);
        try write_image_block(writer, snapshot.media_type, snapshot.bytes);
    }
    try writer.writeAll("]}");
}

const unsigned_calls_thought_step = "{\"type\":\"thought\",\"signature\":\"skip_thought_signature_validator\"}";

fn write_assistant(
    writer: *std.Io.Writer,
    alloc: Allocator,
    first: *bool,
    message: types.ChatMessage,
    projection: *const tool_call_ids.Projection,
) !void {
    if (message.provider_replay) |replay| {
        var parsed = try parse_replay(alloc, replay.parts_json);
        defer parsed.deinit();
        for (parsed.value.array.items) |step| {
            try write_comma(writer, first);
            try text_utils.writeJsonCompact(step, writer);
        }
    }
    if (non_empty(message.content)) |text| {
        try write_comma(writer, first);
        try writer.writeAll("{\"type\":\"model_output\",\"content\":[");
        try write_text_block(writer, text);
        try writer.writeAll("]}");
    }
    if (message.provider_replay == null and message.tool_calls.len != 0) {
        try write_comma(writer, first);
        try writer.writeAll(unsigned_calls_thought_step);
    }
    for (message.tool_calls) |call| {
        try write_comma(writer, first);
        try write_json_string(writer, "{\"type\":\"function_call\",\"id\":", projection.resolve(call.id));
        try write_json_string(writer, ",\"name\":", call.name);
        try writer.writeAll(",\"arguments\":");
        try writer.writeAll(call.arguments_json);
        try writer.writeByte('}');
    }
}

fn write_tool_result(
    writer: *std.Io.Writer,
    first: *bool,
    messages: []const types.ChatMessage,
    message_index: usize,
    projection: *const tool_call_ids.Projection,
) !void {
    const message = messages[message_index];
    const call_id = message.tool_call_id.?;
    const name = message.tool_name orelse resolve_tool_name(messages, message_index, call_id) orelse return error.InvalidToolHistory;
    const is_error = message.tool_result_status == .failure;
    try write_comma(writer, first);
    try write_json_string(writer, "{\"type\":\"function_result\",\"call_id\":", projection.resolve(call_id));
    try write_json_string(writer, ",\"name\":", name);
    try write_json_string(writer, ",\"result\":{\"content\":", message.content.?);
    try writer.writeAll("},\"is_error\":");
    try writer.writeAll(if (is_error) "true" else "false");
    try writer.writeByte('}');
}

fn resolve_tool_name(messages: []const types.ChatMessage, tool_index: usize, call_id: []const u8) ?[]const u8 {
    var index = tool_index;
    while (index > 0) {
        index -= 1;
        const message = messages[index];
        if (message.role == .tool) continue;
        if (message.role == .assistant) {
            for (message.tool_calls) |call| {
                if (std.mem.eql(u8, call.id, call_id)) return call.name;
            }
        }
        break;
    }
    return null;
}

fn write_comma(writer: *std.Io.Writer, first: *bool) !void {
    if (!first.*) try writer.writeByte(',');
    first.* = false;
}

fn write_json_string(writer: *std.Io.Writer, prefix: []const u8, value: []const u8) !void {
    try writer.writeAll(prefix);
    try text_utils.writeJsonCompact(value, writer);
}

fn write_text_block(writer: *std.Io.Writer, text: []const u8) !void {
    try write_json_string(writer, "{\"type\":\"text\",\"text\":", text);
    try writer.writeByte('}');
}

fn write_image_block(writer: *std.Io.Writer, media_type: []const u8, bytes: []const u8) !void {
    try write_json_string(writer, "{\"type\":\"image\",\"mime_type\":", media_type);
    try writer.writeAll(",\"data\":\"");
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(offset + 3 * 1024, bytes.len);
        try std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encodeWriter(writer, bytes[offset..end]);
        offset = end;
    }
    try writer.writeAll("\"}");
}

fn non_empty(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len == 0) null else value;
}

pub const Limits = struct {
    event_bytes: usize = 1024 * 1024,
    total_wire_bytes: usize = 32 * 1024 * 1024,
    events: usize = 100_000,
    steps: usize = 1024,
    tool_calls: usize = 128,
    identity_bytes: usize = 256,
    arguments_bytes: usize = 1024 * 1024,
    content_bytes: usize = 8 * 1024 * 1024,
    reasoning_bytes: usize = types.ProviderReplay.max_bytes,
};

const Deltas = struct {
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    tool_started: ?struct { id: []const u8, name: []const u8 } = null,
    tool_input: ?[]const u8 = null,
};

const Step = struct {
    kind: enum { model_output, thought, function_call, ignored },
    slot: usize = 0,
    open: bool = true,
};

const Tool = struct {
    id: ?[]u8 = null,
    source_id: ?[]u8 = null,
    name: ?[]u8 = null,
    arguments: std.ArrayList(u8) = .empty,
    start_input: ?[]u8 = null,
    argument_integrity: types.ToolArgumentIntegrity = .malformed_json,

    fn deinit(self: *Tool, alloc: Allocator) void {
        if (self.id) |id| alloc.free(id);
        if (self.source_id) |id| alloc.free(id);
        if (self.name) |name| alloc.free(name);
        self.arguments.deinit(alloc);
        if (self.start_input) |input| alloc.free(input);
    }

    fn current_arguments(self: *const Tool) []const u8 {
        if (self.arguments.items.len != 0) return self.arguments.items;
        if (self.start_input) |input| return input;
        return "{}";
    }

    fn take_arguments(self: *Tool, alloc: Allocator) Allocator.Error![]u8 {
        if (self.arguments.items.len != 0) return self.arguments.toOwnedSlice(alloc);
        if (self.start_input) |input| {
            self.start_input = null;
            return input;
        }
        return alloc.dupe(u8, "{}");
    }
};

const Thought = struct {
    summary: std.ArrayList(u8) = .empty,
    signature: std.ArrayList(u8) = .empty,
};

const Stop = struct {
    reason: types.ProviderFinishReason,
    raw: types.ProviderFinishRaw,
};

const Failure = struct {
    kind: stream_provider.FailureKind,
    detail: []u8,
};

const Counts = struct {
    input: ?u64 = null,
    output: ?u64 = null,
    cache_read: ?u64 = null,
    reasoning: ?u64 = null,
};

const Reducer = struct {
    alloc: Allocator,
    limits: Limits,
    choice: types.ToolChoice,
    call_ids: tool_call_ids.ReplyIds,
    steps: std.ArrayList(Step) = .empty,
    tools: std.ArrayList(Tool) = .empty,
    thoughts: std.ArrayList(Thought) = .empty,
    content: std.ArrayList(u8) = .empty,
    generation_id: ?[]u8 = null,
    counts: Counts = .{},
    stop: ?Stop = null,
    failure: ?Failure = null,
    phase: enum { initial, streaming, completed, done, failed, closed } = .initial,
    event_count: usize = 0,
    json_bytes: usize = 0,
    reasoning_bytes: usize = 0,

    fn init(alloc: Allocator, request: stream_provider.RequestData, limits: Limits) Error!Reducer {
        try validate_request(request, true);
        return .{
            .alloc = alloc,
            .limits = limits,
            .choice = request.tool_choice,
            .call_ids = try tool_call_ids.ReplyIds.init(alloc, .{
                .messages = request.messages,
                .current_turn_messages = request.current_turn_messages,
            }),
        };
    }

    fn deinit(self: *Reducer) void {
        self.call_ids.deinit();
        self.steps.deinit(self.alloc);
        for (self.tools.items) |*tool| tool.deinit(self.alloc);
        self.tools.deinit(self.alloc);
        for (self.thoughts.items) |*part| {
            part.summary.deinit(self.alloc);
            part.signature.deinit(self.alloc);
        }
        self.thoughts.deinit(self.alloc);
        self.content.deinit(self.alloc);
        if (self.generation_id) |id| self.alloc.free(id);
        if (self.failure) |failure| self.alloc.free(failure.detail);
        self.* = undefined;
    }

    fn accept(self: *Reducer, data: []const u8, cancelled: bool) Error!Deltas {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        if (self.phase != .initial and self.phase != .streaming and self.phase != .completed) return error.StreamClosed;
        if (data.len > self.limits.event_bytes) return error.EventTooLarge;
        if (data.len > self.limits.total_wire_bytes - self.json_bytes) return error.StreamTooLarge;
        self.json_bytes += data.len;
        if (self.event_count == self.limits.events) return error.TooManyEvents;
        self.event_count += 1;
        if (std.mem.eql(u8, data, "[DONE]")) {
            if (self.phase != .completed) return error.IncompleteStream;
            self.phase = .done;
            return .{};
        }
        try check_json_depth(data);
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => return error.InvalidEvent,
            else => return error.MalformedInteractionsEvent,
        };
        defer parsed.deinit();
        const root = try object(parsed.value);
        const kind = try string(root.get("event_type") orelse return error.InvalidEvent);
        if (std.mem.eql(u8, kind, "error")) {
            try self.accept_error(data, root);
            return .{};
        }
        if (std.mem.eql(u8, kind, "interaction.created")) {
            try self.accept_interaction_created(root);
            return .{};
        }
        const stream_events = std.StaticStringMap(enum { step_start, step_delta, step_stop, interaction_completed }).initComptime(.{
            .{ "step.start", .step_start },
            .{ "step.delta", .step_delta },
            .{ "step.stop", .step_stop },
            .{ "interaction.completed", .interaction_completed },
        });
        const stream_event = stream_events.get(kind) orelse return .{};
        if (self.phase != .streaming) return error.InvalidEvent;
        switch (stream_event) {
            .step_start => return self.accept_step_start(root),
            .step_delta => return self.accept_step_delta(root),
            .step_stop => {
                try self.accept_step_stop(root);
                return .{};
            },
            .interaction_completed => {
                try self.accept_interaction_completed(data, root);
                return .{};
            },
        }
    }

    fn accept_interaction_created(self: *Reducer, root: std.json.ObjectMap) Error!void {
        if (self.phase != .initial) return error.InvalidEvent;
        const interaction = try object(root.get("interaction") orelse return error.InvalidEvent);
        try self.record_identity(interaction);
        self.phase = .streaming;
    }

    fn record_identity(self: *Reducer, interaction: std.json.ObjectMap) Error!void {
        const value = non_null(interaction, "id") orelse return;
        const id = try string(value);
        if (id.len == 0) return;
        if (id.len > self.limits.identity_bytes) return error.IdentityTooLarge;
        if (self.generation_id) |existing| {
            if (!std.mem.eql(u8, existing, id)) return error.ConflictingIdentity;
            return;
        }
        self.generation_id = try self.alloc.dupe(u8, id);
    }

    fn accept_step_start(self: *Reducer, root: std.json.ObjectMap) Error!Deltas {
        const index = try index_value(root.get("index") orelse return error.InvalidEvent);
        if (index != self.steps.items.len) return error.InvalidEvent;
        if (index == self.limits.steps) return error.TooManySteps;
        const step = try object(root.get("step") orelse return error.InvalidEvent);
        const kind = try string(step.get("type") orelse return error.InvalidEvent);
        try self.steps.ensureUnusedCapacity(self.alloc, 1);
        if (std.mem.eql(u8, kind, "model_output")) {
            self.steps.appendAssumeCapacity(.{ .kind = .model_output });
            return .{ .content = try self.append_step_text_parts(step, "content", &self.content, false) };
        }
        if (std.mem.eql(u8, kind, "function_call")) return self.start_tool(step);
        if (!std.mem.eql(u8, kind, "thought")) {
            self.steps.appendAssumeCapacity(.{ .kind = .ignored });
            return .{};
        }
        try self.thoughts.append(self.alloc, .{});
        self.steps.appendAssumeCapacity(.{ .kind = .thought, .slot = self.thoughts.items.len - 1 });
        const part = &self.thoughts.items[self.thoughts.items.len - 1];
        if (non_null(step, "signature")) |value| _ = try self.append_reasoning(&part.signature, try string(value));
        return .{ .reasoning = try self.append_step_text_parts(step, "summary", &part.summary, true) };
    }

    fn append_step_text_parts(
        self: *Reducer,
        step: std.json.ObjectMap,
        key: []const u8,
        destination: *std.ArrayList(u8),
        reasoning: bool,
    ) Error!?[]const u8 {
        const value = non_null(step, key) orelse return null;
        if (value != .array) return error.InvalidEvent;
        const start = destination.items.len;
        for (value.array.items) |item| {
            const fields = try object(item);
            const item_type = try string(fields.get("type") orelse return error.InvalidEvent);
            if (!std.mem.eql(u8, item_type, "text")) continue;
            const text = try string(fields.get("text") orelse return error.InvalidEvent);
            _ = if (reasoning) try self.append_reasoning(destination, text) else try self.append_text(text);
        }
        return if (destination.items.len == start) null else destination.items[start..];
    }

    fn start_tool(self: *Reducer, step: std.json.ObjectMap) Error!Deltas {
        const source_id = try self.tool_source_id(non_null(step, "id"));
        const name = try string(step.get("name") orelse return error.InvalidEvent);
        if (name.len > @min(function_tools.max_name_bytes, self.limits.identity_bytes)) return error.IdentityTooLarge;
        if (self.choice == .none) return error.UnexpectedToolCall;
        if (self.tools.items.len == self.limits.tool_calls) return error.TooManyTools;
        var tool: Tool = .{};
        errdefer tool.deinit(self.alloc);
        tool.id = try self.alloc.dupe(u8, try self.call_ids.assign(source_id));
        if (source_id) |id| tool.source_id = try self.alloc.dupe(u8, id);
        tool.name = try self.alloc.dupe(u8, name);
        if (non_null(step, "arguments")) |args| {
            if (args != .object) return error.InvalidEvent;
            if (args.object.keys().len != 0) {
                const encoded = try std.json.Stringify.valueAlloc(self.alloc, args, .{});
                tool.start_input = encoded;
                if (encoded.len > self.limits.arguments_bytes) return error.ArgumentsTooLarge;
            }
        }
        try self.tools.ensureUnusedCapacity(self.alloc, 1);
        self.steps.appendAssumeCapacity(.{ .kind = .function_call, .slot = self.tools.items.len });
        self.tools.appendAssumeCapacity(tool);
        const stored = &self.tools.items[self.tools.items.len - 1];
        return .{ .tool_started = .{ .id = stored.id.?, .name = stored.name.? } };
    }

    fn tool_source_id(self: *const Reducer, value: ?std.json.Value) Error!?[]const u8 {
        const text = try string(value orelse return null);
        if (text.len == 0 or text.len > self.limits.identity_bytes) return null;
        return text;
    }

    fn restore_sent_again(self: *Reducer, tool: *Tool, arguments: []const u8) Error!?[]u8 {
        const source = tool.source_id orelse return null;
        const started = tool.id.?;
        if (std.mem.eql(u8, source, started)) return null;
        if (!try self.call_ids.sameCallAgain(source, tool.name.?, arguments)) return null;
        tool.id = source;
        tool.source_id = null;
        return started;
    }

    fn accept_step_delta(self: *Reducer, root: std.json.ObjectMap) Error!Deltas {
        const step = (try self.open_step(root)).*;
        const delta = try object(root.get("delta") orelse return error.InvalidEvent);
        const kind = try string(delta.get("type") orelse return error.InvalidEvent);
        const DeltaKind = enum { text, thought_summary, thought_signature, arguments_delta };
        const delta_kinds = std.StaticStringMap(DeltaKind).initComptime(.{
            .{ "text", .text },
            .{ "thought_summary", .thought_summary },
            .{ "thought_signature", .thought_signature },
            .{ "arguments_delta", .arguments_delta },
        });
        const delta_kind = delta_kinds.get(kind) orelse return .{};
        if (step.kind == .ignored) return .{};
        switch (delta_kind) {
            .text => {
                if (step.kind != .model_output) return error.InvalidEvent;
                return .{ .content = try self.append_text(try string(delta.get("text") orelse return error.InvalidEvent)) };
            },
            .arguments_delta => {
                if (step.kind != .function_call) return error.InvalidEvent;
                const tool = &self.tools.items[step.slot];
                const partial = try string(delta.get("arguments") orelse return error.InvalidEvent);
                const start = tool.arguments.items.len;
                try append_bounded(self.alloc, &tool.arguments, partial, self.limits.arguments_bytes, error.ArgumentsTooLarge);
                return .{ .tool_input = if (partial.len == 0) null else tool.arguments.items[start..] };
            },
            .thought_signature => {
                if (step.kind != .thought) return error.InvalidEvent;
                const part = &self.thoughts.items[step.slot];
                _ = try self.append_reasoning(&part.signature, try string(delta.get("signature") orelse return error.InvalidEvent));
                return .{};
            },
            .thought_summary => {
                if (step.kind != .thought) return error.InvalidEvent;
                const part = &self.thoughts.items[step.slot];
                const summary_content = try object(delta.get("content") orelse return error.InvalidEvent);
                const content_type = try string(summary_content.get("type") orelse return error.InvalidEvent);
                if (!std.mem.eql(u8, content_type, "text")) return .{};
                return .{ .reasoning = try self.append_reasoning(&part.summary, try string(summary_content.get("text") orelse return error.InvalidEvent)) };
            },
        }
    }

    fn accept_step_stop(self: *Reducer, root: std.json.ObjectMap) Error!void {
        const step = try self.open_step(root);
        step.open = false;
        if (step.kind == .function_call) {
            const tool = &self.tools.items[step.slot];
            const args = tool.current_arguments();
            try check_json_depth(args);
            tool.argument_integrity = try types.ToolArgumentIntegrity.classifyFunctionInput(self.alloc, args);
        }
        if (non_null(root, "usage")) |usage| try self.accept_usage(usage);
    }

    fn open_step(self: *Reducer, root: std.json.ObjectMap) Error!*Step {
        const index = try index_value(root.get("index") orelse return error.InvalidEvent);
        if (index >= self.steps.items.len or !self.steps.items[index].open) return error.InvalidEvent;
        return &self.steps.items[index];
    }

    fn append_text(self: *Reducer, text: []const u8) Error!?[]const u8 {
        const start = self.content.items.len;
        try append_bounded(self.alloc, &self.content, text, self.limits.content_bytes, error.ContentTooLarge);
        if (text.len == 0) return null;
        return self.content.items[start..];
    }

    fn append_reasoning(self: *Reducer, destination: *std.ArrayList(u8), text: []const u8) Error!?[]const u8 {
        const limit = @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes);
        if (text.len > limit - self.reasoning_bytes) return error.ReplayTooLarge;
        self.reasoning_bytes += text.len;
        const start = destination.items.len;
        try destination.appendSlice(self.alloc, text);
        return if (text.len == 0) null else destination.items[start..];
    }

    fn accept_interaction_completed(self: *Reducer, data: []const u8, root: std.json.ObjectMap) Error!void {
        const interaction = try object(root.get("interaction") orelse return error.InvalidEvent);
        try self.record_identity(interaction);
        if (non_null(interaction, "usage")) |usage| try self.accept_usage(usage);
        const status = try string(interaction.get("status") orelse return error.InvalidEvent);
        if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "cancelled")) {
            try self.set_failure(.provider_error, data);
            return;
        }
        const finish_reasons = std.StaticStringMap(types.ProviderFinishReason).initComptime(.{
            .{ "completed", .stop },
            .{ "requires_action", .tool_calls },
            .{ "incomplete", .length },
        });
        const reason = finish_reasons.get(status) orelse return error.InvalidFinishReason;
        if (self.stop != null) return error.InconsistentFinishReason;
        self.stop = .{ .reason = reason, .raw = .init(status) };
        self.phase = .completed;
    }

    fn accept_usage(self: *Reducer, value: std.json.Value) Error!void {
        const fields = try object(value);
        if (try token_count(fields, "total_input_tokens")) |count| self.counts.input = count;
        if (try token_count(fields, "total_output_tokens")) |count| self.counts.output = count;
        if (detail_count(fields, "total_cached_tokens")) |count| self.counts.cache_read = count;
        if (detail_count(fields, "total_thought_tokens")) |count| self.counts.reasoning = count;
    }

    fn accept_error(self: *Reducer, data: []const u8, root: std.json.ObjectMap) Error!void {
        const kind = if (error_code(root)) |code| failure_kind(code) else .provider_error;
        try self.set_failure(kind, data);
    }

    fn set_failure(self: *Reducer, kind: stream_provider.FailureKind, data: []const u8) Allocator.Error!void {
        const detail = try self.alloc.dupe(u8, if (data.len > max_error_detail_bytes) "Provider error details exceeded the local limit" else data);
        self.failure = .{ .kind = kind, .detail = detail };
        self.phase = .failed;
    }

    fn final_usage(self: *const Reducer) types.Usage {
        return .{
            .input_tokens = self.counts.input,
            .output_tokens = self.counts.output,
            .cache_read_tokens = self.counts.cache_read,
            .reasoning_tokens = self.counts.reasoning,
        };
    }

    fn provider_state(self: *const Reducer) Error!?[]u8 {
        if (self.thoughts.items.len == 0) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        write_provider_state(&out.writer, self.thoughts.items) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        if (out.written().len > @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes)) return error.ReplayTooLarge;
        return try out.toOwnedSlice();
    }

    fn write_provider_state(writer: *std.Io.Writer, thoughts: []const Thought) !void {
        try writer.writeByte('[');
        for (thoughts, 0..) |part, index| {
            if (index != 0) try writer.writeByte(',');
            try write_json_string(writer, "{\"type\":\"thought\",\"signature\":", part.signature.items);
            try writer.writeAll(",\"summary\":[");
            if (part.summary.items.len != 0) try write_text_block(writer, part.summary.items);
            try writer.writeAll("]}");
        }
        try writer.writeByte(']');
    }

    fn finish(self: *Reducer, cancelled: bool) Error!stream_provider.Result {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        switch (self.phase) {
            .closed => return error.StreamClosed,
            .failed => {
                const failure = self.failure.?;
                self.failure = null;
                self.phase = .closed;
                return .{ .failed = .{ .kind = failure.kind, .detail = failure.detail, .ownership = .owned } };
            },
            .completed, .done => {},
            .initial, .streaming => return error.IncompleteStream,
        }
        const stop = self.stop orelse return error.InvalidFinishReason;
        const reason = stop.reason;
        if (reason == .stop or reason == .tool_calls) {
            if ((reason == .tool_calls) != (self.tools.items.len != 0)) return error.InconsistentFinishReason;
            if (self.choice == .required and self.tools.items.len == 0) return error.RequiredToolMissing;
        }
        for (self.tools.items) |tool| {
            try function_tools.validate_name(tool.name.?);
            try check_json_depth(tool.current_arguments());
        }
        const state = try self.provider_state();
        errdefer if (state) |bytes| self.alloc.free(bytes);
        var content: ?[]u8 = null;
        errdefer if (content) |text| self.alloc.free(text);
        var calls: std.ArrayList(types.ToolCall) = .empty;
        errdefer {
            for (calls.items) |call| types.freeToolCall(self.alloc, call);
            calls.deinit(self.alloc);
        }
        try calls.ensureTotalCapacityPrecise(self.alloc, self.tools.items.len);
        for (self.tools.items) |*tool| {
            const arguments = try tool.take_arguments(self.alloc);
            errdefer self.alloc.free(arguments);
            const provisional_id = try self.restore_sent_again(tool, arguments);
            calls.appendAssumeCapacity(.{
                .id = tool.id.?,
                .name = tool.name.?,
                .arguments_json = arguments,
                .argument_integrity = tool.argument_integrity,
                .provisional_id = provisional_id,
            });
            tool.id = null;
            tool.name = null;
        }
        if (self.content.items.len != 0) content = try self.content.toOwnedSlice(self.alloc);
        const owned_calls = try calls.toOwnedSlice(self.alloc);
        const generation_id = self.generation_id;
        self.generation_id = null;
        self.phase = .closed;
        return .{ .completed = .{
            .completion = .{
                .content = content,
                .tool_calls = owned_calls,
                .generation_id = generation_id,
                .finish_reason = reason,
                .finish_reason_raw = stop.raw,
                .usage = self.final_usage(),
                .provider_state_json = state,
            },
            .ownership = .owned,
        } };
    }
};

fn error_code(root: std.json.ObjectMap) ?[]const u8 {
    const value = non_null(root, "error") orelse return null;
    if (value != .object) return null;
    const code = non_null(value.object, "code") orelse return null;
    return if (code == .string) code.string else null;
}

fn failure_kind(code: []const u8) stream_provider.FailureKind {
    const kinds = std.StaticStringMap(stream_provider.FailureKind).initComptime(.{
        .{ "invalid_request", .invalid_request },
        .{ "invalid_argument", .invalid_request },
        .{ "unauthenticated", .unauthorized },
        .{ "unauthorized", .unauthorized },
        .{ "permission_denied", .forbidden },
        .{ "forbidden", .forbidden },
        .{ "request_too_large", .request_too_large },
        .{ "payload_too_large", .request_too_large },
        .{ "rate_limit_exceeded", .rate_limited },
        .{ "resource_exhausted", .rate_limited },
        .{ "too_many_requests", .rate_limited },
        .{ "internal_error", .server_error },
        .{ "internal", .server_error },
        .{ "server_error", .server_error },
        .{ "bad_gateway", .bad_gateway },
        .{ "service_unavailable", .unavailable },
        .{ "unavailable", .unavailable },
        .{ "overloaded", .unavailable },
        .{ "gateway_timeout", .gateway_timeout },
        .{ "deadline_exceeded", .gateway_timeout },
    });
    return kinds.get(code) orelse .provider_error;
}

fn object(value: std.json.Value) Error!std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidEvent;
}

fn string(value: std.json.Value) Error![]const u8 {
    return if (value == .string) value.string else error.InvalidEvent;
}

fn non_null(fields: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const value = fields.get(key) orelse return null;
    return if (value == .null) null else value;
}

fn integer(value: std.json.Value) Error!i64 {
    return switch (value) {
        .integer => value.integer,
        .number_string => std.fmt.parseInt(i64, value.number_string, 10) catch error.InvalidEvent,
        else => error.InvalidEvent,
    };
}

fn index_value(value: std.json.Value) Error!usize {
    return std.math.cast(usize, try integer(value)) orelse error.InvalidEvent;
}

fn token_count(fields: std.json.ObjectMap, key: []const u8) Error!?u64 {
    const value = non_null(fields, key) orelse return null;
    return std.math.cast(u64, try integer(value)) orelse error.InvalidEvent;
}

fn detail_count(fields: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = non_null(fields, key) orelse return null;
    return std.math.cast(u64, integer(value) catch return null);
}

fn append_bounded(alloc: Allocator, destination: *std.ArrayList(u8), text: []const u8, limit: usize, failure: Error) Error!void {
    if (text.len > limit - destination.items.len) return failure;
    try destination.appendSlice(alloc, text);
}

fn emit(sink: stream_provider.EventSink, deltas: Deltas, cancel_flag: *const std.atomic.Value(bool)) Error!void {
    if (deltas.tool_started) |tool| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .tool_started = .{ .id = tool.id, .name = tool.name } });
    }
    if (deltas.reasoning) |text| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .reasoning_delta = text });
    }
    if (deltas.content) |text| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .content_delta = text });
    }
    if (deltas.tool_input) |text| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .tool_input_delta = text });
    }
}

pub fn consume_stream(
    alloc: Allocator,
    source: *std.Io.Reader,
    request: stream_provider.RequestData,
    limits: Limits,
    events: ?stream_provider.EventSink,
    cancel_flag: *const std.atomic.Value(bool),
    progress: ?sse.Progress,
) Error!stream_provider.Result {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    var reducer = try Reducer.init(alloc, request, limits);
    defer reducer.deinit();
    var framing = sse.Reader{ .max_event_bytes = limits.event_bytes, .progress = progress };
    defer framing.deinit(alloc);
    while (true) {
        const remaining = limits.total_wire_bytes - framing.total_bytes;
        const event_limited = limits.event_bytes < remaining;
        framing.max_total_bytes = framing.total_bytes + @min(limits.event_bytes, remaining);
        const data = framing.next(alloc, source, cancel_flag) catch |err| switch (err) {
            error.StreamTooLarge => return if (event_limited) error.EventTooLarge else error.StreamTooLarge,
            else => return err,
        };
        const chunk = data orelse {
            if (reducer.phase == .completed) return reducer.finish(cancel_flag.load(.seq_cst));
            return error.IncompleteStream;
        };
        const deltas = try reducer.accept(chunk, cancel_flag.load(.seq_cst));
        if (events) |sink| try emit(sink, deltas, cancel_flag);
        if (reducer.phase == .done or reducer.phase == .failed) return reducer.finish(cancel_flag.load(.seq_cst));
    }
}

const Recorder = struct {
    alloc: Allocator,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tool_input: std.ArrayList(u8) = .empty,
    started: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn sink(self: *Recorder) stream_provider.EventSink {
        return .{ .context = self, .emit_fn = emit_event };
    }

    fn emit_event(context: *anyopaque, event: stream_provider.Event) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.record(event) catch {
            self.failed = true;
        };
    }

    fn record(self: *Recorder, event: stream_provider.Event) !void {
        switch (event) {
            .content_delta => |text| try self.content.appendSlice(self.alloc, text),
            .reasoning_delta => |text| try self.reasoning.appendSlice(self.alloc, text),
            .tool_input_delta => |text| try self.tool_input.appendSlice(self.alloc, text),
            .tool_started => |tool| try self.started.print(self.alloc, "{s}:{s};", .{ tool.id, tool.name }),
            .tool_input_progress => {},
        }
    }

    fn deinit(self: *Recorder) void {
        self.content.deinit(self.alloc);
        self.reasoning.deinit(self.alloc);
        self.tool_input.deinit(self.alloc);
        self.started.deinit(self.alloc);
    }
};

const ParsedBody = struct {
    alloc: Allocator,
    bytes: []u8,
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *ParsedBody) void {
        self.parsed.deinit();
        self.alloc.free(self.bytes);
    }
};
