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
const served_model = @import("../core/config/served_model.zig");
const request_fragment = @import("../core/config/request_fragment.zig");
const model_provider = @import("../core/config/model_provider.zig");
const text_utils = @import("../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const Options = struct {
    tool_choice_mode: configured_provider.ToolChoiceMode = .omit,
    provider: ?*const model_provider.ProviderId = null,
    request_fields: request_fragment.Fragment = .{},
    effort_fields: ?request_fragment.Fragment = null,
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
    MalformedMessagesEvent,
    ConflictingIdentity,
    InvalidFinishReason,
    InconsistentFinishReason,
    IncompleteStream,
    StreamClosed,
    EventTooLarge,
    StreamTooLarge,
    TooManyEvents,
    TooManyBlocks,
    TooManyTools,
    IdentityTooLarge,
    ArgumentsTooLarge,
    ContentTooLarge,
    JsonTooDeep,
    Cancelled,
    ReadFailed,
};

const default_max_tokens = 4096;
const max_selected_tools = function_tools.max_selected_tools;
const max_name_bytes = function_tools.max_name_bytes;
const max_history_arguments_bytes = 1024 * 1024;
const max_error_detail_bytes = 64 * 1024;

fn validate_request(request: stream_provider.RequestData, effort_declared: bool) Error!void {
    try request.validatePrompt();
    configured_provider.validate_model_id(request.model) catch return error.InvalidModel;
    const options = request.provider_options;
    if (options.reasoning != null and !effort_declared) return error.UnsupportedProviderOption;
    if (options.fast or options.prompt_caching) return error.UnsupportedProviderOption;
    if (options.provider_order.len != 0) return error.UnsupportedProviderOption;
    if (request.response_format) |format| {
        if (format.schema != .object) return error.UnsupportedResponseFormat;
        function_tools.validate_name(format.name) catch return error.UnsupportedResponseFormat;
    }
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
        if (message.tool_calls.len > max_selected_tools) return error.TooManyTools;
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
    for (parsed.value.array.items) |block| try validate_replay_block(block);
    return parsed;
}

fn validate_replay_block(block: std.json.Value) Error!void {
    if (block != .object) return error.InvalidProviderState;
    const fields = block.object;
    const kind = fields.get("type") orelse return error.InvalidProviderState;
    if (kind != .string) return error.InvalidProviderState;
    const expected: []const []const u8 = if (std.mem.eql(u8, kind.string, "thinking"))
        &.{ "thinking", "signature" }
    else if (std.mem.eql(u8, kind.string, "redacted_thinking"))
        &.{"data"}
    else
        return error.InvalidProviderState;
    if (fields.keys().len != expected.len + 1) return error.InvalidProviderState;
    for (expected) |key| {
        const value = fields.get(key) orelse return error.InvalidProviderState;
        if (value != .string) return error.InvalidProviderState;
    }
}

pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, _: []const types.ToolCall, _: bool, reasoning: bool) Error!?types.ProviderReplay {
    const value = replay orelse return null;
    if (value.source.provider == .gateway) return error.InvalidProviderState;
    if (!reasoning) return null;
    var parsed = try parse_replay(alloc, value.parts_json);
    parsed.deinit();
    return value;
}

pub fn build_request(alloc: Allocator, input: stream_provider.RequestData, options: Options) Error![]u8 {
    try validate_request(input, options.effort_fields != null);
    var projected: ?[]types.ChatMessage = null;
    if (options.provider) |provider| {
        projected = try types.projectProviderReplay(alloc, input.messages, .{ .provider = provider.*, .model = input.model });
    } else {
        for (input.messages) |message| if (message.provider_replay != null) return error.UnsupportedReplay;
    }
    defer if (projected) |messages| alloc.free(messages);
    var request = input;
    request.messages = projected orelse input.messages;
    try validate_history(alloc, request.messages);
    var functions: std.ArrayList(function_tools.Function) = if (request.response_format == null)
        try function_tools.select_functions(alloc, request.tools, request.tool_choice, request.vision_mode)
    else
        .empty;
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
        error.InvalidProviderState, error.ReplayTooLarge, error.JsonTooDeep, error.ImageUnavailable, error.InvalidProviderPrompt => |failure| return failure,
        else => return error.InvalidToolSchema,
    };
    return out.toOwnedSlice();
}

