const std = @import("std");
const codec = @import("chat_completions_protocol.zig");
const definitions = @import("../core/config/configured_provider.zig");
const streams = @import("../core/agent/stream_provider.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const catalog = @import("../core/gateway/model_catalog.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_catalog_metadata = @import("../core/gateway/model_catalog_metadata.zig");
const classifier = @import("../core/permissions/auto_classifier.zig");
const gateway_step = @import("../core/agent/runtime/gateway_step.zig");
const review_messages = @import("vercel_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const types = @import("../core/shared/types.zig");
const model_provider = @import("../core/config/model_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const sse = @import("sse.zig");
const gateway_client = @import("client.zig");
const transport = @import("configured_transport.zig");
const responses = @import("configured_responses.zig");
const responses_protocol = @import("responses_protocol.zig");
const anthropic_messages = @import("anthropic_messages_protocol.zig");
const request_fragment = @import("../core/config/request_fragment.zig");
const Allocator = std.mem.Allocator;

pub fn bundle(definition: *const definitions.Definition) provider_set.Bundle {
    const context: *anyopaque = @ptrCast(@constCast(definition));
    return .{
        .capabilities = .{ .vision_fallback = definition.vision_model != null, .vision_model = definition.vision_model },
        .title_model = definition.title_model,
        .agent_stream = .{ .context = context, .stream_fn = stream, .build_request_fn = build, .project_replay_fn = replay_projection(definition.protocol), .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm, .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic },
        .model_catalog = model_catalog_provider(definition),
        .cli_model_catalog = .{ .context = context, .fetch_fn = fetch_cli_catalog },
        .permission_reviewer = .{ .context = context, .review_fn = review },
    };
}

fn model_catalog_provider(definition: *const definitions.Definition) catalog.Provider {
    const context: *anyopaque = @ptrCast(@constCast(definition));
    return .{
        .context = context,
        .fetch_fn = fetch_catalog,
        .lookup_capabilities_fn = lookup_capabilities,
        .provider_id = bound_identity(definition),
        .fetch_starts_helper = definition.auth == .command and definition.fetch_models,
    };
}

pub fn declared_model_catalog_provider(definition: *const definitions.Definition) catalog.Provider {
    const context: *anyopaque = @ptrCast(@constCast(definition));
    return .{ .context = context, .fetch_fn = fetch_declared_catalog, .lookup_capabilities_fn = lookup_capabilities, .provider_id = bound_identity(definition) };
}

fn definition_at(raw: ?*anyopaque) *const definitions.Definition {
    return @ptrCast(@alignCast(raw.?));
}

fn bound_identity(definition: *const definitions.Definition) model_provider.ProviderId {
    var identity = model_provider.parse(definition.id).?;
    identity.configured.binding = definition.binding_identity();
    return identity;
}

fn build(raw: ?*anyopaque, alloc: Allocator, request: streams.RequestData) ![]u8 {
    return build_for(definition_at(raw), alloc, request);
}

pub fn build_for(definition: *const definitions.Definition, alloc: Allocator, request: streams.RequestData) ![]u8 {
    const identity = bound_identity(definition);
    if (debug_trace.isScopeEnabled("gateway")) {
        for (request.messages) |message| if (message.provider_replay) |replay| {
            if (!replay.matches(.{ .provider = identity, .model = request.model })) {
                debug_trace.logf("gateway", "provider_replay_omitted reason=source_mismatch", .{});
                break;
            }
        };
    }
    const metadata = definition.metadata_for(request.model);
    const request_fields: request_fragment.Fragment = if (metadata) |known| known.request orelse .{} else .{};
    const level = effort_fields(metadata, request.provider_options.reasoning);
    return switch (definition.protocol) {
        .@"openai-chat-completions" => codec.build_request(alloc, request, .{
            .tool_choice_mode = definition.tool_choice_mode,
            .provider = &identity,
            .output_limit_field = if (metadata) |known| known.output_limit_field orelse .max_tokens else .max_tokens,
            .request_fields = request_fields,
            .effort_fields = level,
        }),
        .@"openai-responses" => responses.build_request(alloc, request, .{
            .tool_choice_mode = definition.tool_choice_mode,
            .provider = &identity,
            .request_fields = request_fields,
            .effort_fields = level,
            .include_reasoning = declares_efforts(metadata),
        }),
        .@"anthropic-messages" => anthropic_messages.build_request(alloc, request, .{
            .tool_choice_mode = definition.tool_choice_mode,
            .provider = &identity,
            .request_fields = request_fields,
            .effort_fields = level,
        }),
    };
}

fn consumer(protocol: definitions.Protocol) transport.ConsumeFn {
    return switch (protocol) {
        .@"openai-chat-completions" => consume,
        .@"openai-responses" => responses.consume,
        .@"anthropic-messages" => consume_messages,
    };
}

fn replay_projection(protocol: definitions.Protocol) *const fn (Allocator, ?types.ProviderReplay, []const types.ToolCall, bool, bool) anyerror!?types.ProviderReplay {
    return switch (protocol) {
        .@"openai-chat-completions" => project_replay,
        .@"openai-responses" => responses_protocol.selectReplayParts,
        .@"anthropic-messages" => anthropic_messages.project_replay,
    };
}

fn declares_efforts(metadata: ?definitions.ModelMetadata) bool {
    const known = metadata orelse return false;
    const levels = known.reasoning_efforts orelse return false;
    return levels.len != 0;
}

fn effort_fields(metadata: ?definitions.ModelMetadata, effort: ?types.ReasoningEffort) ?request_fragment.Fragment {
    const known = metadata orelse return null;
    const chosen = effort orelse return null;
    const level = known.effort(chosen.label()) orelse return null;
    return level.fields;
}

pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, text: bool, reasoning: bool) !?types.ProviderReplay {
    const selected = try codec.project_replay(alloc, replay, calls, text, reasoning);
    if (replay != null and selected == null) debug_trace.logf("gateway", "provider_replay_omitted reason={s}", .{if (reasoning) "associated_calls_removed" else "reasoning_removed"});
    return selected;
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: streams.ModelRequest) !streams.Result {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    _ = try transport.tokenOf(definition_at(raw), request);
    const payload = request.prepared_request_body orelse try build(raw, alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const definition = definition_at(raw);
    return transport.send(alloc, definition, request, payload, consumer(definition.protocol));
}

pub fn consume(alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest, progress: ?sse.Progress) !streams.Result {
    var limits: codec.Limits = .{};
    if (request.content_capture_limit) |limit| limits.content_bytes = @min(limit, limits.content_bytes);
    return codec.consume_stream(alloc, reader, request.data(), limits, request.events, request.cancel_flag, progress);
}

fn consume_messages(alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest, progress: ?sse.Progress) !streams.Result {
    var limits: anthropic_messages.Limits = .{};
    if (request.content_capture_limit) |limit| limits.content_bytes = @min(limit, limits.content_bytes);
    return anthropic_messages.consume_stream(alloc, reader, request.data(), limits, request.events, request.cancel_flag, progress);
}

fn metadata_entry(metadata: definitions.ModelMetadata) catalog.ModelCatalogEntry {
    const vision = metadata.supports_vision orelse false;
    return .{
        .id = @constCast(metadata.id),
        .model_type = @constCast("language"),
        .has_reasoning = if (metadata.reasoning_efforts) |levels| levels.len > 0 else false,
        .has_tool_use = metadata.supports_tool_use orelse false,
        .has_vision = vision,
        .has_file_input = vision,
        .context_window = metadata.context_window orelse 0,
        .max_tokens = metadata.max_output_tokens orelse 0,
    };
}

fn effort_options(metadata: definitions.ModelMetadata) model_capabilities.ReasoningEffortOptions {
    var options: model_capabilities.ReasoningEffortOptions = .{};
    for (metadata.reasoning_efforts orelse return options) |level| {
        options.values[options.len] = types.ReasoningEffort.parse(level.name) orelse continue;
        options.len += 1;
    }
    return options;
}

fn lookup_capabilities(raw: ?*anyopaque, model: []const u8) model_capabilities.Capabilities {
    const metadata = definition_at(raw).metadata_for(model) orelse return .{};
    var listed = model_catalog_metadata.fromCatalogEntry(metadata_entry(metadata));
    listed.reasoning_efforts = effort_options(metadata);
    return model_capabilities.mergeCapabilities(.{}, listed);
}

fn fetch_catalog(raw: ?*anyopaque, alloc: Allocator, input: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    var loaded = try load_models(definition_at(raw), alloc, input.cancel_flag);
    if (loaded.failure == .cancelled) {
        catalog.freeModelCatalog(alloc, &loaded.entries);
        return .{ .failure = .{ .category = .cancellation } };
    }
    return .{ .catalog = loaded.entries };
}

fn fetch_declared_catalog(raw: ?*anyopaque, alloc: Allocator, input: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    return .{ .catalog = try declared_entries(definition_at(raw), alloc) };
}

const LoadedModels = struct {
    entries: std.ArrayList(catalog.ModelCatalogEntry),
    failure: ?transport.ModelsFailure = null,
};

fn declared_entries(definition: *const definitions.Definition, alloc: Allocator) Allocator.Error!std.ArrayList(catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(catalog.ModelCatalogEntry) = .empty;
    errdefer catalog.freeModelCatalog(alloc, &entries);
    for (definition.model_metadata) |declared| {
        try append_entry(alloc, &entries, definition.metadata_for(declared.id).?);
    }
    return entries;
}

fn load_models(definition: *const definitions.Definition, alloc: Allocator, cancel_flag: ?*std.atomic.Value(bool)) Allocator.Error!LoadedModels {
    var entries = try declared_entries(definition, alloc);
    errdefer catalog.freeModelCatalog(alloc, &entries);
    if (!definition.fetch_models) return .{ .entries = entries };
    var served = try transport.fetchModelIds(alloc, definition, cancel_flag);
    switch (served) {
        .failure => |failure| {
            debug_trace.logf("gateway", "event=configured_models_unavailable connection={s} reason={t}", .{ definition.id, failure });
            return .{ .entries = entries, .failure = failure };
        },
        .ids => |*ids| {
            defer transport.freeIds(alloc, ids);
            for (ids.items) |id| {
                if (definition.model(id) != null) continue;
                try append_entry(alloc, &entries, definition.metadata_for(id) orelse .{ .id = id });
            }
        },
    }
    return .{ .entries = entries };
}

fn append_entry(alloc: Allocator, entries: *std.ArrayList(catalog.ModelCatalogEntry), metadata: definitions.ModelMetadata) Allocator.Error!void {
    var entry = metadata_entry(metadata);
    entry.id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(entry.id);
    entry.model_type = try alloc.dupe(u8, entry.model_type);
    errdefer alloc.free(entry.model_type);
    errdefer entry.reasoning_efforts.deinit(alloc);
    try entry.reasoning_efforts.appendSlice(alloc, effort_options(metadata).slice());
    try entries.append(alloc, entry);
}

fn fetch_cli_catalog(raw: ?*anyopaque, alloc: Allocator, input: gateway_provider.CliModelCatalogInput) gateway_provider.CliModelCatalogResult {
    const provenance = catalog.Provenance{ .access = catalog.AccessMetadata.init(input.access) };
    const exhausted: gateway_provider.CliModelCatalogResult = .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .resource_exhausted } } };
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .cancellation } } };
    const definition = definition_at(raw);
    var loaded = load_models(definition, alloc, input.cancel_flag) catch return exhausted;
    defer catalog.freeModelCatalog(alloc, &loaded.entries);
    if (loaded.failure == .cancelled) return .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .cancellation } } };
    var ids = catalog.projectModelIds(alloc, loaded.entries.items) catch return exhausted;
    const notice = if (loaded.failure) |failure|
        alloc.print("could not get the model list of {s}: {s}; showing the models in settings", .{ definition.id, failure.text() }) catch {
            for (ids.items) |id| alloc.free(id);
            ids.deinit(alloc);
            return exhausted;
        }
    else
        null;
    return .{ .loaded = .{ .ids = ids, .provenance = provenance, .notice = notice } };
}

