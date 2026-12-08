const std = @import("std");
const observation = @import("observation.zig");
const model_call_record = @import("model_call_record.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const runtime_gateway_step = @import("gateway_step.zig");
const compactor = @import("../../compactor/compactor.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const model_provider = @import("../../config/model_provider.zig");
const token_pass_team = @import("../../gateway/token_pass_team.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const gateway_error_format = @import("../../shared/gateway_error_format.zig");
const text_utils = @import("../../shared/text_utils.zig");
const types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const secret = @import("../../auth/secret.zig");
const runtime_deps = @import("deps.zig");
const credential_renewal = @import("credential_renewal.zig");

const Allocator = std.mem.Allocator;

pub const Request = struct {
    observer: ?*observation.Observer = null,
    purpose: observation.ModelPurpose = .auxiliary,
    stream_provider: agent_stream_provider.Provider,
    cooperative_pulse: ?agent_stream_provider.CooperativePulse = null,
    credential: agent_stream_provider.CredentialLease,
    session_id: ?[]const u8 = null,
    agent_trace: ?agent_stream_provider.AgentTrace = null,
    model: []const u8,
    retry_count: usize,
    cancel_flag: *std.atomic.Value(bool),
    provider_options: model_capabilities.ResolvedProviderOptions = .{},
    max_output_tokens: ?u32 = null,
    max_bytes: usize,
    trace_ctx: debug_trace.TraceContext,
    on_text: ?compactor.TextSink = null,
    system: []const u8,
    user: []const u8,
    conversation: ?agent_stream_provider.RequestData = null,
    usage_out: ?*types.Usage = null,
    model_calls: ?model_call_record.Sink = null,
};

pub const Reason = enum {
    transport,
    provider,
    tool_call,
    incomplete,
    truncated,
};

pub const Outcome = union(enum) {
    text: []u8,
    failed: struct {
        reason: Reason,
        detail: []u8,
        unauthorized: bool = false,
        renews_credential_on_replay: bool = false,
        context_overflow: bool = false,
    },
};

pub const Error = error{ Cancelled, OutOfMemory };

fn callPurpose(purpose: observation.ModelPurpose) types.ModelCallPurpose {
    return if (purpose == .compaction) .compaction else .turn;
}

pub fn complete(alloc: Allocator, request: Request) Error!Outcome {
    const outcome = try sendAndRead(alloc, request);
    if (outcome == .text or !request.cancel_flag.load(.seq_cst)) return outcome;
    alloc.free(outcome.failed.detail);
    return error.Cancelled;
}

fn sendAndRead(alloc: Allocator, request: Request) Error!Outcome {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = request.system }};
    const user: types.ChatMessage = .{ .role = .user, .content = request.user };
    const alone = [_]types.ChatMessage{user};
    const conversation = request.conversation;
    const messages: []const types.ChatMessage = if (conversation) |sent| joined: {
        const all = try alloc.alloc(types.ChatMessage, sent.messages.len + 1);
        @memcpy(all[0..sent.messages.len], sent.messages);
        all[sent.messages.len] = user;
        break :joined all;
    } else &alone;
    defer if (conversation != null) alloc.free(messages);
    var capture = StreamCapture{ .alloc = alloc, .max_bytes = request.max_bytes, .on_text = request.on_text };
    defer capture.deinit();
    var delivery = runtime_gateway_step.DeliveryCertainty.init();
    var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
    const started_ms = io_mod.milliTimestamp();
    var streamed = runtime_gateway_step.streamModelCompletion(
        request.stream_provider,
        alloc,
        .{
            .observer = request.observer,
            .purpose = request.purpose,
            .credential = request.credential,
            .session_id = request.session_id,
            .agent_trace = request.agent_trace,
            .model = request.model,
            .retry_count = request.retry_count,
            .instructions = if (conversation) |sent| sent.instructions else &instructions,
            .messages = messages,
            .tools = if (conversation) |sent| sent.tools else .{},
            .tool_choice = if (conversation) |sent| sent.tool_choice else .none,
            .vision_mode = if (conversation) |sent| sent.vision_mode else .unavailable,
            .verified_images = if (conversation) |sent| sent.verified_images else null,
            .provider_options = request.provider_options,
            .max_output_tokens = request.max_output_tokens,
            .budget = .{ .cancel_flag = request.cancel_flag },
            .content_capture_limit = request.max_bytes,
            .delivery = &delivery,
            .attempt_evidence = &attempt_evidence,
            .events = .{ .context = &capture, .emit_fn = onEvent },
            .admission = .{},
            .cancel_flag = request.cancel_flag,
            .trace_ctx = request.trace_ctx,
            .cooperative_pulse = request.cooperative_pulse,
        },
    ) catch |err| {
        if (request.model_calls) |sink| sink.record(model_call_record.ofError(
            sink.provider,
            request.model,
            callPurpose(request.purpose),
            started_ms,
            io_mod.milliTimestamp(),
            err == error.Cancelled,
            err,
        ));
        return switch (err) {
            error.Cancelled => error.Cancelled,
            error.OutOfMemory => error.OutOfMemory,
            else => failed(alloc, .transport, "err={s}", .{@errorName(err)}),
        };
    };
    defer streamed.deinit(alloc);
    if (request.model_calls) |sink| sink.record(model_call_record.ofSinkResult(
        sink,
        request.model,
        callPurpose(request.purpose),
        started_ms,
        io_mod.milliTimestamp(),
        &streamed,
        stoppedBeforeEnd(&streamed, request.cancel_flag, false),
    ));
    const completion = switch (streamed) {
        .failed => |failure| {
            const detail = failure.detail orelse "";
            const masked = try text_utils.maskSecrets(alloc, detail);
            defer if (masked.ptr != detail.ptr) alloc.free(masked);
            var detail_buf: [512]u8 = undefined;
            const safe_detail = debug_trace.preview(debug_trace.terminalPreview(&detail_buf, masked), 240);
            var outcome = try failed(alloc, .provider, "kind={s} detail={s}", .{ @tagName(failure.kind), safe_detail });
            outcome.failed.unauthorized = failure.kind == .unauthorized;
            outcome.failed.renews_credential_on_replay = failure.renews_credential_on_replay;
            outcome.failed.context_overflow = agent_stream_provider.isContextOverflow(failure);
            return outcome;
        },
        .completed => |completed| completed.completion,
    };
    if (request.usage_out) |usage| usage.* = completion.usage;
    if (capture.failed) return error.OutOfMemory;
    if (!capture.saw_content) if (completion.content) |content| capture.append(content) catch return error.OutOfMemory;
    if (capture.saw_tool_call or completion.tool_calls.len > 0) return failed(alloc, .tool_call, "", .{});
    if (completion.finish_reason != .stop) {
        return failed(alloc, .incomplete, "finish_reason={s} bytes={d}", .{ if (completion.finish_reason) |reason| @tagName(reason) else "missing", capture.text.items.len });
    }
    if (capture.observed_bytes > capture.text.items.len or !std.unicode.utf8ValidateSlice(capture.text.items)) {
        return failed(alloc, .truncated, "bytes={d}", .{capture.observed_bytes});
    }
    return .{ .text = try alloc.dupe(u8, capture.text.items) };
}

fn stoppedBeforeEnd(streamed: *const agent_stream_provider.Result, cancel_flag: *std.atomic.Value(bool), other_ends: bool) bool {
    if (!cancel_flag.load(.seq_cst)) return false;
    const completed = switch (streamed.*) {
        .completed => |completed| completed,
        .failed => return true,
    };
    const finish = completed.completion.finish_reason orelse return true;
    return !(finish == .stop or (other_ends and finish == .other));
}

fn providerFailed(alloc: Allocator, reason: compactor.FailureReason, comptime fmt: []const u8, args: anytype) compactor.CallError!compactor.ProviderReply {
    return .{ .failed = .{ .reason = reason, .detail = try alloc.print(fmt, args) } };
}

fn sameMessage(a: types.ChatMessage, b: types.ChatMessage) bool {
    if (a.role != b.role) return false;
    if (!std.mem.eql(u8, a.content orelse "", b.content orelse "")) return false;
    if (!std.mem.eql(u8, a.tool_call_id orelse "", b.tool_call_id orelse "")) return false;
    if (a.tool_calls.len != b.tool_calls.len or a.images.len != b.images.len) return false;
    for (a.tool_calls, b.tool_calls) |left, right| {
        if (!std.mem.eql(u8, left.id, right.id) or !std.mem.eql(u8, left.name, right.name) or !std.mem.eql(u8, left.arguments_json, right.arguments_json)) return false;
    }
    const left = a.provider_replay;
    const right = b.provider_replay;
    if ((left == null) != (right == null)) return false;
    if (left) |value| if (!std.mem.eql(u8, value.parts_json, right.?.parts_json)) return false;
    return true;
}

fn failed(alloc: Allocator, reason: Reason, comptime fmt: []const u8, args: anytype) Error!Outcome {
    return .{ .failed = .{ .reason = reason, .detail = try alloc.print(fmt, args) } };
}

const StreamCapture = struct {
    alloc: Allocator,
    max_bytes: usize,
    text: std.ArrayList(u8) = .empty,
    observed_bytes: usize = 0,
    saw_content: bool = false,
    saw_tool_call: bool = false,
    failed: bool = false,
    on_text: ?compactor.TextSink = null,

    fn deinit(self: *StreamCapture) void {
        self.text.deinit(self.alloc);
    }

    fn append(self: *StreamCapture, chunk: []const u8) !void {
        self.saw_content = self.saw_content or chunk.len > 0;
        self.observed_bytes +|= chunk.len;
        const room = self.max_bytes -| self.text.items.len;
        const kept = chunk[0..@min(chunk.len, room)];
        try self.text.appendSlice(self.alloc, kept);
        if (self.on_text) |sink| if (kept.len > 0) sink.write(kept);
    }
};

fn onEvent(raw: *anyopaque, event: agent_stream_provider.Event) void {
    const capture: *StreamCapture = @ptrCast(@alignCast(raw));
    switch (event) {
        .content_delta => |chunk| capture.append(chunk) catch {
            capture.failed = true;
        },
        .tool_started => capture.saw_tool_call = true,
        .reasoning_delta, .tool_input_delta, .tool_input_progress => {},
    }
}

pub const CompactorCaller = struct {
    observer: ?*observation.Observer = null,
    stream_provider: agent_stream_provider.Provider,
    cooperative_transport_pulse: ?agent_stream_provider.CooperativePulse = null,
    provider: model_provider.ProviderId,
    model: []const u8,
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    gateway_team: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    agent_trace: ?agent_stream_provider.AgentTrace = null,
    retry_count: usize,
    provider_options: model_capabilities.ResolvedProviderOptions = .{},
    max_output_tokens: ?u32 = null,
    capabilities_context: *anyopaque,
    capabilities_fn: *const fn (context: *anyopaque, model: []const u8) model_capabilities.Capabilities,
    conversation: ?agent_stream_provider.RequestData = null,
    model_calls: ?model_call_record.Sink = null,
    usage_total: ?*types.Usage = null,
    renewal_deps: ?*const runtime_deps.AgentRuntimeDeps = null,
    renewed: ?Renewed = null,
    renewal_tried: bool = false,

    pub const Renewed = struct {
        credential: runtime_deps.RefreshedGatewayCredential,
        mode: runtime_deps.CredentialRefreshMode,
    };

    pub fn deinit(self: *CompactorCaller) void {
        if (self.renewed) |renewed| credential_renewal.free(std.heap.c_allocator, renewed.credential);
        self.renewed = null;
    }

    pub fn takeRenewed(self: *CompactorCaller) ?Renewed {
        const renewed = self.renewed orelse return null;
        self.renewed = null;
        return renewed;
    }

    pub fn caller(self: *CompactorCaller) compactor.ModelCaller {
        return .{
            .context = self,
            .vtable = &.{ .capabilities = capabilities, .send = send, .compact_with_provider = compactWithProvider, .binds_reasoning = bindsReasoning },
            .model = self.model,
            .provider = self.provider,
            .credential_source = self.credential_source,
            .sends_after_conversation = self.conversation != null,
            .fallback_model = if (self.provider == .gateway) token_pass_team.compactionFallback(self.model) else null,
            .provider_compaction = if (self.provider == .gateway) self.stream_provider.providerCompaction(self.model) else null,
        };
    }

    fn bindsReasoning(context: *anyopaque, model: []const u8) bool {
        const self: *CompactorCaller = @ptrCast(@alignCast(context));
        return self.stream_provider.bindsReasoning(model);
    }

    fn compactWithProvider(context: *anyopaque, alloc: Allocator, call: compactor.ProviderCall) compactor.CallError!compactor.ProviderReply {
        const self: *CompactorCaller = @ptrCast(@alignCast(context));
        const sent = self.conversation orelse return providerFailed(alloc, .provider, "kind=no_conversation", .{});
        const kind = (if (self.provider == .gateway) self.stream_provider.providerCompaction(self.model) else null) orelse
            return providerFailed(alloc, .provider, "kind=unsupported model={s}", .{self.model});
        var conversation = sent;
        if (call.older) |older| {
            if (older.len > sent.messages.len) return providerFailed(alloc, .provider, "kind=prefix_mismatch older={d} sent={d}", .{ older.len, sent.messages.len });
            for (older, sent.messages[0..older.len], 0..) |projected, message, index| {
                if (!sameMessage(projected, message)) {
                    const left = projected.content orelse "";
                    const right = message.content orelse "";
                    return providerFailed(alloc, .provider, "kind=prefix_mismatch index={d} roles={s}/{s} content_bytes={d}/{d} first_diff={d} replay={}/{}", .{
                        index,                             @tagName(projected.role),        @tagName(message.role),
                        left.len,                          right.len,                       std.mem.findDiff(u8, left, right) orelse 0,
                        projected.provider_replay != null, message.provider_replay != null,
                    });
                }
            }
            conversation.messages = sent.messages[0..older.len];
        }
        conversation.provider_options.compaction = kind;
        conversation.provider_options.ultrafast = false;
        var attempt = try self.providerCompactionAttempt(alloc, call, conversation);
        if (attempt == .unauthorized and try self.renewCredential(call.trace_ctx, attempt.unauthorized.renews_credential_on_replay)) {
            attempt = try self.providerCompactionAttempt(alloc, call, conversation);
        }
        if (attempt == .updates_refused) {
            var labels_buffer: [256]u8 = undefined;
            var labels: std.Io.Writer = .fixed(&labels_buffer);
            const dropped = model_capabilities.sentEffortUpdates(conversation.provider_options, conversation.messages, &labels);
            debug_trace.logf("compaction", "effort updates dropped count={d} efforts={s} model={s} reason=the gateway's fallback refused them (HTTP 400 AI_UnsupportedFunctionalityError); the compaction request goes again once with the same reasoning", .{ dropped, labels.buffered(), self.model });
            conversation.provider_options.effort_updates = null;
            attempt = try self.providerCompactionAttempt(alloc, call, conversation);
        }
        return switch (attempt) {
            .reply => |reply| reply,
            .unauthorized => providerFailed(alloc, .provider, "kind=unauthorized", .{}),
            .updates_refused => providerFailed(alloc, .provider, "kind=invalid_request effort_updates_refused", .{}),
        };
    }

    fn carriesEffortUpdates(conversation: agent_stream_provider.RequestData) bool {
        var discard: std.Io.Writer.Discarding = .init(&.{});
        return model_capabilities.sentEffortUpdates(conversation.provider_options, conversation.messages, &discard.writer) > 0;
    }

    const ProviderAttempt = union(enum) {
        reply: compactor.ProviderReply,
        unauthorized: struct { renews_credential_on_replay: bool = false },
        updates_refused,
    };

    fn providerCompactionAttempt(self: *CompactorCaller, alloc: Allocator, call: compactor.ProviderCall, conversation: agent_stream_provider.RequestData) compactor.CallError!ProviderAttempt {
        const attempt = try self.sendProviderCompaction(alloc, call, conversation);
        if (attempt == .reply and attempt.reply == .block) return attempt;
        if (!call.cancel_flag.load(.seq_cst)) return attempt;
        if (attempt == .reply) alloc.free(attempt.reply.failed.detail);
        return error.Cancelled;
    }

    fn sendProviderCompaction(self: *CompactorCaller, alloc: Allocator, call: compactor.ProviderCall, conversation: agent_stream_provider.RequestData) compactor.CallError!ProviderAttempt {
        var capture = StreamCapture{ .alloc = alloc, .max_bytes = types.ProviderReplay.max_bytes };
        defer capture.deinit();
        var delivery = runtime_gateway_step.DeliveryCertainty.init();
        var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
        const started_ms = io_mod.milliTimestamp();
        var streamed = runtime_gateway_step.streamModelCompletion(
            self.stream_provider,
            alloc,
            .{
                .observer = self.observer,
                .purpose = .compaction,
                .credential = if (self.credential_source == .host_managed) .host_managed else .{ .direct = .{
                    .secret_bytes = self.api_key,
                    .source = self.credential_source,
                    .account_id = self.account_id,
                    .tenant_context = self.gateway_team,
                } },
                .session_id = self.session_id,
                .agent_trace = self.agent_trace,
                .model = self.model,
                .retry_count = self.retry_count,
                .instructions = conversation.instructions,
                .messages = conversation.messages,
                .tools = conversation.tools,
                .tool_choice = conversation.tool_choice,
                .vision_mode = conversation.vision_mode,
                .verified_images = conversation.verified_images,
                .provider_options = conversation.provider_options,
                .max_output_tokens = self.max_output_tokens,
                .budget = .{ .cancel_flag = call.cancel_flag },
                .content_capture_limit = null,
                .delivery = &delivery,
                .attempt_evidence = &attempt_evidence,
                .events = .{ .context = &capture, .emit_fn = onEvent },
                .admission = .{},
                .cancel_flag = call.cancel_flag,
                .trace_ctx = call.trace_ctx,
                .cooperative_pulse = self.cooperative_transport_pulse,
            },
        ) catch |err| {
            if (self.model_calls) |sink| sink.record(model_call_record.ofError(sink.provider, self.model, .compaction, started_ms, io_mod.milliTimestamp(), err == error.Cancelled, err));
            return switch (err) {
                error.Cancelled => error.Cancelled,
                error.OutOfMemory => error.OutOfMemory,
                else => ProviderAttempt{ .reply = try providerFailed(alloc, .transport, "err={s}", .{@errorName(err)}) },
            };
        };
        defer streamed.deinit(alloc);
        if (self.model_calls) |sink| sink.record(model_call_record.ofSinkResult(sink, self.model, .compaction, started_ms, io_mod.milliTimestamp(), &streamed, stoppedBeforeEnd(&streamed, call.cancel_flag, true)));
        const completion = switch (streamed) {
            .failed => |failure| {
                if (failure.kind == .unauthorized) return .{ .unauthorized = .{ .renews_credential_on_replay = failure.renews_credential_on_replay } };
                if (failure.kind == .invalid_request and carriesEffortUpdates(conversation) and
                    gateway_error_format.refusesEffortUpdates(alloc, failure.detail orelse ""))
                {
                    return .updates_refused;
                }
                return .{ .reply = try providerFailed(alloc, .provider, "kind={s}", .{@tagName(failure.kind)}) };
            },
            .completed => |completed| completed.completion,
        };
        if (capture.failed) return error.OutOfMemory;
        if (capture.saw_tool_call or completion.tool_calls.len > 0) return .{ .reply = try providerFailed(alloc, .tool_call, "", .{}) };
        if (completion.finish_reason != .stop and completion.finish_reason != .other) {
            return .{ .reply = try providerFailed(alloc, .incomplete, "finish_reason={s}", .{if (completion.finish_reason) |reason| @tagName(reason) else "missing"}) };
        }
        const parts = completion.provider_state_json orelse return .{ .reply = try providerFailed(alloc, .provider, "kind=no_block", .{}) };
        if (!self.stream_provider.holdsCompactionBlock(alloc, parts)) return .{ .reply = try providerFailed(alloc, .provider, "kind=no_block parts_bytes={d}", .{parts.len}) };
        const text = completion.content orelse "";
        if (!std.unicode.utf8ValidateSlice(text)) return .{ .reply = try providerFailed(alloc, .truncated, "bytes={d}", .{text.len}) };
        compactor.traceLog(false, "provider compaction block model={s} text_bytes={d} parts_bytes={d} input_tokens={any} cache_read_tokens={any}", .{ self.model, text.len, parts.len, completion.usage.input_tokens, completion.usage.cache_read_tokens });
        if (self.usage_total) |total| total.add(completion.usage);
        return .{ .reply = .{ .block = .{ .provider = try alloc.dupe(u8, self.provider.label()), .text = try alloc.dupe(u8, text), .parts_json = try alloc.dupe(u8, parts) } } };
    }

    fn capabilities(context: *anyopaque, model: []const u8) model_capabilities.Capabilities {
        const self: *CompactorCaller = @ptrCast(@alignCast(context));
        return self.capabilities_fn(self.capabilities_context, model);
    }

    fn completeCall(
        self: *CompactorCaller,
        alloc: Allocator,
        call: compactor.Call,
        conversation: ?agent_stream_provider.RequestData,
        options: model_capabilities.ResolvedProviderOptions,
        usage: *types.Usage,
    ) Error!Outcome {
        const own = std.mem.eql(u8, call.model, self.model);
        return complete(alloc, .{
            .observer = self.observer,
            .purpose = .compaction,
            .stream_provider = self.stream_provider,
            .cooperative_pulse = self.cooperative_transport_pulse,
            .credential = if (self.credential_source == .host_managed) .host_managed else .{ .direct = .{
                .secret_bytes = self.api_key,
                .source = self.credential_source,
                .account_id = self.account_id,
                .tenant_context = self.gateway_team,
            } },
            .session_id = self.session_id,
            .agent_trace = self.agent_trace,
            .model = call.model,
            .retry_count = self.retry_count,
            .cancel_flag = call.cancel_flag,
            .provider_options = options,
            .max_output_tokens = if (own) self.max_output_tokens else model_capabilities.requestOutputTokens(self.capabilities_fn(self.capabilities_context, call.model)),
            .max_bytes = call.max_bytes,
            .trace_ctx = call.trace_ctx,
            .on_text = call.on_text,
            .system = call.system,
            .user = call.user,
            .conversation = conversation,
            .usage_out = usage,
            .model_calls = self.model_calls,
        });
    }

    fn renewCredential(self: *CompactorCaller, trace_ctx: debug_trace.TraceContext, renews_on_replay: bool) Error!bool {
        if (renews_on_replay) {
            if (self.renewal_tried) return false;
            self.renewal_tried = true;
            return true;
        }
        const deps = self.renewal_deps orelse return false;
        if (self.renewal_tried) return false;
        self.renewal_tried = true;
        const alloc = std.heap.c_allocator;
        const rejected = try alloc.dupe(u8, self.api_key);
        defer secret.zeroAndFree(alloc, rejected);
        const renewal = try credential_renewal.renewRejected(deps, alloc, .{ .source = self.credential_source, .account_id = self.account_id }, rejected, trace_ctx);
        if (renewal.forced != null) if (renewal.stored) |stored| credential_renewal.free(alloc, stored);
        const newest = renewal.newest() orelse return false;
        self.renewed = .{ .credential = newest, .mode = if (renewal.forced != null) .force else .reload };
        self.api_key = newest.token;
        if (newest.gateway_team) |team| self.gateway_team = team;
        return renewal.resend;
    }

    fn send(context: *anyopaque, alloc: Allocator, call: compactor.Call) compactor.CallError!compactor.Reply {
        const self: *CompactorCaller = @ptrCast(@alignCast(context));
        const own = std.mem.eql(u8, call.model, self.model);
        var conversation: ?agent_stream_provider.RequestData = null;
        if (call.after_conversation) {
            if (!own or self.conversation == null) return .{ .failed = .{ .reason = .provider, .detail = try alloc.dupe(u8, "kind=no_conversation") } };
            conversation = self.conversation;
        }
        var options: model_capabilities.ResolvedProviderOptions = if (conversation) |sent| sent.provider_options else if (own) self.provider_options else .{
            .prompt_caching = self.provider_options.prompt_caching,
            .provider_order = self.provider_options.provider_order,
            .provider_strict = self.provider_options.provider_strict,
        };
        if (conversation == null) options.reasoning = call.reasoning;
        options.ultrafast = false;
        var usage: types.Usage = .{};
        var outcome = try self.completeCall(alloc, call, conversation, options, &usage);
        if (outcome == .failed and outcome.failed.unauthorized and try self.renewCredential(call.trace_ctx, outcome.failed.renews_credential_on_replay)) {
            alloc.free(outcome.failed.detail);
            usage = .{};
            outcome = try self.completeCall(alloc, call, conversation, options, &usage);
        }
        compactor.traceLog(false, "compaction model call model={s} after_conversation={} input_tokens={any} cache_read_tokens={any} cache_write_tokens={any} output_tokens={any}", .{
            call.model,               call.after_conversation, usage.input_tokens, usage.cache_read_tokens,
            usage.cache_write_tokens, usage.output_tokens,
        });
        if (self.usage_total) |total| total.add(usage);
        return switch (outcome) {
            .text => |text| .{ .text = text },
            .failed => |failure| .{ .failed = .{
                .reason = if (failure.context_overflow) .overflow else switch (failure.reason) {
                    .transport => .transport,
                    .provider => .provider,
                    .tool_call => .tool_call,
                    .incomplete => .incomplete,
                    .truncated => .truncated,
                },
                .detail = failure.detail,
            } },
        };
    }
};