fn write_request(writer: *std.Io.Writer, alloc: Allocator, request: stream_provider.RequestData, options: Options, functions: []const function_tools.Function, projection: *const tool_call_ids.Projection) !void {
    try writer.writeAll("{\"model\":");
    try text_utils.writeJsonCompact(request.model, writer);
    try writer.print(",\"max_tokens\":{d},\"stream\":true", .{request.max_output_tokens orelse default_max_tokens});
    try write_system(writer, alloc, request.instructions);
    try write_messages(writer, alloc, request, projection);
    if (request.response_format) |format| {
        try writer.writeAll(",\"tools\":[{\"name\":");
        try text_utils.writeJsonCompact(format.name, writer);
        if (format.description.len != 0) {
            try writer.writeAll(",\"description\":");
            try text_utils.writeJsonCompact(format.description, writer);
        }
        try writer.writeAll(",\"input_schema\":");
        try text_utils.writeJsonCompact(format.schema, writer);
        try writer.writeAll("}],\"tool_choice\":{\"type\":\"tool\",\"name\":");
        try text_utils.writeJsonCompact(format.name, writer);
        try writer.writeByte('}');
    } else if (functions.len != 0) {
        try writer.writeAll(",\"tools\":[");
        for (functions, 0..) |function, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try text_utils.writeJsonCompact(function.name, writer);
            try writer.writeAll(",\"description\":");
            try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, function.description);
            try writer.writeAll(",\"input_schema\":");
            switch (function.schema) {
                .builtin => |schema| try model_tool_schema.writeObjectSchema(alloc, writer, schema),
                .dynamic => |schema| try text_utils.writeJsonCompact(schema, writer),
            }
            try writer.writeByte('}');
        }
        try writer.writeByte(']');
        if (options.tool_choice_mode == .send) {
            const choice: types.ToolChoice = if (request.vision_mode == .required) .required else request.tool_choice;
            try writer.writeAll(switch (choice) {
                .auto => ",\"tool_choice\":{\"type\":\"auto\"}",
                .required => ",\"tool_choice\":{\"type\":\"any\"}",
                .none => ",\"tool_choice\":{\"type\":\"none\"}",
            });
        }
    }
    const effort_fields = if (request.provider_options.reasoning != null) options.effort_fields orelse request_fragment.Fragment{} else request_fragment.Fragment{};
    try request_fragment.write(writer, options.request_fields, effort_fields);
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
    try writer.writeAll(",\"system\":");
    try text_utils.writeJsonCompact(joined.items, writer);
}

const WireRole = enum { user, assistant };

const Turns = struct {
    writer: *std.Io.Writer,
    role: ?WireRole = null,
    blocks: usize = 0,

    fn begin_block(self: *Turns, role: WireRole) !void {
        if (self.role != role) {
            if (self.role == null and role != .user) return error.InvalidProviderPrompt;
            if (self.role != null) try self.writer.writeAll("]},");
            try self.writer.writeAll(switch (role) {
                .user => "{\"role\":\"user\",\"content\":[",
                .assistant => "{\"role\":\"assistant\",\"content\":[",
            });
            self.role = role;
            self.blocks = 0;
        }
        if (self.blocks != 0) try self.writer.writeByte(',');
        self.blocks += 1;
    }

    fn finish(self: *Turns) !void {
        if (self.role == null) return;
        try self.writer.writeAll("]}");
    }
};

fn write_messages(writer: *std.Io.Writer, alloc: Allocator, request: stream_provider.RequestData, projection: *const tool_call_ids.Projection) !void {
    try writer.writeAll(",\"messages\":[");
    var turns: Turns = .{ .writer = writer };
    const verified = request.verified_images orelse &.{};
    const verified_at = if (verified.len != 0) function_tools.last_user_index(request.messages) else null;
    for (request.messages, 0..) |message, index| switch (message.role) {
        .user => try write_user(&turns, alloc, message, if (verified_at == index) verified else &.{}),
        .assistant => try write_assistant(&turns, alloc, message, projection),
        .tool => try write_tool_result(&turns, message, projection),
        .system => return error.InvalidProviderPrompt,
    };
    try turns.finish();
    try writer.writeByte(']');
}