const Review = struct { definition: *const definitions.Definition, input: classifier.ProviderInput };
fn review(raw: ?*anyopaque, alloc: Allocator, input: classifier.ProviderInput, request: classifier.ReviewRequest) !classifier.ParseOutcome {
    var state = Review{ .definition = definition_at(raw), .input = input };
    return classifier.Reviewer.withTransportModel(.{ .context = &state, .build_fn = build_review, .send_fn = send_review }, input.cancel_flag, classifier.Reviewer.default_timeout_ms, state.definition.reviewer_model orelse request.review_turn.model).review(alloc, request);
}
fn build_review(raw: *anyopaque, alloc: Allocator, model: []const u8, _: []const u8, instructions: []const types.ChatMessage, messages: []const types.ChatMessage, follow_up: []const types.ChatMessage, target_id: []const u8, deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool)) ![]u8 {
    if (follow_up.len > 0) return error.ReadTurnsUnsupported;
    const state: *Review = @ptrCast(@alignCast(raw));
    const context = try review_messages.pendingToolReviewContext(alloc, messages, target_id, deadline, cancel);
    debug_trace.logf("permission", "event=auto_review_pending_call_omitted reason=chat_completions_text_only target_call_id={s}", .{target_id});
    const output_limit = if (state.definition.metadata_for(model)) |metadata| @min(metadata.max_output_tokens orelse 2048, 2048) else 2048;
    return build(@ptrCast(@constCast(state.definition)), alloc, .{ .model = model, .instructions = instructions, .messages = context, .tools = .{ .additional_functions = &.{classifier.function_schema} }, .tool_choice = .required, .provider_options = .{}, .max_output_tokens = output_limit });
}

