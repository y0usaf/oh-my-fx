const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const responses_protocol = @import("responses_protocol.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const request_fragment = @import("../core/config/request_fragment.zig");
const model_provider = @import("../core/config/model_provider.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const sse = @import("sse.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    tool_choice_mode: configured_provider.ToolChoiceMode = .omit,
    provider: *const model_provider.ProviderId,
    request_fields: request_fragment.Fragment = .{},
    effort_fields: ?request_fragment.Fragment = null,
    include_reasoning: bool = false,
};

const max_event_bytes: usize = 1024 * 1024;
const max_stream_bytes: usize = 64 * 1024 * 1024;
const max_events: usize = 100_000;
const max_tool_calls: usize = 128;
const max_tool_identity_bytes: usize = 1024;
const max_tool_arguments_bytes: usize = 4 * 1024 * 1024;
const max_provider_state_bytes: usize = 4 * 1024 * 1024;

const stream_limits = responses_protocol.StreamLimits{
    .aggregate_bytes = max_stream_bytes,
    .count_json_bytes = false,
    .events = max_events,
    .tool_calls = max_tool_calls,
    .tool_identity_bytes = max_tool_identity_bytes,
    .tool_arguments_bytes = max_tool_arguments_bytes,
    .provider_state_bytes = max_provider_state_bytes,
};

pub fn build_request(alloc: Allocator, request: stream_provider.RequestData, options: Options) ![]u8 {
    try request.validatePrompt();
    configured_provider.validate_model_id(request.model) catch return error.InvalidModel;
    const provider_options = request.provider_options;
    if (provider_options.reasoning != null and options.effort_fields == null) return error.UnsupportedProviderOption;
    if (provider_options.fast or provider_options.prompt_caching or provider_options.provider_order.len != 0) return error.UnsupportedProviderOption;
    if (request.max_output_tokens == 0) return error.InvalidOutputLimit;
    if (request.response_format) |format| if (format.schema != .object) return error.UnsupportedResponseFormat;
    const budget: image_attachments.CaptureBudget = if (request.budget) |value|
        .{ .deadline = value.deadline, .cancel_flag = value.cancel_flag }
    else
        .{};
    try budget.check();
    const projected = try types.projectProviderReplay(alloc, request.messages, .{ .provider = options.provider.*, .model = request.model });
    defer if (projected) |messages| alloc.free(messages);
    if (projected != null) debug_trace.logf("gateway", "provider_replay_omitted reason=source_mismatch", .{});

    var instructions: std.Io.Writer.Allocating = .init(alloc);
    defer instructions.deinit();
    for (request.instructions) |instruction| {
        const text = instruction.content.?;
        if (text.len == 0) continue;
        if (instructions.written().len > 0) try instructions.writer.writeAll("\n\n");
        try instructions.writer.writeAll(text);
    }

    var tools = try selectTools(alloc, request);
    defer tools.deinit(alloc);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"model\":");
    try text_utils.writeJsonCompact(request.model, writer);
    try writer.writeAll(",\"stream\":true,\"store\":false");
    try writer.writeAll(",\"input\":[");
    const has_system = instructions.written().len > 0;
    var system_end: usize = 0;
    if (has_system) {
        try writer.writeAll("{\"role\":\"system\",\"content\":[{\"type\":\"input_text\",\"text\":");
        try text_utils.writeJsonCompact(instructions.written(), writer);
        try writer.writeAll("}]}");
        system_end = out.written().len;
        try writer.writeByte(',');
    }
    const items_start = out.written().len;
    try responses_protocol.writeInput(writer, std.heap.c_allocator, projected orelse request.messages, request.verified_images, .{
        .tool_calls = max_tool_calls,
        .tool_identity_bytes = max_tool_identity_bytes,
        .tool_arguments_bytes = max_tool_arguments_bytes,
        .provider_state_bytes = max_provider_state_bytes,
    }, budget);
    if (has_system and out.written().len == items_start) out.shrinkRetainingCapacity(system_end);
    try writer.writeByte(']');
    const tool_count = if (request.tool_choice == .none) 0 else try responses_protocol.writeTools(writer, alloc, tools.selection);
    if (tool_count > 0) {
        if (options.tool_choice_mode == .send) {
            const choice: types.ToolChoice = if (request.vision_mode == .required) .required else request.tool_choice;
            try writer.writeAll(",\"tool_choice\":");
            try text_utils.writeJsonCompact(@tagName(choice), writer);
        }
        if (provider_options.parallel_tool_calls) |parallel| {
            try writer.writeAll(",\"parallel_tool_calls\":");
            try text_utils.writeJsonCompact(parallel, writer);
        }
    }
    if (options.include_reasoning) try writer.writeAll(",\"include\":[\"reasoning.encrypted_content\"]");
    if (request.response_format) |format| {
        try writer.writeAll(",\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":");
        try text_utils.writeJsonCompact(format.name, writer);
        if (format.description.len != 0) {
            try writer.writeAll(",\"description\":");
            try text_utils.writeJsonCompact(format.description, writer);
        }
        try writer.writeAll(",\"schema\":");
        try text_utils.writeJsonCompact(format.schema, writer);
        try writer.writeAll(",\"strict\":true}}");
    }
    if (request.max_output_tokens) |limit| try fmt_rt.print(writer, ",\"max_output_tokens\":{d}", .{limit});
    const effort_fields = if (provider_options.reasoning != null) options.effort_fields orelse request_fragment.Fragment{} else request_fragment.Fragment{};
    try request_fragment.write(writer, options.request_fields, effort_fields);
    try writer.writeByte('}');
    return out.toOwnedSlice();
}

const SelectedTools = struct {
    selection: stream_provider.ToolSelection,
    added: ?[]model_tool_schema.FunctionSchema = null,

    fn deinit(self: *SelectedTools, alloc: Allocator) void {
        if (self.added) |functions| alloc.free(functions);
        self.* = undefined;
    }
};

fn selectTools(alloc: Allocator, request: stream_provider.RequestData) !SelectedTools {
    const tools = request.tools;
    if (request.vision_mode == .unavailable) return .{ .selection = tools };
    const vision = tools.registry.lookup("vision") orelse return error.InvalidToolSelection;
    if (request.vision_mode == .required) {
        const only: []const model_tool_schema.FunctionSchema = (&vision.model_schema)[0..1];
        return .{ .selection = .{ .registry = tools.registry, .additional_functions = only } };
    }
    for (tools.advertised_names) |name| if (std.mem.eql(u8, name, "vision")) return .{ .selection = tools };
    for (tools.additional_functions) |function| if (std.mem.eql(u8, function.name, "vision")) return .{ .selection = tools };
    const functions = try std.mem.concat(alloc, model_tool_schema.FunctionSchema, &.{ tools.additional_functions, &.{vision.model_schema} });
    var selection = tools;
    selection.additional_functions = functions;
    return .{ .selection = selection, .added = functions };
}

pub fn consume(alloc: Allocator, reader: *std.Io.Reader, request: stream_provider.ModelRequest, progress: ?sse.Progress) !stream_provider.Result {
    var events = request.events;
    var reducer = try responses_protocol.Reducer.init(alloc, .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages });
    defer reducer.deinit(alloc);
    reducer.requested_model = request.model;
    var lines: sse.Reader = .{ .max_event_bytes = max_event_bytes, .max_total_bytes = max_stream_bytes, .progress = progress };
    defer lines.deinit(alloc);
    const callbacks = responses_protocol.StreamCallbacks{
        .context = &events,
        .on_content = stream_provider.EventSink.onContentChunk,
        .on_tool_start = stream_provider.EventSink.onToolStart,
        .on_reasoning = stream_provider.EventSink.onReasoningChunk,
        .on_tool_input = stream_provider.EventSink.onToolInputChunk,
    };
    while (lines.next(alloc, reader, request.cancel_flag) catch |err| return named(err)) |json_text| {
        if (std.mem.eql(u8, json_text, "[DONE]")) break;
        if (reducer.applyJson(alloc, json_text, callbacks, request.cancel_flag, request.content_capture_limit, stream_limits) catch |err| return named(err)) break;
    }
    const completion = reducer.finish(alloc, request.cancel_flag, stream_limits) catch |err| return named(err);
    return .{ .completed = .{ .completion = completion, .ownership = .owned } };
}

fn named(err: anyerror) anyerror {
    return switch (err) {
        error.InvalidEvent => error.InvalidResponsesEvent,
        error.MalformedEvent => error.MalformedResponsesEvent,
        error.EventTooLarge => error.ResponsesEventTooLarge,
        error.StreamIncomplete => error.ResponsesStreamIncomplete,
        else => err,
    };
}

const RecordedEvents = struct {
    content: std.ArrayList(u8) = .empty,

    fn emit(raw: *anyopaque, event: stream_provider.Event) void {
        const self: *RecordedEvents = @ptrCast(@alignCast(raw));
        switch (event) {
            .content_delta => |text| self.content.appendSlice(std.testing.allocator, text) catch {},
            else => {},
        }
    }
};