fn write_user(turns: *Turns, alloc: Allocator, message: types.ChatMessage, verified: []const image_attachments.VerifiedSnapshot) !void {
    if (non_empty(message.content)) |text| {
        try turns.begin_block(.user);
        try write_text_block(turns.writer, text);
    }
    for (message.images) |image| {
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, image, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ImageUnavailable,
        };
        defer snapshot.deinit(alloc);
        try turns.begin_block(.user);
        try write_image_block(turns.writer, snapshot.media_type, snapshot.bytes);
    }
    for (verified) |snapshot| {
        try turns.begin_block(.user);
        try write_image_block(turns.writer, snapshot.media_type, snapshot.bytes);
    }
}

fn write_assistant(turns: *Turns, alloc: Allocator, message: types.ChatMessage, projection: *const tool_call_ids.Projection) !void {
    if (message.provider_replay) |replay| {
        var parsed = try parse_replay(alloc, replay.parts_json);
        defer parsed.deinit();
        for (parsed.value.array.items) |block| {
            try turns.begin_block(.assistant);
            try text_utils.writeJsonCompact(block, turns.writer);
        }
    }
    if (non_empty(message.content)) |text| {
        try turns.begin_block(.assistant);
        try write_text_block(turns.writer, text);
    }
    for (message.tool_calls) |call| {
        try turns.begin_block(.assistant);
        const writer = turns.writer;
        try writer.writeAll("{\"type\":\"tool_use\",\"id\":");
        try text_utils.writeJsonCompact(projection.resolve(call.id), writer);
        try writer.writeAll(",\"name\":");
        try text_utils.writeJsonCompact(call.name, writer);
        try writer.writeAll(",\"input\":");
        try writer.writeAll(call.arguments_json);
        try writer.writeByte('}');
    }
}

fn write_tool_result(turns: *Turns, message: types.ChatMessage, projection: *const tool_call_ids.Projection) !void {
    try turns.begin_block(.user);
    const writer = turns.writer;
    const content = message.content.?;
    const retained: []const types.ToolImage = if (message.tool_result_memory) |memory| memory.tool_images else &.{};
    const images = if (function_tools.toolResultDenied(message)) &.{} else retained;
    try writer.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
    try text_utils.writeJsonCompact(projection.resolve(message.tool_call_id.?), writer);
    try writer.writeAll(",\"content\":");
    if (images.len == 0) {
        try text_utils.writeJsonCompact(content, writer);
    } else {
        try writer.writeByte('[');
        if (content.len != 0) {
            try write_text_block(writer, content);
            try writer.writeByte(',');
        }
        for (images, 0..) |image, index| {
            if (index != 0) try writer.writeByte(',');
            try writer.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
            try text_utils.writeJsonCompact(image.mime_type, writer);
            try writer.writeAll(",\"data\":");
            try text_utils.writeJsonCompact(image.data, writer);
            try writer.writeAll("}}");
        }
        try writer.writeByte(']');
    }
    if (message.tool_result_status == .failure) try writer.writeAll(",\"is_error\":true");
    try writer.writeByte('}');
}

fn write_text_block(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeAll("{\"type\":\"text\",\"text\":");
    try text_utils.writeJsonCompact(text, writer);
    try writer.writeByte('}');
}

fn write_image_block(writer: *std.Io.Writer, media_type: []const u8, bytes: []const u8) !void {
    try writer.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
    try text_utils.writeJsonCompact(media_type, writer);
    try writer.writeAll(",\"data\":\"");
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(offset + 3 * 1024, bytes.len);
        try std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encodeWriter(writer, bytes[offset..end]);
        offset = end;
    }
    try writer.writeAll("\"}}");
}

fn non_empty(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len == 0) null else value;
}