fn ignore_event(_: *anyopaque, _: streams.Event) void {}
fn free_result(raw: *anyopaque, alloc: Allocator) void {
    const result: *streams.Result = @ptrCast(@alignCast(raw));
    result.deinit(alloc);
    alloc.destroy(result);
}
fn send_review(raw: *anyopaque, alloc: Allocator, model: []const u8, payload: []const u8, deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool)) !classifier.TransportOutcome {
    const state: *Review = @ptrCast(@alignCast(raw));
    var delivery: streams.DeliveryCertainty = .init();
    var evidence: streams.AttemptEvidence = .{};
    var event_context: u8 = 0;
    var review_stream = bundle(state.definition).agent_stream.?;
    review_stream.trace_name = state.definition.id;
    const sent = gateway_step.streamModelCompletion(review_stream, alloc, .{
        .credential = .{ .direct = .{ .secret_bytes = state.input.credential, .source = state.input.credential_source } },
        .model = model,
        .retry_count = 1,
        .messages = &.{},
        .tools = .{ .additional_functions = &.{classifier.function_schema} },
        .tool_choice = .required,
        .provider_options = .{},
        .prepared_request_body = payload,
        .trace_ctx = .{},
        .content_capture_limit = 16 * 1024,
        .deadline = deadline,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &event_context, .emit_fn = ignore_event },
        .cancel_flag = cancel,
    });
    return reviewSendOutcome(alloc, sent, cancel.load(.seq_cst));
}

fn reviewSendOutcome(alloc: Allocator, sent: anyerror!streams.Result, cancelled: bool) !classifier.TransportOutcome {
    var result = sent catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.RequiredToolMissing and !cancelled) return .{ .completion = .{ .completion = .{} } };
        return classifier.TransportOutcome.ofSendError(err, cancelled, gateway_client.networkFailureCause(err));
    };
    errdefer result.deinit(alloc);
    if (cancelled) {
        result.deinit(alloc);
        return .cancelled;
    }
    if (result == .failed) {
        const failure = classifier.TransportFailure.ofProvider(result.failed);
        result.deinit(alloc);
        return .{ .failed = failure };
    }
    if (result.completed.completion.finish_reason == .length) {
        result.deinit(alloc);
        return .{ .failed = .{ .kind = .rejected, .error_name = "output_limit" } };
    }
    if (classifier.TransportFailure.ofFinishReason(result.completed.completion.finish_reason)) |failure| {
        result.deinit(alloc);
        return .{ .failed = failure };
    }
    const owned = try alloc.create(streams.Result);
    owned.* = result;
    return .{ .completion = .{ .completion = owned.completed.completion, .context = owned, .deinit_fn = free_result } };
}