pub const Limits = struct {
    event_bytes: usize = 1024 * 1024,
    total_wire_bytes: usize = 32 * 1024 * 1024,
    events: usize = 100_000,
    blocks: usize = 1024,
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

const Block = struct {
    kind: enum { text, tool_use, thinking, redacted_thinking, ignored },
    slot: usize = 0,
    open: bool = true,
};

const Tool = struct {
    id: ?[]u8 = null,
    source_id: ?[]u8 = null,
    name: ?[]u8 = null,
    arguments: std.ArrayList(u8) = .empty,
    start_input: ?[]u8 = null,
    structured: bool = false,

    fn deinit(self: *Tool, alloc: Allocator) void {
        if (self.id) |id| alloc.free(id);
        if (self.source_id) |id| alloc.free(id);
        if (self.name) |name| alloc.free(name);
        self.arguments.deinit(alloc);
        if (self.start_input) |input| alloc.free(input);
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

const Thinking = struct {
    redacted: bool,
    text: std.ArrayList(u8) = .empty,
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
    cache_write: ?u64 = null,
};

const Reducer = struct {
    alloc: Allocator,
    limits: Limits,
    choice: types.ToolChoice,
    requested_model: []const u8,
    structured_name: ?[]const u8,
    call_ids: tool_call_ids.ReplyIds,
    blocks: std.ArrayList(Block) = .empty,
    tools: std.ArrayList(Tool) = .empty,
    thinking: std.ArrayList(Thinking) = .empty,
    content: std.ArrayList(u8) = .empty,
    generation_id: ?[]u8 = null,
    response_model: ?[]u8 = null,
    counts: Counts = .{},
    stop: ?Stop = null,
    failure: ?Failure = null,
    phase: enum { initial, streaming, done, failed, closed } = .initial,
    event_count: usize = 0,
    json_bytes: usize = 0,
    reasoning_bytes: usize = 0,

    fn init(alloc: Allocator, request: stream_provider.RequestData, limits: Limits) Error!Reducer {
        try validate_request(request, true);
        return .{
            .alloc = alloc,
            .limits = limits,
            .choice = request.tool_choice,
            .requested_model = request.model,
            .structured_name = if (request.response_format) |format| format.name else null,
            .call_ids = try tool_call_ids.ReplyIds.init(alloc, .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages }),
        };
    }

    fn deinit(self: *Reducer) void {
        self.call_ids.deinit();
        self.blocks.deinit(self.alloc);
        for (self.tools.items) |*tool| tool.deinit(self.alloc);
        self.tools.deinit(self.alloc);
        for (self.thinking.items) |*part| {
            part.text.deinit(self.alloc);
            part.signature.deinit(self.alloc);
        }
        self.thinking.deinit(self.alloc);
        self.content.deinit(self.alloc);
        if (self.generation_id) |id| self.alloc.free(id);
        if (self.response_model) |model| self.alloc.free(model);
        if (self.failure) |failure| self.alloc.free(failure.detail);
        self.* = undefined;
    }

    fn accept(self: *Reducer, data: []const u8, cancelled: bool) Error!Deltas {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        if (self.phase != .initial and self.phase != .streaming) return error.StreamClosed;
        if (data.len > self.limits.event_bytes) return error.EventTooLarge;
        if (data.len > self.limits.total_wire_bytes - self.json_bytes) return error.StreamTooLarge;
        self.json_bytes += data.len;
        if (self.event_count == self.limits.events) return error.TooManyEvents;
        self.event_count += 1;
        try check_json_depth(data);
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => return error.InvalidEvent,
            else => return error.MalformedMessagesEvent,
        };
        defer parsed.deinit();
        const root = try object(parsed.value);
        const kind = try string(root.get("type") orelse return error.InvalidEvent);
        if (std.mem.eql(u8, kind, "error")) {
            try self.accept_error(data, root);
            return .{};
        }
        if (std.mem.eql(u8, kind, "ping")) return .{};
        if (std.mem.eql(u8, kind, "message_start")) {
            try self.accept_message_start(root);
            return .{};
        }
        const message_events = [_][]const u8{ "content_block_start", "content_block_delta", "content_block_stop", "message_delta", "message_stop" };
        if (!function_tools.contains_name(&message_events, kind)) return .{};
        if (self.phase != .streaming) return error.InvalidEvent;
        if (std.mem.eql(u8, kind, "content_block_start")) return self.accept_block_start(root);
        if (std.mem.eql(u8, kind, "content_block_delta")) return self.accept_block_delta(root);
        if (std.mem.eql(u8, kind, "content_block_stop")) {
            (try self.open_block(root)).open = false;
            return .{};
        }
        if (std.mem.eql(u8, kind, "message_delta")) {
            try self.accept_message_delta(root);
            return .{};
        }
        self.phase = .done;
        return .{};
    }

    fn accept_message_start(self: *Reducer, root: std.json.ObjectMap) Error!void {
        if (self.phase != .initial) return error.InvalidEvent;
        const message = try object(root.get("message") orelse return error.InvalidEvent);
        if (non_null(message, "id")) |value| {
            const id = try string(value);
            if (id.len == 0) return error.InvalidEvent;
            if (id.len > self.limits.identity_bytes) return error.IdentityTooLarge;
            self.generation_id = try self.alloc.dupe(u8, id);
        }
        if (non_null(message, "model")) |value| {
            const model = try string(value);
            if (model.len != 0) self.response_model = try self.alloc.dupe(u8, model);
        }
        if (non_null(message, "usage")) |usage| try self.accept_usage(usage);
        self.phase = .streaming;
    }

    fn accept_block_start(self: *Reducer, root: std.json.ObjectMap) Error!Deltas {
        const index = try index_value(root.get("index") orelse return error.InvalidEvent);
        if (index != self.blocks.items.len) return error.InvalidEvent;
        if (index == self.limits.blocks) return error.TooManyBlocks;
        const block = try object(root.get("content_block") orelse return error.InvalidEvent);
        const kind = try string(block.get("type") orelse return error.InvalidEvent);
        try self.blocks.ensureUnusedCapacity(self.alloc, 1);
        if (std.mem.eql(u8, kind, "text")) {
            self.blocks.appendAssumeCapacity(.{ .kind = .text });
            const text = if (non_null(block, "text")) |value| try string(value) else "";
            return .{ .content = try self.append_text(text) };
        }
        if (std.mem.eql(u8, kind, "tool_use")) return self.start_tool(block);
        const redacted = std.mem.eql(u8, kind, "redacted_thinking");
        if (!redacted and !std.mem.eql(u8, kind, "thinking")) {
            self.blocks.appendAssumeCapacity(.{ .kind = .ignored });
            return .{};
        }
        try self.thinking.append(self.alloc, .{ .redacted = redacted });
        self.blocks.appendAssumeCapacity(.{ .kind = if (redacted) .redacted_thinking else .thinking, .slot = self.thinking.items.len - 1 });
        const part = &self.thinking.items[self.thinking.items.len - 1];
        if (redacted) {
            _ = try self.append_reasoning(&part.text, try string(block.get("data") orelse return error.InvalidEvent));
            return .{};
        }
        if (non_null(block, "signature")) |value| _ = try self.append_reasoning(&part.signature, try string(value));
        const text = if (non_null(block, "thinking")) |value| try string(value) else "";
        return .{ .reasoning = try self.append_reasoning(&part.text, text) };
    }

    fn start_tool(self: *Reducer, block: std.json.ObjectMap) Error!Deltas {
        const source_id = try self.tool_source_id(non_null(block, "id"));
        const name = try string(block.get("name") orelse return error.InvalidEvent);
        if (name.len > @min(max_name_bytes, self.limits.identity_bytes)) return error.IdentityTooLarge;
        const structured = if (self.structured_name) |expected| std.mem.eql(u8, expected, name) else false;
        if (self.structured_name != null and (!structured or self.tools.items.len != 0)) return error.UnexpectedToolCall;
        if (self.choice == .none and !structured) return error.UnexpectedToolCall;
        if (self.tools.items.len == self.limits.tool_calls) return error.TooManyTools;
        var tool: Tool = .{ .structured = structured };
        errdefer tool.deinit(self.alloc);
        tool.id = try self.alloc.dupe(u8, try self.call_ids.assign(source_id));
        if (source_id) |id| tool.source_id = try self.alloc.dupe(u8, id);
        tool.name = try self.alloc.dupe(u8, name);
        if (block.get("input")) |input| {
            if (input != .object) return error.InvalidEvent;
            if (input.object.keys().len != 0) {
                const encoded = try std.json.Stringify.valueAlloc(self.alloc, input, .{});
                tool.start_input = encoded;
                if (structured and encoded.len > self.limits.content_bytes) return error.ContentTooLarge;
                if (!structured and encoded.len > self.limits.arguments_bytes) return error.ArgumentsTooLarge;
            }
        }
        try self.tools.ensureUnusedCapacity(self.alloc, 1);
        self.blocks.appendAssumeCapacity(.{ .kind = .tool_use, .slot = self.tools.items.len });
        self.tools.appendAssumeCapacity(tool);
        if (structured) return .{};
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

    fn accept_block_delta(self: *Reducer, root: std.json.ObjectMap) Error!Deltas {
        const block = (try self.open_block(root)).*;
        const delta = try object(root.get("delta") orelse return error.InvalidEvent);
        const kind = try string(delta.get("type") orelse return error.InvalidEvent);
        const known = [_][]const u8{ "text_delta", "input_json_delta", "thinking_delta", "signature_delta" };
        if (!function_tools.contains_name(&known, kind) or block.kind == .ignored) return .{};
        if (std.mem.eql(u8, kind, "text_delta")) {
            if (block.kind != .text) return error.InvalidEvent;
            return .{ .content = try self.append_text(try string(delta.get("text") orelse return error.InvalidEvent)) };
        }
        if (std.mem.eql(u8, kind, "input_json_delta")) {
            if (block.kind != .tool_use) return error.InvalidEvent;
            const tool = &self.tools.items[block.slot];
            const partial = try string(delta.get("partial_json") orelse return error.InvalidEvent);
            if (tool.structured) {
                try append_bounded(self.alloc, &tool.arguments, partial, self.limits.content_bytes, error.ContentTooLarge);
                return .{};
            }
            const start = tool.arguments.items.len;
            try append_bounded(self.alloc, &tool.arguments, partial, self.limits.arguments_bytes, error.ArgumentsTooLarge);
            return .{ .tool_input = if (partial.len == 0) null else tool.arguments.items[start..] };
        }
        if (block.kind != .thinking) return error.InvalidEvent;
        const part = &self.thinking.items[block.slot];
        if (std.mem.eql(u8, kind, "signature_delta")) {
            _ = try self.append_reasoning(&part.signature, try string(delta.get("signature") orelse return error.InvalidEvent));
            return .{};
        }
        return .{ .reasoning = try self.append_reasoning(&part.text, try string(delta.get("thinking") orelse return error.InvalidEvent)) };
    }

    fn open_block(self: *Reducer, root: std.json.ObjectMap) Error!*Block {
        const index = try index_value(root.get("index") orelse return error.InvalidEvent);
        if (index >= self.blocks.items.len or !self.blocks.items[index].open) return error.InvalidEvent;
        return &self.blocks.items[index];
    }

    fn append_text(self: *Reducer, text: []const u8) Error!?[]const u8 {
        const start = self.content.items.len;
        try append_bounded(self.alloc, &self.content, text, self.limits.content_bytes, error.ContentTooLarge);
        if (self.structured_name != null or text.len == 0) return null;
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

    fn accept_message_delta(self: *Reducer, root: std.json.ObjectMap) Error!void {
        if (non_null(root, "delta")) |value| {
            const delta = try object(value);
            if (non_null(delta, "stop_reason")) |reason| {
                const raw = try string(reason);
                const stop: Stop = .{ .reason = finish_reason_of(raw), .raw = .init(raw) };
                if (self.stop) |prior| if (!std.mem.eql(u8, prior.raw.slice(), stop.raw.slice())) return error.InconsistentFinishReason;
                self.stop = stop;
            }
        }
        if (non_null(root, "usage")) |usage| try self.accept_usage(usage);
    }

    fn accept_usage(self: *Reducer, value: std.json.Value) Error!void {
        const fields = try object(value);
        if (try token_count(fields, "input_tokens")) |count| self.counts.input = count;
        if (try token_count(fields, "output_tokens")) |count| self.counts.output = count;
        if (detail_count(fields, "cache_read_input_tokens")) |count| self.counts.cache_read = count;
        if (detail_count(fields, "cache_creation_input_tokens")) |count| self.counts.cache_write = count;
    }

    fn accept_error(self: *Reducer, data: []const u8, root: std.json.ObjectMap) Error!void {
        const kind = if (error_type(root)) |name| failure_kind(name) else .provider_error;
        const detail = try self.alloc.dupe(u8, if (data.len > max_error_detail_bytes) "Provider error details exceeded the local limit" else data);
        self.failure = .{ .kind = kind, .detail = detail };
        self.phase = .failed;
    }

    fn final_usage(self: *const Reducer) types.Usage {
        const counts = self.counts;
        const reported = counts.input != null or counts.cache_read != null or counts.cache_write != null;
        return .{
            .input_tokens = if (reported) (counts.input orelse 0) +| (counts.cache_read orelse 0) +| (counts.cache_write orelse 0) else null,
            .output_tokens = counts.output,
            .cache_read_tokens = counts.cache_read,
            .cache_write_tokens = counts.cache_write,
        };
    }

    fn provider_state(self: *const Reducer) (Error || std.Io.Writer.Error)!?[]u8 {
        if (self.thinking.items.len == 0) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try out.writer.writeByte('[');
        for (self.thinking.items, 0..) |part, index| {
            if (index != 0) try out.writer.writeByte(',');
            if (part.redacted) {
                try out.writer.writeAll("{\"type\":\"redacted_thinking\",\"data\":");
                try text_utils.writeJsonCompact(part.text.items, &out.writer);
            } else {
                try out.writer.writeAll("{\"type\":\"thinking\",\"thinking\":");
                try text_utils.writeJsonCompact(part.text.items, &out.writer);
                try out.writer.writeAll(",\"signature\":");
                try text_utils.writeJsonCompact(part.signature.items, &out.writer);
            }
            try out.writer.writeByte('}');
        }
        try out.writer.writeByte(']');
        if (out.written().len > @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes)) return error.ReplayTooLarge;
        return try out.toOwnedSlice();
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
            .done => {},
            .initial, .streaming => return error.IncompleteStream,
        }
        const stop = self.stop orelse return error.InvalidFinishReason;
        var reason = stop.reason;
        if (self.structured_name != null) {
            if (self.tools.items.len != 0 and reason == .tool_calls) reason = .stop;
            if (reason == .tool_calls) return error.InconsistentFinishReason;
        } else if (reason == .stop or reason == .tool_calls) {
            if ((reason == .tool_calls) != (self.tools.items.len != 0)) return error.InconsistentFinishReason;
            if (self.choice == .required and self.tools.items.len == 0) return error.RequiredToolMissing;
        }
        for (self.tools.items) |tool| {
            if (!tool.structured) try function_tools.validate_name(tool.name.?);
            try check_json_depth(tool.arguments.items);
        }
        const state = self.provider_state() catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |failure| return failure,
        };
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
            if (tool.structured) {
                content = arguments;
                continue;
            }
            errdefer self.alloc.free(arguments);
            const provisional_id = try self.restore_sent_again(tool, arguments);
            calls.appendAssumeCapacity(.{ .id = tool.id.?, .name = tool.name.?, .arguments_json = arguments, .provisional_id = provisional_id });
            tool.id = null;
            tool.name = null;
        }
        if (content == null and self.content.items.len != 0) content = try self.content.toOwnedSlice(self.alloc);
        const served = try served_model.fromReply(self.alloc, self.requested_model, self.response_model);
        errdefer if (served) |model| self.alloc.free(model);
        const owned_calls = try calls.toOwnedSlice(self.alloc);
        const generation_id = self.generation_id;
        self.generation_id = null;
        self.phase = .closed;
        return .{ .completed = .{
            .completion = .{
                .content = content,
                .tool_calls = owned_calls,
                .generation_id = generation_id,
                .served_model = served,
                .finish_reason = reason,
                .finish_reason_raw = stop.raw,
                .usage = self.final_usage(),
                .provider_state_json = state,
            },
            .ownership = .owned,
        } };
    }
};

fn finish_reason_of(raw: []const u8) types.ProviderFinishReason {
    const reasons = [_]struct { []const u8, types.ProviderFinishReason }{
        .{ "end_turn", .stop },
        .{ "stop_sequence", .stop },
        .{ "tool_use", .tool_calls },
        .{ "max_tokens", .length },
        .{ "refusal", .content_filter },
    };
    for (reasons) |entry| if (std.mem.eql(u8, entry[0], raw)) return entry[1];
    return .provider_error;
}

fn error_type(root: std.json.ObjectMap) ?[]const u8 {
    const value = non_null(root, "error") orelse return null;
    if (value != .object) return null;
    const name = non_null(value.object, "type") orelse return null;
    return if (name == .string) name.string else null;
}

fn failure_kind(name: []const u8) stream_provider.FailureKind {
    const kinds = [_]struct { []const u8, stream_provider.FailureKind }{
        .{ "invalid_request_error", .invalid_request },
        .{ "authentication_error", .unauthorized },
        .{ "permission_error", .forbidden },
        .{ "request_too_large", .request_too_large },
        .{ "rate_limit_error", .rate_limited },
        .{ "api_error", .server_error },
        .{ "overloaded_error", .server_error },
        .{ "timeout_error", .gateway_timeout },
    };
    for (kinds) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return .provider_error;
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

pub fn consume_stream(alloc: Allocator, source: *std.Io.Reader, request: stream_provider.RequestData, limits: Limits, events: ?stream_provider.EventSink, cancel_flag: *const std.atomic.Value(bool), progress: ?sse.Progress) Error!stream_provider.Result {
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
        const chunk = data orelse return error.IncompleteStream;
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
