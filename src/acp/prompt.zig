const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const observation = @import("../core/agent/runtime/observation.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const std_builtin = @import("builtin");
const continuation = @import("../core/continuation/continuation.zig");
const command_admission = @import("../core/permissions/command_admission.zig");
const auth_runtime = @import("../core/auth/auth_runtime.zig");
const credentials = @import("../core/auth/credentials.zig");
const secret = @import("../core/auth/secret.zig");
const model_provider = @import("../core/config/model_provider.zig");
const host = @import("../core/hosts/host.zig");
const host_target = @import("../core/hosts/target.zig");
const session_title_generation = @import("../core/session/session_title_generation.zig");
const token_pass_team = @import("../core/gateway/token_pass_team.zig");
const js_host_tools = if (host_target.is_wasm)
    @import("../core/hosts/js_host_tools.zig")
else
    struct {};
const js_host_journal = if (host_target.is_wasm)
    @import("../core/hosts/js_host_journal.zig")
else
    struct {};
const js_host_steering = if (host_target.is_wasm)
    @import("../core/hosts/js_host_steering.zig")
else
    struct {};
const io_mod = @import("../core/shared/io.zig");
const select_watch = @import("../core/shared/select_watch.zig");
const host_attachments = @import("../core/hosts/host_attachments.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const image_data = @import("../core/images/image_data.zig");
const jsonrpc = @import("jsonrpc.zig");
const acp_types = @import("types.zig");
const prompt_test_controls = @import("prompt_test_controls.zig");
const server = @import("server.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const sessions = @import("sessions.zig");
const client_instructions = @import("client_instructions.zig");
const agent_runtime = @import("../core/agent/agent_runtime.zig");
const runtime_user_hooks = @import("../core/agent/runtime/user_hooks.zig");
const agent_execution_memory = @import("../core/agent/execution_memory.zig");
const diff_mod = @import("../core/output/diff.zig");
const file_mutation = @import("../core/tooling/file_mutation.zig");
const file_mutation_contract = @import("../core/tooling/file_mutation_contract.zig");
const catalog_state = @import("../core/mcp/catalog_state.zig");
const mcp_elicitation = @import("../core/mcp/elicitation.zig");
const mrtr = @import("../core/mcp/mrtr.zig");
const mcp_tools = @import("../core/mcp/features/tools.zig");
const permission_auto_classifier = @import("../core/permissions/auto_classifier.zig");
const auto_classifier_context = @import("../core/permissions/auto_classifier_context.zig");
const permissions = @import("../core/permissions/permissions.zig");
const permission_request = @import("../core/permissions/permission_request.zig");
const permission_prompter = @import("../core/permissions/permission_prompter.zig");
const mcp_call_capability = @import("../core/tooling/mcp_call_capability.zig");
const mcp_call_bridge = @import("../core/mcp_host/mcp_call_bridge.zig");
const session_codec = @import("../core/session/session_codec.zig");
const session_store = @import("../core/session/session_store.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const compaction_activity = @import("../core/output/compaction_activity.zig");
const activity_status = @import("../core/output/activity_status.zig");
const turn_capture = @import("../core/workspace/turn_capture.zig");
const libfx_journal = @import("libfx_journal.zig");
const journal_events = @import("../core/agent/runtime/journal.zig");
const libfx_steering = @import("libfx_steering.zig");
const session_child_store = @import("../core/session/session_child_store.zig");
const result_store = @import("../core/session/result_store.zig");
const session_runtime = @import("../core/session/session.zig");
const subagent_agent_adapter = @import("../core/subagent/agent_adapter.zig");
const subagent_domain = @import("../core/subagent/domain.zig");
const subagent_execution = @import("../core/subagent/execution.zig");
const subagent_model_contract = @import("../core/subagent/model_contract.zig");
const gateway_model_catalog = @import("../core/gateway/model_catalog.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const skill_invocation = @import("../core/skills/skill_invocation.zig");
const context_contract = @import("../core/workspace/context_contract.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const display_width = @import("../core/shared/display_width.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const command_output_text = @import("command_output_text.zig");
const CommandOutputText = command_output_text.CommandOutputText;
const tool_projection_mod = @import("../core/tooling/tool_projection.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_admission = @import("../core/tooling/tool_admission.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tool_set_contract = @import("../core/tooling/tool_set.zig");
const tool_mcp_runtime = @import("../core/tooling/tool_mcp_runtime.zig");
const tool_presentation = @import("../core/tooling/tool_presentation.zig");
const toolbox = @import("../core/tooling/toolbox.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const tool_result_errors = @import("../core/tooling/tool_result_errors.zig");
const tool_runtime = @import("../core/tooling/tool_runtime.zig");
const command_output_content = @import("../core/tooling/command_output_content.zig");
const builtin_tools = @import("../builtins/tools.zig");
const shell_projection = @import("../builtins/shell_projection.zig");
const test_builtin_gateway = if (std_builtin.is_test)
    @import("../builtins/gateway.zig")
else
    struct {};
const types = @import("../core/shared/types.zig");
const history_range = @import("../core/shared/history_range.zig");
const recovery_rules = @import("../core/recovery/recovery.zig");
const worker_runtime = @import("../core/agent/worker_runtime.zig");
const agent_stream_provider = @import("../core/agent/stream_provider.zig");
const libfx_hooks = @import("libfx_hooks.zig");
const runtime_gateway_step = @import("../core/agent/runtime/gateway_step.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;

pub const no_active_session_rpc_error = jsonrpc.RpcError{
    .code = ErrorCode.invalid_params,
    .message = "No active session",
};
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const McpHasToolFn = tool_mcp_runtime.HasToolFn;

pub const TerminalOutcome = union(enum) {
    stop_reason: acp_types.StopReason,
    rpc_error: jsonrpc.RpcError,
};

fn promptInputFailure(err: anyerror) anyerror!TerminalOutcome {
    return switch (err) {
        error.OutOfMemory => err,
        error.UnsupportedPromptImage => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompt blocks are not supported in this runtime",
        } },
        error.InvalidPromptImage,
        error.InvalidImageId,
        error.ImageIdOverflow,
        error.UnsupportedImageType,
        error.ImageSnapshotMediaTypeMismatch,
        => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid image prompt block",
        } },
        error.ImageTooLarge => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompt exceeds size limit",
        } },
        error.PromptImagesTooLarge => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Prompt images exceed the libfx limit",
        } },
        else => err,
    };
}

fn fitsLibfxPrompt(images: []const PendingPromptImage) bool {
    if (images.len > image_attachments.max_libfx_prompt_images) return false;
    var bytes: usize = 0;
    for (images) |image| bytes += image.bytes.len;
    return bytes <= image_attachments.max_libfx_prompt_images_bytes;
}

fn promptExecutionFailure(err: anyerror) anyerror!TerminalOutcome {
    return switch (err) {
        error.ModelImageCapabilityUnavailable,
        error.SubscriptionNativeImageUnavailable,
        => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompts are unavailable for the selected model",
        } },
        error.CrashLoop => .{ .rpc_error = .{
            .code = ErrorCode.crash_loop,
            .message = recovery_rules.crash_loop_notice,
            .data = .{ .code = "crash_loop" },
        } },
        error.SessionPersistenceUncertain => .{ .rpc_error = .{
            .code = ErrorCode.internal_error,
            .message = manualCompactFailureMessage(err),
        } },
        else => err,
    };
}

fn yieldedTurnStop(err: anyerror) ?TerminalOutcome {
    return if (err == error.TurnYielded) .{ .stop_reason = .yielded } else null;
}

fn noInterruptedTurn() TerminalOutcome {
    return .{ .rpc_error = .{
        .code = ErrorCode.invalid_params,
        .message = "No interrupted turn to resume",
    } };
}

const content_filter_refusal_text = "Blocked by the content filter. Change your request and send it again.";

fn refusesAfterContentFilter(err: anyerror, content_filter_blocked: bool, minimal_kernel: bool) bool {
    return err == error.ModelError and content_filter_blocked and !minimal_kernel;
}

const ToolCallCard = enum {
    open,
    awaiting_provider_terminal,
    finished,
};

const CommandOutputTail = struct {
    call_id: []u8,
    streams: std.EnumArray(command_output_content.Stream, CommandOutputText) = .initFill(.{}),

    fn held(self: *const CommandOutputTail) bool {
        for (self.streams.values) |output| {
            if (output.pending_len > 0) return true;
        }
        return false;
    }
};

const PublishedToolCall = struct {
    card: ToolCallCard,
    state: enum { announcing, published, failed } = .announcing,
    err: anyerror = error.Unexpected,
};

fn ultrafastPromptAllowed(
    state: *const server.ServerState,
    session: *const server.ActiveSessionState,
) bool {
    if (!session.ultrafast_mode) return true;
    const catalog_ready = state.capability_resolver.catalogEntries() != null;
    const bundle = state.cfg.provider_set.select(session.provider);
    const capabilities = state.capability_resolver.available(
        session.model,
        bundle.fallbackModelCapabilities(session.model),
    );
    return ultrafastCapabilityAllowed(
        session.provider,
        session.model,
        catalog_ready,
        capabilities,
    );
}

fn ultrafastCapabilityAllowed(
    provider: model_provider.ProviderId,
    model: []const u8,
    catalog_ready: bool,
    capabilities: model_capabilities.Capabilities,
) bool {
    return catalog_ready and model_capabilities.ultrafastSupported(capabilities, provider, model);
}

const NoticeSeverity = enum { info, warning };

const notice_space = " \t\r\n";

fn noticeTitle(plain: []const u8) ?[]const u8 {
    const untagged = std.mem.cutPrefix(u8, plain, "[context]") orelse plain;
    const title = std.mem.trim(u8, untagged, notice_space);
    if (title.len > 0) return title;
    const whole = std.mem.trim(u8, plain, notice_space);
    return if (whole.len > 0) whole else null;
}

const AgentMessageKind = enum {
    assistant,
    operational,
};

const AgentTextEnd = enum {
    none,
    open_line,
    line_break,
    blank_line,

    const blank_line_breaks = "\n\n".len;

    fn after(end: AgentTextEnd, text: []const u8) AgentTextEnd {
        if (text.len == 0) return end;
        const breaks = text.len - std.mem.trimEnd(u8, text, "\n").len;
        if (breaks == text.len) return switch (end) {
            .none => .none,
            .open_line => if (breaks == 1) .line_break else .blank_line,
            .line_break, .blank_line => .blank_line,
        };
        return switch (breaks) {
            0 => .open_line,
            1 => .line_break,
            else => .blank_line,
        };
    }

    fn paragraphBreak(end: AgentTextEnd) []const u8 {
        return switch (end) {
            .none, .blank_line => "",
            .line_break => "\n",
            .open_line => "\n\n",
        };
    }
};

const RouteView = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
};

const ToolSignIn = struct {
    api_key: []const u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]const u8,
    gateway_team: ?[]const u8,
};

const ModelRoute = struct {
    provider: model_provider.ProviderId,
    model: []u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
    credential_source: ?types.CredentialSource,
    api_key: []u8,
    account_id: ?[]u8,
    gateway_team: ?[]u8,
    resolver: gateway_provider.CapabilityResolver,

    fn take(alloc: Allocator, state: *const server.ServerState, active: *const server.ActiveSessionState) Allocator.Error!ModelRoute {
        const model = try alloc.dupe(u8, active.model);
        errdefer alloc.free(model);
        const api_key = try alloc.dupe(u8, active.api_key);
        errdefer secret.zeroAndFree(alloc, api_key);
        const account_id: ?[]u8 = if (active.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const gateway_team: ?[]u8 = if (state.gateway_team) |value| try alloc.dupe(u8, value) else null;
        errdefer if (gateway_team) |value| alloc.free(value);
        var resolver = try state.capability_resolver.snapshot(alloc);
        errdefer resolver.deinit(alloc);
        return .{
            .provider = active.provider,
            .model = model,
            .effort = active.effort,
            .fast_mode = active.fast_mode,
            .ultrafast_mode = active.ultrafast_mode,
            .credential_source = active.credential_source,
            .api_key = api_key,
            .account_id = account_id,
            .gateway_team = gateway_team,
            .resolver = resolver,
        };
    }

    fn deinit(self: *ModelRoute, alloc: Allocator) void {
        self.resolver.deinit(alloc);
        if (self.gateway_team) |value| alloc.free(value);
        if (self.account_id) |value| alloc.free(value);
        secret.zeroAndFree(alloc, self.api_key);
        alloc.free(self.model);
        self.* = undefined;
    }
};

var prompt_turn_ids = std.atomic.Value(u64).init(0);

fn nextPromptTurnId() u64 {
    if (comptime std_builtin.target.os.tag == .wasi) return 1;
    return prompt_turn_ids.fetchAdd(1, .seq_cst) + 1;
}

const AcpContext = struct {
    alloc: Allocator,
    state: *server.ServerState,
    session_id: []const u8,
    user_turn_id: u64 = 0,
    published_tool_calls: collections.StringArrayMap(PublishedToolCall) = .empty,
    published_tool_calls_mutex: std.Io.Mutex = .init,
    command_output_tails: std.ArrayList(CommandOutputTail) = .empty,
    command_output_mutex: std.Io.Mutex = .init,
    published_tool_calls_cond: std.Io.Condition = .init,
    on_pending_wait: if (std_builtin.is_test) ?*const fn (?*anyopaque) void else void = if (std_builtin.is_test) null else {},
    on_pending_wait_ctx: if (std_builtin.is_test) ?*anyopaque else void = if (std_builtin.is_test) null else {},
    message_id: acp_types.MessageIdBuffer = undefined,
    message_kind: ?AgentMessageKind = null,
    text_end: AgentTextEnd = .none,
    after_notice: bool = false,
    stop_reason: acp_types.StopReason = .end_turn,
    content_filter_blocked: bool = false,
    turn_kept: bool = false,
    history_committed: bool = false,
    auto_classifier: permission_auto_classifier.Classifier =
        permission_auto_classifier.Classifier.disabled(),
    captured_mode: ?[]const u8 = null,
    captured_permission_mode: ?PermissionMode = null,
    current_prompt_input: ?*ParsedPromptInput = null,
    observer: ?*observation.Observer = null,
    saw_host_steering_open: bool = false,
    closed_host_steering: bool = false,
    captured_mcp_host: ?struct { host: ?*mcp_host.Host } = null,
    route: ?*ModelRoute = null,

    fn routeView(self: *const AcpContext, session: *const server.ActiveSessionState) RouteView {
        if (self.route) |route| return .{
            .provider = route.provider,
            .model = route.model,
            .effort = route.effort,
            .fast_mode = route.fast_mode,
            .ultrafast_mode = route.ultrafast_mode,
        };
        return .{
            .provider = session.provider,
            .model = session.model,
            .effort = session.effort,
            .fast_mode = session.fast_mode,
            .ultrafast_mode = session.ultrafast_mode,
        };
    }

    fn capabilityResolver(self: *AcpContext) *gateway_provider.CapabilityResolver {
        if (self.route) |route| return &route.resolver;
        return &self.state.capability_resolver;
    }

    fn mcpHost(self: *const AcpContext) ?*mcp_host.Host {
        if (comptime host_target.is_wasm) return null;
        if (!self.state.cfg.allowsAcpMcp()) return null;
        if (self.captured_mcp_host) |captured| return captured.host;
        const session = if (self.state.active_session) |*active| active else return null;
        return session.mcp_host;
    }

    fn deinitPublishedToolCalls(self: *AcpContext) void {
        const io = io_mod.getIo();
        self.state.managed_executions.detachOutputContext(@ptrCast(self));
        {
            self.published_tool_calls_mutex.lockUncancelable(io);
            defer self.published_tool_calls_mutex.unlock(io);
            var keys = self.published_tool_calls.keyIterator();
            while (keys.next()) |key| self.alloc.free(key.*);
            self.published_tool_calls.deinit(self.alloc);
        }
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        while (self.command_output_tails.pop()) |popped| {
            var tail = popped;
            defer self.alloc.free(tail.call_id);
            for (&tail.streams.values) |*output| {
                if (output.pending_len == 0) continue;
                const text = output.finish(self.alloc) catch |err| {
                    debug_trace.logf("acp", "held command output dropped at turn end call_id={s} err={s}", .{ tail.call_id, @errorName(err) });
                    continue;
                };
                defer self.alloc.free(text);
                self.sendToolCallOutputText(tail.call_id, text) catch |err| {
                    debug_trace.logf("acp", "held command output not sent at turn end call_id={s} err={s}", .{ tail.call_id, @errorName(err) });
                };
            }
        }
        self.command_output_tails.deinit(self.alloc);
    }

    fn hasPublishedToolCall(self: *AcpContext, tool_call_id: []const u8) bool {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        const entry = self.published_tool_calls.get(tool_call_id) orelse return false;
        return entry.state == .published;
    }

    fn awaitPublishedToolCallLocked(self: *AcpContext, call_id: []const u8) !?[]const u8 {
        while (self.published_tool_calls.getEntry(call_id)) |entry| {
            switch (entry.value_ptr.state) {
                .announcing => {
                    if (comptime std_builtin.is_test) {
                        if (self.on_pending_wait) |hook| hook(self.on_pending_wait_ctx);
                    }
                    self.published_tool_calls_cond.waitUncancelable(io_mod.getIo(), &self.published_tool_calls_mutex);
                },
                .published => return entry.key_ptr.*,
                .failed => return entry.value_ptr.err,
            }
        }
        return null;
    }

    fn sendUpdate(self: *AcpContext, update_json: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeSessionUpdate(&out.writer, self.session_id, update_json);
        try self.state.writer.writeNotification(self.alloc, "session/update", out.writer.buffered());
    }

    fn assistantMessageId(self: *AcpContext) []const u8 {
        return self.messageId(.assistant);
    }

    fn operationalMessageId(self: *AcpContext) []const u8 {
        return self.messageId(.operational);
    }

    fn messageId(self: *AcpContext, kind: AgentMessageKind) []const u8 {
        if (self.message_kind != kind) {
            _ = acp_types.generateMessageId(&self.message_id);
            self.message_kind = kind;
        }
        return &self.message_id;
    }

    fn sendAgentText(self: *AcpContext, message_id: []const u8, text: []const u8) !void {
        try self.sendAgentTextPart(message_id, text, .text);
    }

    fn sendNoticeAsText(self: *AcpContext, message_id: []const u8, text: []const u8) !void {
        try self.sendAgentTextPart(message_id, text, .notice);
    }

    fn sendAgentTextPart(self: *AcpContext, message_id: []const u8, text: []const u8, part: enum { text, notice }) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        const content = std.mem.trimStart(u8, plain, "\n");
        const leading = plain[0 .. plain.len - content.len];
        const lead = if (content.len == 0)
            ""
        else if (part == .notice)
            self.text_end.paragraphBreak()
        else if (self.after_notice)
            self.text_end.after(leading).paragraphBreak()
        else
            "";
        const body = switch (part) {
            .text => plain,
            .notice => if (content.len == 0)
                plain[0..@min(plain.len, self.text_end.paragraphBreak().len)]
            else
                content[0..@min(content.len, std.mem.trimEnd(u8, content, "\n").len + AgentTextEnd.blank_line_breaks)],
        };
        const chunk = if (lead.len == 0) body else try std.mem.concat(self.alloc, u8, &.{ lead, body });
        defer if (lead.len > 0) self.alloc.free(chunk);
        const sent = acp_types.ChunkText.of(chunk) orelse return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeAgentMessageChunk(&out.writer, message_id, sent);
        try self.sendUpdate(out.writer.buffered());
        self.text_end = self.text_end.after(chunk);
        if (content.len > 0) self.after_notice = part == .notice;
    }

    fn sendHookNotice(self: *AcpContext, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeNotice(&out.writer, hookNoticeSeverity(tone), plain);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendNotice(self: *AcpContext, severity: NoticeSeverity, text: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        const title = noticeTitle(plain) orelse return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeNotice(&out.writer, @tagName(severity), title);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendModelRecoveryStatus(
        self: *AcpContext,
        status: types.RouteRecoveryStatus,
    ) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeModelRecoveryInfoUpdate(&out.writer, status);
        try self.sendUpdate(out.writer.buffered());
    }

    fn clearModelRecoveryStatus(self: *AcpContext) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeModelRecoveryInfoUpdate(&out.writer, null);
        try self.sendUpdate(out.writer.buffered());
    }

    fn applyRefusalStopReason(self: *AcpContext) void {
        if (!self.turn_kept) self.stop_reason = .refused;
    }

    fn refuseAfterContentFilter(self: *AcpContext) void {
        self.applyRefusalStopReason();
        self.sendAgentText(self.operationalMessageId(), content_filter_refusal_text) catch |err| {
            debug_trace.logf("acp", "content filter refusal text not sent err={s}", .{@errorName(err)});
        };
    }

    fn mcpToolIdentity(self: *AcpContext, arena: Allocator, name: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        if (comptime host_target.is_wasm) return null;
        const h = self.mcpHost() orelse return null;
        return try h.catalog.toolIdentity(arena, name);
    }

    fn rememberToolIdentity(self: *AcpContext, name: []const u8, identity: catalog_state.ToolIdentity) void {
        const session = if (self.state.active_session) |*active| active else return;
        const target = session.sink.toolIdentityTarget();
        session.tool_identities.remember(self.state.alloc, target, name, identity) catch |err| {
            debug_trace.logf("acp", "tool identity not recorded for replay tool={s} err={s}", .{ name, @errorName(err) });
        };
    }

    fn sendToolCallPending(self: *AcpContext, arena: Allocator, call: ToolCall) ![]const u8 {
        {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            if (try self.awaitPublishedToolCallLocked(call.id)) |published| return published;
        }
        const registry = self.toolRegistry();
        const shown = try tool_call_presentation.shownCall(arena, call);
        const mcp_identity = if (registry.lookup(shown.name) == null) try self.mcpToolIdentity(arena, shown.name) else null;
        if (mcp_identity) |identity| self.rememberToolIdentity(shown.name, identity);
        const presentation = try tool_call_presentation.describeToolCall(registry, arena, shown, mcp_identity);
        const name = acpToolName(shown.name);
        const kind = mapToolKind(name);
        const masked_arguments = try agent_execution_memory.redactToolArgumentsJson(
            arena,
            shown.name,
            shown.arguments_json,
        );
        defer arena.free(masked_arguments);
        var parsed_arguments: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
            std.json.Value,
            arena,
            masked_arguments,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        defer if (parsed_arguments) |*parsed| parsed.deinit();
        const raw_input = if (parsed_arguments) |*parsed| parsed.value else null;

        var titled: std.Io.Writer.Allocating = .init(arena);
        defer titled.deinit();
        const title = if (subagentCardAgent(call.id)) |agent| blk: {
            titled.writer.print("{s}: {s}", .{ agent, presentation.title }) catch return error.OutOfMemory;
            break :blk titled.writer.buffered();
        } else presentation.title;

        var tool_update_out: std.Io.Writer.Allocating = .init(arena);
        defer tool_update_out.deinit();
        acp_types.writeToolCall(&tool_update_out.writer, call.id, name, title, kind, .pending, raw_input, presentation.meta) catch return error.OutOfMemory;
        var session_update_out: std.Io.Writer.Allocating = .init(arena);
        defer session_update_out.deinit();
        acp_types.writeSessionUpdate(&session_update_out.writer, self.session_id, tool_update_out.writer.buffered()) catch return error.OutOfMemory;

        const card_state: ToolCallCard = if (tool_presentation.isProviderSearchAlias(call.name))
            .awaiting_provider_terminal
        else
            .open;
        const owned_id = blk: {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            if (try self.awaitPublishedToolCallLocked(call.id)) |published| return published;
            try self.published_tool_calls.ensureUnusedCapacity(self.alloc, 1);
            const id_copy = try self.alloc.dupe(u8, call.id);
            self.published_tool_calls.putAssumeCapacity(id_copy, .{ .card = card_state, .state = .announcing });
            break :blk id_copy;
        };

        if (self.state.writer.writeNotification(self.alloc, "session/update", session_update_out.writer.buffered())) |_| {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            if (self.published_tool_calls.getPtr(owned_id)) |entry| entry.state = .published;
            self.published_tool_calls_cond.broadcast(io_mod.getIo());
            self.published_tool_calls_mutex.unlock(io_mod.getIo());
            return owned_id;
        } else |err| {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            if (self.published_tool_calls.getPtr(owned_id)) |entry| {
                entry.state = .failed;
                entry.err = err;
            }
            self.published_tool_calls_cond.broadcast(io_mod.getIo());
            self.published_tool_calls_mutex.unlock(io_mod.getIo());
            return err;
        }
    }

    fn sendProviderTerminal(
        self: *AcpContext,
        tool_call_id: []const u8,
        outcome: types.ToolOutcome,
        result: ?[]const u8,
    ) !void {
        const card = blk: {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            const entry = self.published_tool_calls.get(tool_call_id) orelse return;
            if (entry.state != .published) return;
            break :blk entry.card;
        };
        if (card != .awaiting_provider_terminal) return;
        const status = providerTerminalStatus(outcome.kind) orelse return;

        const detail = if (self.state.cfg.minimalKernel()) result else null;
        switch (status) {
            .completed => try self.sendToolCallCompletedWithCommandResult(tool_call_id, detail orelse "Web search completed", null),
            .failed => try self.sendToolCallErrorWithCommandResult(tool_call_id, detail orelse "Web search failed", null),
            .pending, .in_progress => unreachable,
        }
    }

    fn finalUpdateSent(self: *AcpContext, tool_call_id: []const u8) bool {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        const entry = self.published_tool_calls.get(tool_call_id) orelse return false;
        return entry.state == .published and entry.card == .finished;
    }

    fn markCardFinished(self: *AcpContext, tool_call_id: []const u8) void {
        self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
        defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
        if (self.published_tool_calls.getPtr(tool_call_id)) |entry| {
            if (entry.state == .published) entry.card = .finished;
        }
    }

    fn finishOpenToolCalls(self: *AcpContext, text: []const u8) void {
        var open_ids: std.ArrayList([]const u8) = .empty;
        defer open_ids.deinit(self.alloc);
        {
            self.published_tool_calls_mutex.lockUncancelable(io_mod.getIo());
            defer self.published_tool_calls_mutex.unlock(io_mod.getIo());
            var cards = self.published_tool_calls.iterator();
            while (cards.next()) |entry| {
                if (entry.value_ptr.state != .published or entry.value_ptr.card == .finished) continue;
                open_ids.append(self.alloc, entry.key_ptr.*) catch |err| {
                    debug_trace.logf("acp", "tool call card finish list truncated call_id={s} err={s}", .{ entry.key_ptr.*, @errorName(err) });
                    break;
                };
            }
        }
        for (open_ids.items) |call_id| {
            self.sendToolCallError(call_id, text) catch |err| {
                debug_trace.logf("acp", "tool call card left open call_id={s} err={s}", .{ call_id, @errorName(err) });
            };
        }
    }

    fn sendReportUpdate(self: *AcpContext, tool_call_id: []const u8, text: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallUpdate(&out.writer, tool_call_id, .completed, text);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendToolCallProgressText(self: *AcpContext, tool_call_id: []const u8, text: ?[]const u8) !void {
        const plain = if (text) |value| try stripAnsiAlloc(self.alloc, value) else null;
        defer if (plain) |value| if (text) |original| {
            if (value.ptr != original.ptr) self.alloc.free(value);
        };
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallUpdate(&out.writer, tool_call_id, .in_progress, plain);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendToolCallOutputText(self: *AcpContext, tool_call_id: []const u8, text: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) self.alloc.free(plain);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallContentUpdate(&out.writer, tool_call_id, plain);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendWebSearchProgress(self: *AcpContext, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try writeWebSearchProgressUpdate(self.alloc, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendWebFetchProgress(self: *AcpContext, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try writeWebFetchProgressUpdate(self.alloc, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendCommandOutput(self: *AcpContext, call_id: []const u8, stream: command_output_content.Stream, chunk: []const u8) !void {
        const io = io_mod.getIo();
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        const held = self.commandOutputTailIndex(call_id);
        if (held == null and std.unicode.utf8ValidateSlice(chunk)) return self.sendToolCallOutputText(call_id, chunk);
        const index = held orelse index: {
            const owned_id = try self.alloc.dupe(u8, call_id);
            errdefer self.alloc.free(owned_id);
            try self.command_output_tails.append(self.alloc, .{ .call_id = owned_id });
            break :index self.command_output_tails.items.len - 1;
        };
        const tail = &self.command_output_tails.items[index];
        const text = try tail.streams.getPtr(stream).append(self.alloc, chunk);
        defer self.alloc.free(text);
        if (!tail.held()) self.alloc.free(self.command_output_tails.swapRemove(index).call_id);
        if (text.len > 0) try self.sendToolCallOutputText(call_id, text);
    }

    fn finishCommandOutput(self: *AcpContext, call_id: []const u8) !void {
        if (self.state.managed_executions.commandRunningForOutputContext(@ptrCast(self), call_id)) return;
        const io = io_mod.getIo();
        self.command_output_mutex.lockUncancelable(io);
        defer self.command_output_mutex.unlock(io);
        const index = self.commandOutputTailIndex(call_id) orelse return;
        var tail = self.command_output_tails.swapRemove(index);
        defer self.alloc.free(tail.call_id);
        for (&tail.streams.values) |*output| {
            if (output.pending_len == 0) continue;
            const text = try output.finish(self.alloc);
            defer self.alloc.free(text);
            try self.sendToolCallOutputText(call_id, text);
        }
    }

    fn commandOutputTailIndex(self: *const AcpContext, call_id: []const u8) ?usize {
        for (self.command_output_tails.items, 0..) |tail, index| {
            if (std.mem.eql(u8, tail.call_id, call_id)) return index;
        }
        return null;
    }

    fn sendToolCallCompletedWithCommandResult(self: *AcpContext, tool_call_id: []const u8, result_text: ?[]const u8, command_result_json: ?[]const u8) !void {
        try self.finishCommandOutput(tool_call_id);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallUpdateWithCommandResult(&out.writer, tool_call_id, .completed, result_text, command_result_json);
        try self.sendUpdate(out.writer.buffered());
        self.markCardFinished(tool_call_id);
    }

    fn sendToolCallError(self: *AcpContext, tool_call_id: []const u8, err_text: []const u8) !void {
        try self.sendToolCallErrorWithCommandResult(tool_call_id, err_text, null);
    }

    fn sendToolCallErrorWithCommandResult(self: *AcpContext, tool_call_id: []const u8, err_text: []const u8, command_result_json: ?[]const u8) !void {
        try self.finishCommandOutput(tool_call_id);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try acp_types.writeToolCallUpdateWithCommandResult(&out.writer, tool_call_id, .failed, err_text, command_result_json);
        try self.sendUpdate(out.writer.buffered());
        self.markCardFinished(tool_call_id);
    }

    fn toolSignIn(self: *AcpContext, alloc: Allocator) !ToolSignIn {
        self.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.state.subagent_authority_mutex.unlock(io_mod.getIo());
        return self.toolSignInLocked(alloc);
    }

    fn toolSignInLocked(self: *AcpContext, alloc: Allocator) !ToolSignIn {
        const session = if (self.state.active_session) |*active| active else unreachable;
        if (self.route) |route| {
            const api_key = try alloc.dupe(u8, route.api_key);
            errdefer secret.zeroAndFree(alloc, api_key);
            const account_id = if (route.account_id) |value| try alloc.dupe(u8, value) else null;
            errdefer if (account_id) |value| alloc.free(value);
            const gateway_team = if (route.gateway_team) |value| try alloc.dupe(u8, value) else null;
            return .{
                .api_key = api_key,
                .credential_source = route.credential_source,
                .account_id = account_id,
                .gateway_team = gateway_team,
            };
        }
        const captured = try TurnSignIn.captureLocked(alloc, self.state, session);
        return .{
            .api_key = captured.api_key,
            .credential_source = captured.credential_source,
            .account_id = captured.account_id,
            .gateway_team = captured.gateway_team,
        };
    }

    fn toolContext(self: *AcpContext, alloc: Allocator) !tool_runtime.Context {
        self.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.state.subagent_authority_mutex.unlock(io_mod.getIo());
        const sign_in = try self.toolSignInLocked(alloc);
        const session = if (self.state.active_session) |*active| active else unreachable;
        const grants_copy = try types.dupePermissionGrantSlice(alloc, session.session_grants);
        const route = self.routeView(session);
        const provider_capabilities = self.state.cfg.provider_set.select(route.provider).capabilities;
        if (provider_capabilities.fx_search and self.route == null) {
            self.state.web_search_runtime.configure(.{
                .api_key = sign_in.api_key,
                .credential_source = sign_in.credential_source,
                .gateway_team = sign_in.gateway_team,
                .worker_model = route.model,
                .gateway_retry_count = self.state.cfg.gateway_retry_count,
                .gateway_chat_url = self.state.cfg.gateway_chat_url,
            });
        }
        return self.toolContextWithSignIn(sign_in, grants_copy);
    }

    fn toolContextWithSignIn(
        self: *AcpContext,
        sign_in: ToolSignIn,
        permission_grants: []const PermissionGrant,
    ) tool_runtime.Context {
        const session = if (self.state.active_session) |*active| active else unreachable;
        const route = self.routeView(session);
        const provider_capabilities = self.state.cfg.provider_set.select(route.provider).capabilities;
        var tc: tool_runtime.Context = .{
            .observer = self.observer,
            .workspace_root = self.state.workspace_root,
            .sandbox_policy = if (comptime !host_target.is_wasm) self.state.sandbox_policy else null,
            .access_scope = self.state.workspace_access.scope(self.state.workspace_root),
            .ignored_list_entries = self.state.cfg.ignored_list_entries,
            .max_list_entries = self.state.cfg.max_list_entries,
            .max_read_file_bytes = self.state.cfg.max_read_file_bytes,
            .max_read_file_lines = self.state.cfg.max_read_file_lines,
            .max_read_file_line_len = self.state.cfg.max_read_file_line_len,
            .max_command_output_bytes = self.state.cfg.max_command_output_bytes,
            .max_tool_result_bytes = session.max_tool_result_bytes,
            .auto_compact_percent = self.state.auto_compact_percent,
            .api_key = sign_in.api_key,
            .agent_stream_provider = server.streamProviderFor(self.state, route.provider),
            .credential_source = sign_in.credential_source,
            .account_id = sign_in.account_id,
            .provider = route.provider,
            .provider_capabilities = provider_capabilities,
            .oauth_transport = self.state.cfg.gateway_provider.oauth_transport,
            .secret_store = self.state.cfg.secret_store,
            .gateway_team = sign_in.gateway_team,
            .model = route.model,
            .reviewer_model = self.state.review_model,
            .gateway_retry_count = self.state.cfg.gateway_retry_count,
            .gateway_chat_url = self.state.cfg.gateway_chat_url,
            .gateway_models_path = self.state.cfg.gateway_models_path,
            .agent_step_limit = session.agent_step_limit,
            .fast_mode = route.fast_mode,
            .ultrafast_mode = route.ultrafast_mode,
            .effort = route.effort,
            .provider_order = if (route.provider == .gateway) self.state.provider_order else &.{},
            .provider_strict = route.provider == .gateway and self.state.provider_strict,
            .first_call_tool_choice = session.first_call_tool_choice,
            .permission_mode = self.captured_permission_mode orelse session.permission_mode,
            .permission_grants = permission_grants,
            .permission_rules = session.permission_rules,
            .tool_registry = self.toolRegistry(),
            .host_tool_provider = hostToolProvider(self.state),
            .permission_reviewer_provider = self.state.cfg.provider_set.select(route.provider).permission_reviewer,
            .auto_classifier = self.auto_classifier,
            .subagent_host = self.state.subagent_host,
            .subagent_caller_id = session.session_id,
            .user_turn_id = self.user_turn_id,
            .worker = &self.state.worker,
            .permission_prompter = if (self.state.initialized) .{
                .observer = self.observer,
                .cancel_flag = &session.cancel_flag,
                .context = @ptrCast(self),
                .request_fn = requestAcpPermission,
                .retain_grant_fn = retainAcpGrant,
                .person_answers = true,
            } else null,
            .cancel_flag = &session.cancel_flag,
            .session = &session.session_rt,
            .session_allocator = self.alloc,
            .skills_dir = if (!self.state.cfg.minimalKernel()) self.state.skills.dir else "",
            .context_limits = self.state.context_limits,
            .context_enabled = self.state.context_enabled,
            .context_registry = self.state.cfg.context_registry,
            .output_chunk_ctx = @ptrCast(self),
            .on_output_chunk = onCommandOutputChunk,
            .mcp_progress_ctx = @ptrCast(self),
            .on_mcp_progress = onMcpProgress,
            .session_child_capability = sessionChildCapability(session),
            .terminal_client = &self.state.terminal_client,
            .managed_executions = &self.state.managed_executions,
            .ephemeral_command_replay = self.state.managed_executions.replayStore(),
            .web_fetch_runtime = &self.state.web_fetch_runtime,
            .web_fetch_artifact_store = session.session_rt.webFetchArtifactStore(),
            .web_fetch_artifact_error = session.session_rt.webFetchArtifactError(),
            .web_search_runtime_ready = false,
            .web_search_backend = if (provider_capabilities.fx_search) self.state.web_search_runtime.dispatchBackend() else null,
            .model_capability_resolver = .{
                .ctx = @ptrCast(self),
                .resolve_fn = resolveModelCapabilities,
            },
            .model_override_resolver = .{
                .context = @ptrCast(self),
                .resolve_fn = resolveModelOverride,
            },
            .interactive = false,
            .lifecycle_view = self.state.lifecycle_view,
            .lifecycle_scope = .{
                .kind = .acp,
                .workspace_root = session.workspace_root,
                .session_id = session.session_id,
            },
            .agent_trace = .{ .kind = .main },
        };
        if (comptime !host_target.is_wasm) {
            if (self.mcpHost()) |h| h.catalog.wire(&tc);
        }
        if (self.route == null and mcpCallServes(self.state)) tc.mcp_call_agent = mcpCallAgent(self.state);
        return tc;
    }

    fn modelVisibleProjectContext(self: *const AcpContext) []const u8 {
        if (!self.state.context_enabled) return "";
        return self.state.context_snapshot.modelVisibleBytes();
    }

    fn toolRegistry(self: *const AcpContext) tool_dispatch.Registry {
        return activeToolSet(self.state).registry;
    }
};

fn activeToolSet(state: *const server.ServerState) tool_set_contract.ToolSet {
    return tool_call_presentation.activeToolSet(state);
}

const ResumeRerun = struct {
    ctx: *AcpContext,
    cancel_flag: *std.atomic.Value(bool),
    max_result_bytes: usize,
    call_ids: []const []const u8,

    pub fn rerun(self: ResumeRerun, call: types.ToolCall) bool {
        for (self.call_ids) |id| {
            if (!std.mem.eql(u8, id, call.id)) continue;
            const tool = self.ctx.toolRegistry().lookup(call.name) orelse return false;
            return tool.executor_kind == .host and !tool.provider_executed;
        }
        return false;
    }

    pub fn run(self: ResumeRerun, alloc: Allocator, call: types.ToolCall) !?tool_dispatch.ToolResult {
        const provider = hostToolProvider(self.ctx.state) orelse return null;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const acp_id = try pendingToolCallId(self.ctx, arena_state.allocator(), call);
        if (self.ctx.observer) |observer| observer.emit(.{ .tool_start = .{ .call = call, .rerun = true } });
        const outcome = provider.call(alloc, call.name, call.id, call.arguments_json, self.max_result_bytes, self.cancel_flag) catch |err| {
            if (self.ctx.observer) |observer| observer.emit(.{ .tool_end = .{
                .call = call,
                .status = if (err == error.Cancelled) "cancelled" else "failure",
                .error_name = @errorName(err),
            } });
            if (err == error.Cancelled) return null;
            return err;
        };
        const failed = switch (outcome) {
            .success => false,
            .failure => true,
            .rich => |content| content.is_error,
        };
        const text: []const u8 = switch (outcome) {
            .success, .failure => |value| value,
            .rich => |content| content.text,
        };
        const shown = tool_call_presentation.toolUpdateContentText(failed, text);
        if (self.ctx.observer) |observer| observer.emit(.{ .tool_end = .{
            .call = call,
            .status = if (failed) "failure" else "success",
            .output = text,
        } });
        const sent = if (failed)
            self.ctx.sendToolCallErrorWithCommandResult(acp_id, shown, null)
        else
            self.ctx.sendToolCallCompletedWithCommandResult(acp_id, shown, null);
        sent catch |err| {
            debug_trace.logf("session", "event=libfx_resume_rerun_result_unpublished call={s} err={s}", .{ call.id, @errorName(err) });
        };
        return outcome;
    }
};

fn hostToolProvider(state: *server.ServerState) ?tool_dispatch.HostToolProvider {
    if (state.host_tools.tools.len == 0) return null;
    return .{
        .context = @ptrCast(state),
        .call_fn = callHostToolWithSchemaTypes,
    };
}

fn callHostToolWithSchemaTypes(
    raw_state: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    call_id: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const state: *server.ServerState = @ptrCast(@alignCast(raw_state));
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const sent = try hostToolArguments(arena_state.allocator(), state.host_tools.dynamic_tools, name, arguments_json);
    if (comptime host_target.is_wasm) {
        return js_host_tools.provider().call(alloc, name, call_id, sent, max_result_bytes, cancel_flag);
    }
    return callHostTool(raw_state, alloc, name, call_id, sent, max_result_bytes, cancel_flag);
}

fn hostToolArguments(
    arena: Allocator,
    tools: []const agent_stream_provider.DynamicFunctionTool,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error![]const u8 {
    const tool = for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) break tool;
    } else return arguments_json;
    if (jsonrpc.exceedsValueDepth(tool.input_schema)) return arguments_json;
    const schema_json = try std.json.Stringify.valueAlloc(arena, tool.input_schema, .{});
    const repaired = (try mcp_tools.repairArgumentTypes(arena, schema_json, arguments_json)) orelse return arguments_json;
    if (debug_trace.isScopeEnabled("acp")) {
        for (repaired.fields) |field| {
            debug_trace.logf("acp", "host tool argument sent as its schema's type tool={s} field={s} type={t}", .{ name, field.name, field.json_type });
        }
    }
    return repaired.arguments_json;
}

const AnswerAndCancel = struct {
    state: *server.ServerState,
    answers_first: bool,

    fn onFrame(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        if (std.mem.find(u8, bytes, "libfx/tool_call") == null) return;
        const self: *AnswerAndCancel = @ptrCast(@alignCast(raw.?));
        const id = self.state.next_outbound_request_id - 1;
        if (self.answers_first) {
            self.answer(id);
            self.cancel(id);
        } else {
            self.cancel(id);
            self.answer(id);
        }
    }

    fn answer(self: *AnswerAndCancel, id: u64) void {
        const state = self.state;
        state.outbound_mutex.lockUncancelable(io_mod.getIo());
        defer state.outbound_mutex.unlock(io_mod.getIo());
        const pending = state.pending_outbound.getPtr(id) orelse return;
        if (pending.response != null) return;
        pending.response = .{ .result_json = state.alloc.dupe(u8, "{\"content\":\"host ok\"}") catch return };
        state.outbound_cond.broadcast(io_mod.getIo());
    }

    fn cancel(self: *AnswerAndCancel, id: u64) void {
        const state = self.state;
        const session = &state.active_session.?;
        session.turn_cancel.store(true, .seq_cst);
        session.cancel_flag.store(true, .seq_cst);
        state.outbound_mutex.lockUncancelable(io_mod.getIo());
        defer state.outbound_mutex.unlock(io_mod.getIo());
        const pending = state.pending_outbound.getPtr(id) orelse return;
        if (pending.response != null) return;
        pending.response = .{ .cancelled = true };
        state.outbound_cond.broadcast(io_mod.getIo());
    }
};

const AnswerHostToolResult = struct {
    state: *server.ServerState,
    result_json: []const u8,
    once: ?*testing_allocator.OneShotFailure = null,

    fn onFrame(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        if (std.mem.find(u8, bytes, "libfx/tool_call") == null) return;
        const self: *AnswerHostToolResult = @ptrCast(@alignCast(raw.?));
        if (self.once) |once| once.fail_index = once.index;
        const state = self.state;
        const io = io_mod.getIo();
        state.outbound_mutex.lockUncancelable(io);
        defer state.outbound_mutex.unlock(io);
        const pending = state.pending_outbound.getPtr(state.next_outbound_request_id - 1) orelse return;
        pending.response = .{ .result_json = try state.alloc.dupe(u8, self.result_json) };
        state.outbound_cond.broadcast(io);
    }
};

fn callHostTool(
    raw_state: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    call_id: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const state: *server.ServerState = @ptrCast(@alignCast(raw_state));
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    if (server.outboundClosedOrCancelled(state)) return error.Cancelled;
    const outbound_id = (server.beginOutboundRequest(state, .host_tool) catch
        return .{ .failure = try alloc.dupe(u8, "Host tool request failed") }) orelse
        return if (server.outboundClosedOrCancelled(state))
            error.Cancelled
        else
            .{ .failure = try alloc.dupe(u8, "Host tool request limit reached") };
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(state, outbound_id);
        if (server.awaitOutboundResponse(state, outbound_id, .host_tool)) |owned| {
            var abandoned = owned;
            abandoned.deinit(state.alloc);
        }
    };

    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    params.writer.writeAll("{\"sessionId\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(
        if (state.active_session) |*session| session.session_id else "",
        &params.writer,
    ) catch return error.OutOfMemory;
    params.writer.writeAll(",\"name\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(name, &params.writer) catch return error.OutOfMemory;
    params.writer.writeAll(",\"toolCallId\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(call_id, &params.writer) catch return error.OutOfMemory;
    params.writer.writeAll(",\"input\":") catch return error.OutOfMemory;
    params.writer.writeAll(arguments_json) catch return error.OutOfMemory;
    params.writer.writeByte('}') catch return error.OutOfMemory;
    state.writer.writeRequest(
        alloc,
        .{ .integer = @intCast(outbound_id) },
        "libfx/tool_call",
        params.written(),
    ) catch {
        server.discardOutboundRequest(state, outbound_id);
        return .{ .failure = try alloc.dupe(u8, "Host tool request failed") };
    };

    var response = server.awaitOutboundResponse(state, outbound_id, .host_tool) orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool request failed") };
    awaiting = false;
    defer response.deinit(state.alloc);
    if (response.cancelled) {
        if (state.active_session) |*session| session.turn_cancel.store(true, .seq_cst);
        if (cancel_flag) |flag| flag.store(true, .seq_cst);
        return error.Cancelled;
    }
    if (response.error_json != null) {
        return .{ .failure = try alloc.dupe(u8, "Host tool failed") };
    }
    const raw = response.result_json orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool returned no result") };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") };
    }
    const content = parsed.value.object.get("content") orelse
        return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") };
    if (content == .string) {
        if (parsed.value.object.get("contentType")) |kind| {
            if (kind == .string and std.mem.eql(u8, kind.string, "rich")) {
                const failed = if (parsed.value.object.get("isError")) |value| value == .bool and value.bool else false;
                return @import("../core/tooling/tool_content.zig").parseRichResult(alloc, content.string, @min(state.max_tool_result_bytes, max_result_bytes), failed);
            }
        }
    }
    if (content != .string or content.string.len > @min(state.max_tool_result_bytes, max_result_bytes)) {
        return .{ .failure = try alloc.dupe(u8, "Host tool result exceeded the configured limit") };
    }
    const owned = try alloc.dupe(u8, content.string);
    const is_error = if (parsed.value.object.get("isError")) |value|
        value == .bool and value.bool
    else
        false;
    return if (is_error) .{ .failure = owned } else .{ .success = owned };
}

const AcpElicitationResponderContext = struct {
    const AcceptedLegacyUrl = struct {
        acp_id: []u8,

        fn deinit(self: *AcceptedLegacyUrl, alloc: Allocator) void {
            alloc.free(self.acp_id);
            self.* = undefined;
        }
    };

    acp: *AcpContext,
    tool_call_id: []const u8,
    operation_cancel_flag: ?*const std.atomic.Value(bool),
    accepted_url_ids: std.ArrayList([]u8) = .empty,
    accepted_legacy_urls: std.ArrayList(AcceptedLegacyUrl) = .empty,

    fn deinit(self: *AcpElicitationResponderContext) void {
        for (self.accepted_url_ids.items) |id| self.acp.state.alloc.free(id);
        self.accepted_url_ids.deinit(self.acp.state.alloc);
        for (self.accepted_legacy_urls.items) |*accepted| {
            server.removeLegacyUrl(self.acp.state, accepted.acp_id);
            accepted.deinit(self.acp.state.alloc);
        }
        self.accepted_legacy_urls.deinit(self.acp.state.alloc);
        self.* = undefined;
    }

    fn responder(self: *AcpElicitationResponderContext) ?tool_mcp_runtime.InputResponder {
        if (!self.acp.state.cfg.allowsAcpMcp()) return null;
        const capabilities = self.acp.state.client_elicitation;
        if (!capabilities.any()) return null;
        return .{
            .context = @ptrCast(self),
            .capabilities = capabilities,
            .callback = respondToAcpMcpInput,
            .continuation_terminal = finishAcpUrlElicitations,
            .declined_notice = tellAcpMcpDeclined,
        };
    }
};

const Osc8Link = struct {
    uri: []const u8,
    end: usize,
};

fn parseOsc8Link(text: []const u8, index: usize) ?Osc8Link {
    if (!std.mem.startsWith(u8, text[index..], "\x1b]8;")) return null;
    const end = display_width.ansiSequenceEnd(text, index);
    var body_end = end;
    if (body_end > index and text[body_end - 1] == 0x07) {
        body_end -= 1;
    } else if (body_end >= index + 2 and text[body_end - 2] == 0x1b and text[body_end - 1] == '\\') {
        body_end -= 2;
    }
    const body_start = index + "\x1b]8;".len;
    if (body_end < body_start) return null;
    const body = text[body_start..body_end];
    const separator = std.mem.findScalar(u8, body, ';') orelse return null;
    return .{ .uri = body[separator + 1 ..], .end = end };
}

fn stripAnsiAlloc(alloc: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, text, 0x1b) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var open_link_uri: ?[]const u8 = null;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            if (parseOsc8Link(text, index)) |link| {
                if (link.uri.len > 0) {
                    if (open_link_uri == null) {
                        try out.append(alloc, '[');
                        open_link_uri = link.uri;
                    }
                } else if (open_link_uri) |uri| {
                    try appendMarkdownLinkClose(alloc, &out, uri);
                    open_link_uri = null;
                }
                index = link.end;
            } else {
                index = display_width.ansiSequenceEnd(text, index);
            }
        } else {
            try out.append(alloc, text[index]);
            index += 1;
        }
    }
    if (open_link_uri) |uri| try appendMarkdownLinkClose(alloc, &out, uri);
    return try out.toOwnedSlice(alloc);
}

fn appendMarkdownLinkClose(alloc: Allocator, out: *std.ArrayList(u8), uri: []const u8) !void {
    try out.appendSlice(alloc, "](");
    try out.appendSlice(alloc, uri);
    try out.append(alloc, ')');
}

const TurnSignIn = struct {
    api_key: []u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]u8,
    gateway_team: ?[]u8,

    fn capture(alloc: Allocator, state: *server.ServerState, session: *const server.ActiveSessionState) !TurnSignIn {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        return captureLocked(alloc, state, session);
    }

    fn captureLocked(alloc: Allocator, state: *server.ServerState, session: *const server.ActiveSessionState) !TurnSignIn {
        const api_key = try alloc.dupe(u8, session.api_key);
        errdefer secret.zeroAndFree(alloc, api_key);
        const account_id = if (session.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const gateway_team = if (state.gateway_team) |value| try alloc.dupe(u8, value) else null;
        return .{
            .api_key = api_key,
            .credential_source = session.credential_source,
            .account_id = account_id,
            .gateway_team = gateway_team,
        };
    }

    fn apply(self: TurnSignIn, job: *worker_runtime.QueuedPrompt) void {
        job.api_key = self.api_key;
        job.credential_source = self.credential_source;
        job.account_id = self.account_id;
        job.gateway_team = self.gateway_team;
    }

    fn deinit(self: *TurnSignIn, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.api_key);
        if (self.account_id) |value| alloc.free(value);
        if (self.gateway_team) |value| alloc.free(value);
        self.* = undefined;
    }
};

pub fn handlePrompt(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    usage_total: *types.Usage,
) !TerminalOutcome {
    return handlePromptWithInputId(state, alloc, msg, captured_mode, captured_permission_mode, usage_total, null, null);
}

fn withdrawUnusedV2Input(session: *server.ActiveSessionState, maybe_id: ?u64) void {
    if (comptime !server.has_v2_session_store) return;
    const id = maybe_id orelse return;
    if (!session.sink.keeps(.inputs)) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.inputWithdrawn(id) catch |err| {
        debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={s}", .{ id, @errorName(err) });
    };
}

pub fn isManualCompactParams(
    state: *const server.ServerState,
    session: *const server.ActiveSessionState,
    alloc: Allocator,
    params_raw: ?[]const u8,
) Allocator.Error!bool {
    if (comptime host_target.is_wasm) return false;
    if (state.cfg.minimalKernel() or session.journal != null) return false;
    const raw = params_raw orelse return false;
    if (std.mem.find(u8, raw, "compact") == null and std.mem.find(u8, raw, "\\u") == null) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;
    if ((acp_types.fxMetaBool(obj, "continueRecovery") orelse false) or
        (acp_types.fxMetaBool(obj, "freshOutput") orelse false) or
        hasRerunMeta(obj)) return false;
    const prompt_arr = obj.get("prompt") orelse return false;
    if (prompt_arr != .array or prompt_arr.array.items.len == 0) return false;

    var matched = false;
    for (prompt_arr.array.items) |block| {
        if (block != .object) return false;
        const kind = block.object.get("type") orelse return false;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text")) return false;
        const content = block.object.get("text") orelse return false;
        if (content != .string) return false;
        const trimmed = std.mem.trim(u8, content.string, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (matched or !std.mem.eql(u8, trimmed, "/compact")) return false;
        matched = true;
    }
    return matched;
}

fn hasRerunMeta(obj: std.json.ObjectMap) bool {
    const value = acp_types.fxMetaField(obj, "rerun") orelse return false;
    return switch (value) {
        .null => false,
        .bool => |set| set,
        else => true,
    };
}

fn noContextToCompactOutcome(session: *server.ActiveSessionState) TerminalOutcome {
    if (session.session_rt.agent.requested_compaction != null) {
        debug_trace.logf("agent", "dropping the requested compaction: /compact found nothing to compact", .{});
        session.session_rt.agent.requested_compaction = null;
    }
    return .{ .rpc_error = .{
        .code = ErrorCode.invalid_request,
        .message = activity_status.compactionFeedbackLabel(.{ .outcome = .no_op }),
    } };
}

fn manualCompactFailureMessage(err: anyerror) []const u8 {
    var feedback = compaction_activity.failure(err, .summary, false);
    if (session_adapter.writeMayHaveLanded(err)) feedback.publication = .uncertain;
    return activity_status.compactionFeedbackLabel(feedback);
}

const ManualCompactStart = struct {
    arena: Allocator,
    ctx: *AcpContext,
    deps: *const agent_runtime.AgentRuntimeDeps,
    model: []const u8,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *const ManualCompactStart = @ptrCast(@alignCast(raw));
        sendManualCompactionNote(self.arena, self.ctx, self.deps.agent_stream_provider, self.model);
    }
};

fn sendManualCompactionNote(arena: Allocator, ctx: *AcpContext, route: agent_stream_provider.Provider, model: []const u8) void {
    const note = agent_runtime.manualCompactionNote(arena, route, model, .stop_prompt) catch |err| {
        debug_trace.logf("acp", "manual compaction note not built: {s}", .{@errorName(err)});
        return;
    } orelse return;
    const sent = if (ctx.state.client_notices) ctx.sendNotice(.info, note) else ctx.sendNoticeAsText(ctx.operationalMessageId(), note);
    sent catch |err| debug_trace.logf("acp", "dropped the manual compaction note: bytes={d}: {s}", .{ note.len, @errorName(err) });
}

fn handleManualCompact(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *server.ActiveSessionState,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    prompt_input: *const ParsedPromptInput,
    usage_total: *types.Usage,
) !TerminalOutcome {
    if (session.cancel_flag.load(.seq_cst)) return .{ .stop_reason = .cancelled };
    if (session.session_rt.historyLen() == 0) {
        return noContextToCompactOutcome(session);
    }

    session.pending_prompt_id = msg.id;
    defer session.pending_prompt_id = null;

    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_id = session.session_id,
        .user_turn_id = nextPromptTurnId(),
        .captured_mode = captured_mode,
        .captured_permission_mode = captured_permission_mode,
    };
    defer ctx.deinitPublishedToolCalls();

    var hook_bridge: libfx_hooks.Bridge = undefined;
    if (session.observer_hooks) |hook_config| {
        hook_bridge.init(alloc, &state.writer, session.session_id, prompt_input.turn_id, hook_config);
        if (hook_bridge.enabled) {
            ctx.observer = &hook_bridge.observer;
            ctx.observer.?.beginTurn("/compact", false);
        }
    }
    var observer_outcome: observation.TurnOutcome = .failed;
    defer if (ctx.observer) |observer| observer.endTurn(
        if (session.cancel_flag.load(.seq_cst) and observer_outcome != .completed) .cancelled else observer_outcome,
        null,
    );

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sign_in = try TurnSignIn.capture(alloc, state, session);
    defer sign_in.deinit(alloc);

    const history = try session.session_rt.snapshotHistory(alloc);
    defer types.freeHistoryTurnSlice(alloc, history);

    const deps = agentRuntimeDeps(&ctx);
    var start: ManualCompactStart = .{ .arena = arena, .ctx = &ctx, .deps = &deps, .model = session.model };
    const capabilities = deps.available_model_capabilities(deps.ctx, session.model);
    const turn_config = buildAgentConfig(state, session, .{ .custom_tool_guidance = "" });
    const provider_options = turn_config.requestProviderOptions(model_capabilities.resolveProviderOptionsForCapabilities(capabilities, turn_config.effort, turn_config.fast_mode));

    var compact_usage: types.Usage = .{};
    defer {
        if (compact_usage.input_tokens != null or
            compact_usage.output_tokens != null or
            compact_usage.cache_read_tokens != null or
            compact_usage.cache_write_tokens != null or
            compact_usage.reasoning_tokens != null)
        {
            usage_total.add(compact_usage);
            recordUsage(@ptrCast(&ctx), compact_usage) catch |err| {
                debug_trace.logf("session", "event=manual_compact_usage_record_failed surface=acp err={s}", .{@errorName(err)});
            };
        }
    }

    var summary_model: agent_runtime.CompactorCaller = .{
        .observer = ctx.observer,
        .stream_provider = deps.agent_stream_provider,
        .provider = session.provider,
        .model = session.model,
        .api_key = sign_in.api_key,
        .credential_source = sign_in.credential_source,
        .account_id = sign_in.account_id,
        .gateway_team = sign_in.gateway_team,
        .session_id = session.session_id,
        .agent_trace = .{ .kind = .main },
        .retry_count = state.cfg.gateway_retry_count,
        .provider_options = provider_options,
        .max_output_tokens = model_capabilities.requestOutputTokens(capabilities),
        .capabilities_context = deps.ctx,
        .capabilities_fn = deps.available_model_capabilities,
        .usage_total = &compact_usage,
        .renewal_deps = &deps,
    };
    defer summary_model.deinit();

    if (comptime !host_target.is_wasm) {
        if (state.hooksRuntime()) |hooks_runtime| hooks_runtime.refresh();
    }
    var user_hooks = runtime_user_hooks.TurnHooks.init(.{
        .view = state.lifecycle_view,
        .scope = .{
            .kind = .acp,
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
        .user_hooks = state.hooksRuntime(),
        .trust_required = true,
        .libfx = state.cfg.minimalKernel(),
    }, &deps, ctx.user_turn_id, &session.cancel_flag);
    user_hooks.mode = captured_permission_mode;
    const pre_compact = user_hooks.preCompact(arena, "manual");
    if (session.cancel_flag.load(.seq_cst)) return .{ .stop_reason = .cancelled };
    if (pre_compact.blocked_notice) |notice| {
        deps.pushHookNotice(.warning, notice) catch |err| {
            debug_trace.logf("hooks", "compaction block notice dropped: {s}", .{@errorName(err)});
        };
        return .{ .rpc_error = .{
            .code = ErrorCode.invalid_request,
            .message = "Compaction blocked by hook.",
        } };
    }

    const refold = try agent_runtime.keptReasoningToRefold(arena, deps.agent_stream_provider, history);
    const toolbox_menu = try session.session_rt.agent.compactionToolboxMenu(alloc, arena, history);
    var result = agent_runtime.compactContext(arena, std.heap.c_allocator, &deps, .{
        .activity_origin = .manual,
        .before_summary = .{ .context = &start, .run_fn = ManualCompactStart.run },
        .instructions = pre_compact.instructions,
        .compactor = .{
            .history = history,
            .append_messages = session_runtime.appendHistoryChatMessages,
            .size = agent_runtime.compactionSize(&session.session_rt.agent, capabilities, state.auto_compact_percent, session.model),
            .caller = summary_model.caller(),
            .records = if (sessionChildCapability(session)) |capability| result_store.compactorStore(capability) else null,
            .cancel_flag = &session.cancel_flag,
            .trace_ctx = .{ .turn_id = ctx.user_turn_id },
            .toolbox_menu = toolbox_menu,
            .toolbox_name = toolbox.call_name,
            .fold_every_turn = refold != null,
        },
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Cancelled and session.cancel_flag.load(.seq_cst)) {
            return .{ .stop_reason = .cancelled };
        }
        return .{ .rpc_error = .{
            .code = if (err == error.NothingToCompact) ErrorCode.invalid_request else ErrorCode.internal_error,
            .message = manualCompactFailureMessage(err),
        } };
    };
    if (result) |*outcome| {
        defer outcome.deinit();
        user_hooks.postCompact(arena, "manual", outcome.cut.turns, outcome.model_text.len);
        session.context_used.store(0, .release);
        observer_outcome = .completed;
        return .{ .stop_reason = .end_turn };
    }
    if (session.cancel_flag.load(.seq_cst)) return .{ .stop_reason = .cancelled };
    return noContextToCompactOutcome(session);
}

const PromptExitScope = struct {
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    unused_v2_input_id: ?u64 = null,
    prior_image_catalog: ?*?[]types.ImageAttachment = null,
    prompt_input: ?*ParsedPromptInput = null,
    clear_pending_prompt_id: bool = false,
    ctx: ?*AcpContext = null,
    end_observer_turn: bool = false,
    recovery_checkpoint: ?*?session_codec.RecoveryCheckpoint = null,
    native_taken: ?*?session_runtime.SessionRuntime.TakenTurn = null,
    tool_projection: ?*tool_projection_mod.EffectiveToolProjection = null,
    owned_prompt: ?[]const u8 = null,
    skill_catalog: ?*skill_runtime.CatalogLease = null,
    host_instructions: ?[]const u8 = null,
    context_history: ?[]types.HistoryTurn = null,
    context_snapshot: ?*context_contract.GatheredContextSnapshot = null,
    authorized_image_catalog: ?[]types.ImageAttachment = null,
    sign_in: ?*TurnSignIn = null,
    first_grants: ?[]types.PermissionGrant = null,
    dynamic_tool_arena: ?*std.heap.ArenaAllocator = null,
    complete_title_task: bool = false,
    mcp_call_turn: ?*BridgeTurnAsker = null,

    noinline fn release(self: *const PromptExitScope) void {
        if (self.mcp_call_turn) |asker| asker.end();
        if (self.complete_title_task and self.session.title_task != null) {
            completeAcpTitleTask(self.state, self.session);
        }
        if (self.dynamic_tool_arena) |arena| arena.deinit();
        if (self.first_grants) |grants| types.freePermissionGrantSlice(self.alloc, grants);
        if (self.sign_in) |s| s.deinit(self.alloc);
        if (self.authorized_image_catalog) |cat| types.freeImageAttachmentSlice(self.alloc, cat);
        if (self.context_snapshot) |snap| snap.deinit(self.alloc);
        if (self.context_history) |hist| types.freeHistoryTurnSlice(self.alloc, hist);
        if (self.host_instructions) |s| self.alloc.free(s);
        if (self.skill_catalog) |cat| cat.deinit();
        if (self.owned_prompt) |s| self.alloc.free(s);
        if (self.tool_projection) |proj| proj.deinit(self.alloc);
        if (comptime server.has_v2_session_store) {
            if (self.native_taken) |taken_ptr| {
                if (taken_ptr.*) |taken| returnStoppedTurn(self.state.alloc, self.session, taken);
            }
        }
        if (self.recovery_checkpoint) |cp_ptr| {
            if (cp_ptr.*) |*cp| cp.deinit(self.alloc);
        }
        if (self.end_observer_turn) {
            if (self.ctx.?.observer) |observer| {
                observer.endTurn(if (self.session.cancel_flag.load(.seq_cst)) .cancelled else .failed, null);
            }
        }
        if (self.ctx) |ctx| ctx.deinitPublishedToolCalls();
        if (self.clear_pending_prompt_id) self.session.pending_prompt_id = null;
        if (self.prompt_input) |pi| pi.deinit(self.alloc);
        if (self.prior_image_catalog) |cat_ptr| {
            if (cat_ptr.*) |cat| types.freeImageAttachmentSlice(self.alloc, cat);
        }
        if (self.unused_v2_input_id) |id| withdrawUnusedV2Input(self.session, id);
    }
};

pub fn handlePromptWithInputId(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    usage_total: *types.Usage,
    v2_input_id: ?u64,
    preclassified_manual_compact: ?bool,
) !TerminalOutcome {
    const session = if (state.active_session) |*active| active else return .{
        .rpc_error = no_active_session_rpc_error,
    };
    var scope: PromptExitScope = .{
        .state = state,
        .session = session,
        .alloc = alloc,
        .unused_v2_input_id = v2_input_id,
    };
    defer scope.release();
    const selected = server.selectCredentialForProvider(state, session.provider) catch |err| {
        const message = switch (err) {
            error.GoogleSignInRequired => credentials.google_sign_in_required_message,
            error.GoogleSessionDamaged => credentials.google_session_damaged_message,
            else => return err,
        };
        return .{ .rpc_error = .{ .code = ErrorCode.invalid_request, .message = message } };
    };
    if (!selected) {
        return .{ .rpc_error = .{
            .code = ErrorCode.invalid_request,
            .message = server.missingCredentialMessage(session.provider),
        } };
    }
    if (!ultrafastPromptAllowed(state, session)) {
        return .{ .rpc_error = .{
            .code = ErrorCode.invalid_request,
            .message = "Ultrafast mode requires a verified compatible Gateway model",
        } };
    }

    const params = msg.params_raw orelse {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Missing params",
            },
        };
    };

    var prior_image_catalog_opt: ?[]types.ImageAttachment = try session.session_rt.snapshotImageCatalog(alloc, &.{});
    scope.prior_image_catalog = &prior_image_catalog_opt;
    if (session.journal) |journal| {
        if (journal.pending_resume) |pending| {
            const merged = try session_runtime.merge_image_catalog_history_turn(alloc, prior_image_catalog_opt.?, pending.interruptedTurn());
            types.freeImageAttachmentSlice(alloc, prior_image_catalog_opt.?);
            prior_image_catalog_opt = merged;
        }
    }
    const prior_image_catalog = prior_image_catalog_opt.?;
    const next_image_id = (try image_attachments.calculate_next_image_id(prior_image_catalog)).next_id;
    var prompt_input = parsePromptInputWithFirstImageId(
        alloc,
        params,
        next_image_id,
        state.cfg.host_attachments,
    ) catch |err| {
        return promptInputFailure(err);
    };
    scope.prompt_input = &prompt_input;
    if (prompt_input.pending_images.len > 0) {
        if (session.wasm_state == null and !session.sink.keeps(.prompt_images)) {
            if (!fitsLibfxPrompt(prompt_input.pending_images)) {
                return promptInputFailure(error.PromptImagesTooLarge);
            }
            prompt_input.captureImagesInline(alloc) catch |err| {
                return promptInputFailure(err);
            };
            if (session.journal) |*journal| try prompt_input.noteStoredImages(state.alloc, journal);
        } else {
            if (comptime host_target.is_wasm) {
                return promptInputFailure(error.UnsupportedPromptImage);
            }
            var temporary_snapshot_dir: ?[]u8 = null;
            defer if (temporary_snapshot_dir) |path| alloc.free(path);
            const snapshot_dir = try session_store.imageSnapshotTempDir(alloc, &temporary_snapshot_dir);
            defer alloc.free(snapshot_dir);
            prompt_input.captureImages(alloc, snapshot_dir) catch |err| {
                return promptInputFailure(err);
            };
            image_attachments.inlineCapturedSnapshots(alloc, prompt_input.images) catch |err| {
                return promptInputFailure(err);
            };
        }
    }
    const prompt_text = prompt_input.text;

    if (prompt_input.continue_recovery and prompt_text.len != 0) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Recovery continuation cannot include a new prompt",
            },
        };
    }
    if (!prompt_input.continue_recovery and prompt_text.len == 0) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Empty prompt",
            },
        };
    }

    const is_manual_compact = preclassified_manual_compact orelse
        try isManualCompactParams(state, session, alloc, msg.params_raw);
    if (is_manual_compact) {
        withdrawUnusedV2Input(session, scope.unused_v2_input_id);
        scope.unused_v2_input_id = null;
        return handleManualCompact(state, alloc, msg, session, captured_mode, captured_permission_mode, &prompt_input, usage_total);
    }

    try refreshProjectContext(state, alloc, session);

    session.pending_prompt_id = msg.id;
    scope.clear_pending_prompt_id = true;

    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_id = session.session_id,
        .user_turn_id = nextPromptTurnId(),
        .captured_mode = captured_mode,
        .captured_permission_mode = captured_permission_mode,
        .current_prompt_input = &prompt_input,
    };
    scope.ctx = &ctx;

    var hook_bridge: libfx_hooks.Bridge = undefined;
    if (session.observer_hooks) |hook_config| {
        const turn_id = prompt_input.turn_id orelse if (session.journal) |*journal| journal.open_turn_id.slice() else null;
        hook_bridge.init(alloc, &state.writer, session.session_id, turn_id, hook_config);
        if (hook_bridge.enabled) ctx.observer = &hook_bridge.observer;
    }
    scope.end_observer_turn = true;
    var mcp_call_turn: BridgeTurnAsker = undefined;
    if (mcpCallServes(state)) {
        mcp_call_turn = .{ .ctx = &ctx, .lease = &state.mcp_call_lease, .turn = ctx.user_turn_id, .agent = state.mcp_call_lease.agentId() };
        mcp_call_turn.start();
        scope.mcp_call_turn = &mcp_call_turn;
    }

    var recovery_checkpoint: ?session_codec.RecoveryCheckpoint = null;
    scope.recovery_checkpoint = &recovery_checkpoint;
    var continued_turn: ?continuation.Stop = null;
    var recovery_resume: ?types.RecoveryResume = null;
    var native_taken: ?session_runtime.SessionRuntime.TakenTurn = null;
    scope.native_taken = &native_taken;
    if (session.journal) |*journal| {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        try journal.endUnplaced(alloc, state.alloc, session.session_id);
    }
    if (prompt_input.continue_recovery and session.journal != null) {
        const journal = &session.journal.?;
        const pending = journal.pending_resume orelse return noInterruptedTurn();
        const inputs = journal.takePendingInputs();
        defer journal_events.freePendingInputs(state.alloc, inputs);
        recovery_checkpoint = try libfx_journal.resumeCheckpoint(alloc, pending, inputs, journal.pending_resume_yielded);
        const answered_step = journal.pending_resume_answered;
        const yielded_turn = journal.pending_resume_yielded;
        const stop: recovery_rules.Stop = if (yielded_turn) .yield else if (prompt_input.host_stopped) .close else .crash;
        const crashes = recovery_rules.crashesAfter(journal.pending_resume_crashes, stop);
        const resumed_mark = resumed: {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            const ids = try alloc.alloc([]const u8, inputs.len);
            defer alloc.free(ids);
            for (inputs, ids) |input, *id| id.* = input.id;
            try journal.notePlaced(state.alloc, ids);
            break :resumed try journal.noteResumed(state.alloc, session.session_id, crashes);
        };
        const resumed_stored = if (storeJournal(state, alloc, session.session_id, resumed_mark)) true else |err| stored: {
            if (err != error.Cancelled) return err;
            debug_trace.logf("session", "event=libfx_journal_resume_store_cancelled session={s} seq={d} next=progress_barrier", .{ session.session_id, resumed_mark.seq });
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            journal.storeResumedWithNextProgress();
            break :stored false;
        };
        journal.dropPendingResume(state.alloc);
        recovery_resume = .{ .crashes = crashes };
        continued_turn = if (yielded_turn) .yielded else .interrupted;
        const rerun_step = if (recovery_rules.stopsTurn(crashes) or !resumed_stored) null else answered_step;
        if (rerun_step) |step| if (prompt_input.rerun_call_ids.len > 0) {
            if (ctx.observer) |observer| observer.beginTurn(recovery_checkpoint.?.user.text, true);
            _ = try libfx_journal.rerunCalls(alloc, &recovery_checkpoint.?, step, ResumeRerun{
                .ctx = &ctx,
                .cancel_flag = &session.cancel_flag,
                .max_result_bytes = session.max_tool_result_bytes,
                .call_ids = prompt_input.rerun_call_ids,
            }, ctx.observer);
        };
    } else if (server.has_v2_session_store and prompt_input.continue_recovery and session.sink.keeps(.turns)) {
        const found = (try session.sink.interruptedRequest()) orelse return noInterruptedTurn();
        if (prompt_input.rerun_call_ids.len > 0) {
            debug_trace.logf("session", "event=acp_resume_rerun_ignored count={d} reason=native_log_has_no_journal", .{prompt_input.rerun_call_ids.len});
        }
        native_taken = session.session_rt.takeNewestTurn() orelse return noInterruptedTurn();
        const entry = switch (native_taken.?.turn) {
            .interrupted => |value| value,
            else => return noInterruptedTurn(),
        };
        recovery_checkpoint = try session_codec.stoppedTurnCheckpoint(
            alloc,
            entry,
            session.provider,
            session.model,
            if (found.yielded) .yielded else .interrupted,
        );
        try session.sink.store(session.sink.continueTurn(&entry.execution, found.crashes));
        continued_turn = if (found.yielded) .yielded else .interrupted;
        recovery_resume = .{ .record = resumeRecord(found.record, found.yielded), .crashes = found.crashes };
    } else if (prompt_input.continue_recovery) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "This session does not support durable recovery",
            },
        };
    } else if (session.journal) |*journal| {
        if (journal.pending_resume) |pending| {
            try persistAcpHistoryTurn(alloc, session, pending.interruptedTurn(), null, null);
            journal.dropPendingResume(state.alloc);
        }
    }

    if (session.journal) |*journal| {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        journal.startTurn();
        journal.startYieldClock(prompt_input.yield_at_ms);
        journal.nameNextTurn(prompt_input.turn_id);
        if (prompt_input.input_id) |input_id| {
            if (!prompt_input.input_accepted) try journal.append(alloc, session.session_id, .{ .input_accepted = .{
                .id = input_id,
                .text = prompt_input.text,
                .kind = .follow_up,
            } });
            try journal.placeFollowUp(state.alloc, input_id);
        }
    }

    if (session.sink.keeps(.turns)) {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        try session.sink.openTurn();
    }

    var tool_projection = try shell_projection.buildModelToolProjection(alloc, state.cfg.mode_registry, activeToolSet(state), captured_mode, .{
        .permission_mode = captured_permission_mode,
        .permission_rules = session.permission_rules,
        .subagent_available = state.subagent_host != null,
        .behind_toolbox = state.toolbox_behind.slice(),
    }, .{ .runner = if (comptime host_target.is_wasm) false else state.sandbox_policy != null });
    scope.tool_projection = &tool_projection;

    const owned_prompt = try alloc.dupe(
        u8,
        if (recovery_checkpoint) |checkpoint| checkpoint.user.text else prompt_text,
    );
    scope.owned_prompt = owned_prompt;

    var skill_catalog: skill_runtime.CatalogLease = if (!state.cfg.minimalKernel()) state.skills.acquireCatalog() else .{};
    if (!state.cfg.minimalKernel()) scope.skill_catalog = &skill_catalog;
    const host_instructions = try client_instructions.compose(
        alloc,
        state.host_instructions,
        session.client_system_prompt,
    );
    scope.host_instructions = host_instructions;
    for (state.context_snapshot.notices) |notice| try pushContextNotice(@ptrCast(&ctx), notice);

    session.session_rt.setConversationLanguageFromUserMessage(owned_prompt);
    const context_history = try session.session_rt.snapshotHistory(alloc);
    scope.context_history = context_history;
    var context_snapshot = try state.context_snapshot.dupe(alloc);
    scope.context_snapshot = &context_snapshot;
    const prompt_author: types.MessageAuthor = if (recovery_checkpoint) |checkpoint| checkpoint.user.author else .user;

    const current_images = if (recovery_checkpoint) |checkpoint| checkpoint.user.images else prompt_input.images;
    const authorized_image_catalog = if (recovery_checkpoint != null)
        prior_image_catalog
    else
        try session.session_rt.snapshotImageCatalog(alloc, current_images);
    if (recovery_checkpoint == null) scope.authorized_image_catalog = authorized_image_catalog;

    var sign_in = try TurnSignIn.capture(alloc, state, session);
    scope.sign_in = &sign_in;
    const first_grants = try copySessionGrants(alloc, state, session);
    scope.first_grants = first_grants;
    var job: worker_runtime.QueuedPrompt = .{
        .turn_id = if (recovery_checkpoint) |checkpoint| checkpoint.turn_id else 0,
        .input_id = scope.unused_v2_input_id,
        .prompt = @constCast(owned_prompt),
        .author = prompt_author,
        .images = @constCast(current_images),
        .authorized_image_catalog = authorized_image_catalog,
        .model = session.model,
        .api_key = &.{},
        .provider = session.provider,
        .permission_mode = captured_permission_mode,
        .history = context_history,
        .unversioned_history_count = session.session_rt.unversionedHistoryEnd(),
        .grants = first_grants,
        .context_snapshot = context_snapshot,
        .attached_files = .{
            .targets = prompt_input.targets,
            .omissions = prompt_input.omissions,
            .omission_summary = prompt_input.omission_summary,
        },
        .resumed = .{
            .checkpoint = recovery_checkpoint,
            .request = recovery_resume,
            .stop = continued_turn,
            .source_presented = recovery_checkpoint != null and !prompt_input.fresh_output,
        },
    };
    sign_in.apply(&job);

    session.context_used.store(0, .release);
    const deps = agentRuntimeDeps(&ctx);
    var dynamic_tool_arena = std.heap.ArenaAllocator.init(alloc);
    scope.dynamic_tool_arena = &dynamic_tool_arena;
    const initial_dynamic_tools = try initialDynamicTools(&ctx, dynamic_tool_arena.allocator());
    var agent_config = buildAgentConfig(state, session, .{
        .skill_catalog = .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
        .host_instructions = host_instructions,
        .initial_dynamic_tools = initial_dynamic_tools,
        .advertised_tool_names = tool_projection.advertised_names,
        .advertised_functions = tool_projection.advertised_functions,
        .custom_tool_guidance = tool_projection.custom_guidance,
    });
    agent_config.session_child_capability = sessionChildCapability(session);
    agent_config.toolbox_behind = tool_projection.toolbox_builtins;
    if (comptime !host_target.is_wasm) if (state.cfg.allowsAcpMcp()) if (session.mcp_host) |h| {
        const toolbox_arena = dynamic_tool_arena.allocator();
        agent_config.toolbox_mcp_servers = try h.catalog.serverNames(toolbox_arena);
    };
    maybeStartAcpTitleTask(state, session, owned_prompt, recovery_checkpoint != null, ctx.observer);
    scope.complete_title_task = true;
    scope.unused_v2_input_id = null;
    const first_turn = agent_runtime.processAgentPrompt(&session.session_rt.agent, &deps, null, .{
        .view = state.lifecycle_view,
        .scope = .{
            .kind = .acp,
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
        .user_hooks = state.hooksRuntime(),
        .trust_required = true,
        .libfx = state.cfg.minimalKernel(),
    }, agent_config, job);
    usage_total.add(session.session_rt.agent.turn_usage);
    return endPrompt(state, session, alloc, &ctx, &deps, agent_config, job, usage_total, &prompt_input, &native_taken, first_turn);
}

fn endPrompt(
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    ctx: *AcpContext,
    deps: *const agent_runtime.AgentRuntimeDeps,
    agent_config: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
    usage_total: *types.Usage,
    prompt_input: *ParsedPromptInput,
    native_taken: *?session_runtime.SessionRuntime.TakenTurn,
    first_turn: anyerror!void,
) !TerminalOutcome {
    if (comptime server.has_v2_session_store) {
        if (native_taken.*) |taken| {
            const yielded = if (first_turn) |_| false else |err| err == error.TurnYielded;
            if (ctx.history_committed or yielded) {
                types.freeHistoryTurn(state.alloc, taken.turn);
            } else returnStoppedTurn(state.alloc, session, taken);
            native_taken.* = null;
        }
    }
    first_turn catch |err| {
        if (yieldedTurnStop(err)) |stop| {
            prompt_input.retainImageSnapshots();
            return stop;
        }
        if (err == error.NonInteractivePermissionRequired) {
            ctx.applyRefusalStopReason();
        } else if (err == error.Cancelled and session.cancel_flag.load(.seq_cst)) {
            ctx.stop_reason = .cancelled;
            commitCancelledJournalTurn(alloc, state.alloc, session, prompt_input) catch |commit_err| {
                debug_trace.logf("session", "event=libfx_journal_interrupted_commit_failed err={s}", .{@errorName(commit_err)});
            };
        } else if (refusesAfterContentFilter(err, ctx.content_filter_blocked, state.cfg.minimalKernel())) {
            ctx.refuseAfterContentFilter();
            dropRefusedV2Turn(state, session, ctx.stop_reason);
            endJournalTurn(alloc, state.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={s} turn_err={s}", .{ @errorName(end_err), @errorName(err) });
            };
            return .{ .stop_reason = ctx.stop_reason };
        } else {
            endJournalTurn(alloc, state.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={s} turn_err={s}", .{ @errorName(end_err), @errorName(err) });
            };
            dropFailedV2Turn(state, session, err);
            return promptExecutionFailure(err);
        }
    };
    dropRefusedV2Turn(state, session, ctx.stop_reason);
    try endJournalTurn(alloc, state.alloc, session);
    var report_base = job;
    report_base.grants = &.{};
    if (try runReportTurns(state, session, alloc, ctx, deps, agent_config, report_base, usage_total)) |outcome| {
        prompt_input.retainImageSnapshots();
        return outcome;
    }
    prompt_input.retainImageSnapshots();
    completeAcpTitleTask(state, session);
    try sessions.sendActiveSessionInfoUpdate(state, alloc);
    try sessions.sendActiveSessionUsageUpdate(state, alloc);

    if (state.cfg.minimalKernel()) server.releaseSteeringInterrupt(state);
    if (session.cancel_flag.load(.seq_cst)) {
        ctx.stop_reason = .cancelled;
    }

    return .{ .stop_reason = ctx.stop_reason };
}

fn maybeStartAcpTitleTask(
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    prompt_text: []const u8,
    recovery: bool,
    observer: ?*observation.Observer,
) void {
    if (comptime @import("builtin").is_test) return;
    if (comptime host_target.is_wasm) return;
    if (!state.session_titles or recovery) return;
    if (session.title_task != null) return;
    if (session.session_rt.agent.history.items.len != 0) return;
    const session_id = session.sink.id() orelse return;
    const bundle = state.cfg.provider_set.select(session.provider);
    const provider_title_model = bundle.title_model orelse return;
    const title_model = if (session.provider == .gateway)
        token_pass_team.modelForSideCall(.title, session.model, provider_title_model)
    else
        provider_title_model;
    const agent_stream = bundle.agent_stream orelse return;
    const excerpt = session_title_generation.promptExcerpt(prompt_text) orelse return;
    if (session.credential_source != .host_managed and session.credential_source != .configured and session.api_key.len == 0) return;
    const task = session_title_generation.Task.create(.{
        .observer = observer,
        .session_id = session_id,
        .model = title_model,
        .prompt_excerpt = excerpt,
        .api_key = if (session.api_key.len > 0) session.api_key else null,
        .gateway_team = state.gateway_team,
        .account_id = session.account_id,
        .credential_source = session.credential_source,
        .reads_shared_sign_in = true,
        .stream_provider = agent_stream,
        .gateway_routing = .on(session.provider, state.provider_order, state.provider_strict),
    }) catch return;
    task.spawn() catch |err| {
        debug_trace.logf("session", "event=title_generation result=unavailable reason=spawn err={s}", .{@errorName(err)});
        task.destroy();
        return;
    };
    session.title_task = task;
}

fn completeAcpTitleTask(state: *server.ServerState, session: *server.ActiveSessionState) void {
    _ = state;
    const task = session.title_task orelse return;
    session.title_task = null;
    defer task.destroy();
    task.joinOrCancel(&session.cancel_flag, session_title_generation.after_turn_grace_ms);
    const title = task.takeTitle() orelse return;
    defer std.heap.c_allocator.free(title);
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (session.sink.id()) |stored_id| {
        if (!std.mem.eql(u8, stored_id, task.session_id)) {
            debug_trace.logf("session", "event=title_generation_apply result=dropped reason=session_changed session={s}", .{task.session_id});
            return;
        }
        const installed = session.sink.generatedTitle(session.session_rt.agent.history.items, title) catch |err| {
            debug_trace.logf("session", "event=title_generation_apply result=failed session={s} err={s}", .{ task.session_id, @errorName(err) });
            return;
        };
        if (installed) debug_trace.logf("session", "event=title_generation_apply result=installed session={s}", .{task.session_id});
    }
}

pub fn runSubagentChild(
    raw: ?*anyopaque,
    turn: *subagent_execution.TurnContext,
    message: subagent_domain.QueuedMessage,
    admission: subagent_domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) subagent_execution.ServiceError!subagent_execution.RunOutcome {
    const state: *server.ServerState = @ptrCast(@alignCast(raw.?));
    const subagent_host = state.subagent_host orelse return error.ProviderFailed;
    const alloc = state.alloc;
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    const active = if (state.active_session) |*session| session else {
        state.subagent_authority_mutex.unlock(io_mod.getIo());
        return error.ProviderFailed;
    };
    const session_id = active.session_id;
    const captured_mode = active.mode;
    const captured_hooks = active.observer_hooks;
    const captured_host = active.mcp_host;
    var route = ModelRoute.take(alloc, state, active) catch |err| {
        state.subagent_authority_mutex.unlock(io_mod.getIo());
        return err;
    };
    var project_context = state.context_snapshot.dupe(alloc) catch |err| {
        route.deinit(alloc);
        state.subagent_authority_mutex.unlock(io_mod.getIo());
        return err;
    };
    state.subagent_authority_mutex.unlock(io_mod.getIo());
    defer route.deinit(alloc);
    defer project_context.deinit(alloc);
    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_id = session_id,
        .captured_mode = captured_mode,
        .captured_permission_mode = admission.permission_mode,
        .captured_mcp_host = .{ .host = captured_host },
        .route = &route,
    };
    defer ctx.deinitPublishedToolCalls();
    var child_bridge: libfx_hooks.Bridge = undefined;
    if (captured_hooks) |hook_config| {
        child_bridge.init(alloc, &state.writer, turn.child_id orelse session_id, message.id, hook_config);
        child_bridge.root_session_id = session_id;
        child_bridge.parent_session_id = admission.parent_id;
        child_bridge.source_session_id = message.source_id;
        child_bridge.work_id = child_bridge.turn_id;
        if (child_bridge.enabled) ctx.observer = &child_bridge.observer;
    }
    var child_projection = shell_projection.buildModelToolProjection(
        alloc,
        state.cfg.mode_registry,
        builtin_tools.advertisement_set,
        captured_mode,
        .{
            .permission_mode = admission.permission_mode,
            .permission_rules = admission.rules,
            .subagent_available = true,
            .behind_toolbox = state.toolbox_behind.slice(),
        },
        .{ .runner = if (comptime host_target.is_wasm) false else state.sandbox_policy != null },
    ) catch return error.OutOfMemory;
    defer child_projection.deinit(alloc);
    var skill_catalog: skill_runtime.CatalogLease = if (!state.cfg.minimalKernel()) state.skills.acquireCatalog() else .{};
    defer if (!state.cfg.minimalKernel()) skill_catalog.deinit();
    const subagent_sign_in: ToolSignIn = .{
        .api_key = route.api_key,
        .credential_source = route.credential_source,
        .account_id = route.account_id,
        .gateway_team = route.gateway_team,
    };
    return subagent_agent_adapter.run(.{
        .toolbox_behind = child_projection.toolbox_builtins,
        .host = subagent_host,
        .tool_context = ctx.toolContextWithSignIn(subagent_sign_in, &.{}),
        .provider_set = state.cfg.provider_set,
        .system_prompt = state.cfg.prompt_policy.systemPromptFor(state.terminal_ui),
        .model_prompt_overlay = state.cfg.prompt_policy.modelPromptOverlay(admission.model),
        .skill_catalog = .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
        .advertised_tool_names = child_projection.advertised_names,
        .advertised_functions = child_projection.advertised_functions,
        .custom_tool_guidance = child_projection.custom_guidance,
        .context_registry = state.cfg.context_registry,
        .context_enabled = state.context_enabled,
        .project_context = project_context.modelVisibleBytes(),
        .lifecycle_view = state.lifecycle_view,
        .workspace_capture = childCaptureTarget(state),
        .user_hooks = state.hooksRuntime(),
        .hooks_trust_required = true,
    }, turn, message, admission, cancel);
}

fn refreshProjectContext(
    state: *server.ServerState,
    alloc: Allocator,
    session: ?*server.ActiveSessionState,
) context_contract.ProviderError!void {
    {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        state.context_snapshot.deinit(alloc);
    }
    if (!state.context_enabled) return;

    var instructions: runtime_user_hooks.InstructionFilterState = .{
        .lifecycle = if (session) |active| server.connectionLifecycle(state, active, alloc) else null,
    };
    const gathered = state.cfg.context_registry.gatherDefaultSnapshot(alloc, .{
        .workspace_root = state.workspace_root,
        .access_scope = state.workspace_access.scope(state.workspace_root),
        .context_limits = state.context_limits,
        .instruction_filter = instructions.filter(),
    }) catch |err| {
        debug_trace.logf("context", "acp gather failed err={s}", .{@errorName(err)});
        return err;
    };
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    state.context_snapshot = gathered;
}

fn initialDynamicTools(
    ctx: *AcpContext,
    arena: Allocator,
) ![]const agent_stream_provider.DynamicFunctionTool {
    const host_tools = ctx.state.host_tools.dynamic_tools;
    if (comptime host_target.is_wasm) return host_tools;
    const session = if (ctx.state.active_session) |*active| active else return host_tools;
    const session_mcp_host = if (ctx.state.cfg.allowsAcpMcp()) session.mcp_host else null;
    const loaded = if (session_mcp_host) |h| try h.catalog.snapshotAlwaysLoadedTools(
        arena,
        permissions.mcpRules(ctx.captured_permission_mode orelse session.permission_mode, session.permission_rules),
        ctx.state.context_limits,
        .unrestricted,
        &session.cancel_flag,
    ) else return host_tools;
    if (loaded.notice) |notice| try pushContextNotice(@ptrCast(ctx), notice);
    if (loaded.tools.len == 0) return host_tools;
    var tools: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    try tools.ensureTotalCapacity(arena, host_tools.len + loaded.tools.len);
    tools.appendSliceAssumeCapacity(host_tools);
    for (loaded.tools) |selected| {
        try runtime_gateway_step.recordSelectedDynamicTool(arena, &tools, selected);
    }
    debug_trace.logf("mcp", "advertised always-loaded MCP tools count={d}", .{loaded.tools.len});
    return tools.items;
}

const AgentConfigSections = struct {
    host_instructions: []const u8 = "",
    initial_dynamic_tools: ?[]const agent_stream_provider.DynamicFunctionTool = null,
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    advertised_tool_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    custom_tool_guidance: []const u8,
};

fn buildAgentConfig(
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    sections: AgentConfigSections,
) agent_runtime.Config {
    return .{
        .system_prompt = state.cfg.prompt_policy.systemPromptFor(state.terminal_ui),
        .host_instructions = sections.host_instructions,
        .model_prompt_overlay = state.cfg.prompt_policy.modelPromptOverlay(session.model),
        .skill_catalog = sections.skill_catalog,
        .gateway_retry_count = state.cfg.gateway_retry_count,
        .gateway_chat_url = state.cfg.gateway_chat_url,
        .advertised_tool_names = sections.advertised_tool_names,
        .advertised_functions = sections.advertised_functions,
        .initial_dynamic_tools = sections.initial_dynamic_tools orelse state.host_tools.dynamic_tools,
        .provider_capabilities = state.cfg.provider_set.select(session.provider).capabilities,
        .custom_tool_guidance = sections.custom_tool_guidance,
        .agent_step_limit = session.agent_step_limit,
        .max_tool_result_bytes = session.max_tool_result_bytes,
        .auto_compact_percent = state.auto_compact_percent,
        .cancel_flag = &session.cancel_flag,
        .fast_mode = session.fast_mode,
        .ultrafast_mode = session.ultrafast_mode,
        .effort = session.effort,
        .provider_order = if (session.provider == .gateway) state.provider_order else &.{},
        .provider_strict = session.provider == .gateway and state.provider_strict,
        .first_call_tool_choice = session.first_call_tool_choice,
        .workspace_root = state.workspace_root,
        .access_scope = state.workspace_access.scope(state.workspace_root),
        .enforce_response_language = !state.cfg.minimalKernel(),
        .context_limits = state.context_limits,
    };
}

const PendingPromptImage = struct {
    id: usize,
    bytes: []u8,
    media_type: []u8,
    source_ref: ?[]u8 = null,
    stored_name: ?session_codec.ImageName = null,

    fn deinit(self: *PendingPromptImage, alloc: Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.media_type);
        if (self.source_ref) |value| alloc.free(value);
        self.* = undefined;
    }
};

const max_host_time_ms: i64 = (1 << 53) - 1;

const ParsedPromptInput = struct {
    text: []u8,
    continue_recovery: bool = false,
    host_stopped: bool = false,
    fresh_output: bool = false,
    input_id: ?[]u8 = null,
    turn_id: ?[]u8 = null,
    rerun_call_ids: [][]u8 = &.{},
    input_accepted: bool = false,
    yield_at_ms: ?i64 = null,
    targets: []context_contract.ApplicableTarget = &.{},
    omissions: []context_contract.ContextOmissionInput = &.{},
    omission_summary: ?context_contract.ContextOmissionSummary = null,
    pending_images: []PendingPromptImage = &.{},
    images: []types.ImageAttachment = &.{},
    retain_image_snapshots: bool = false,

    fn captureImages(self: *ParsedPromptInput, alloc: Allocator, snapshot_dir: []const u8) !void {
        if (self.pending_images.len == 0) return;
        const images = try alloc.alloc(types.ImageAttachment, self.pending_images.len);
        var captured: usize = 0;
        errdefer {
            for (images[0..captured]) |attachment| {
                image_attachments.discardImageAttachment(alloc, attachment);
            }
            alloc.free(images);
        }
        for (self.pending_images, 0..) |pending, index| {
            images[index] = try image_attachments.captureInlineImageBytes(
                alloc,
                pending.id,
                pending.media_type,
                pending.bytes,
                snapshot_dir,
            );
            captured += 1;
            if (pending.source_ref) |value| images[index].source_ref = try alloc.dupe(u8, value);
        }
        self.images = images;
    }

    fn captureImagesInline(self: *ParsedPromptInput, alloc: Allocator) !void {
        if (self.pending_images.len == 0) return;
        const images = try alloc.alloc(types.ImageAttachment, self.pending_images.len);
        var captured: usize = 0;
        errdefer {
            for (images[0..captured]) |attachment| {
                types.freeImageAttachment(alloc, attachment);
            }
            alloc.free(images);
        }
        for (self.pending_images, 0..) |pending, index| {
            var attachment = if (pending.bytes.len == 0) ref: {
                if (pending.source_ref == null or !image_data.supportedMediaType(pending.media_type)) return error.InvalidPromptImage;
                const path = try alloc.print(image_attachments.inline_image_path_prefix ++ "{d}", .{pending.id});
                errdefer alloc.free(path);
                break :ref types.ImageAttachment{
                    .id = pending.id,
                    .path = path,
                    .media_type = try alloc.dupe(u8, pending.media_type),
                };
            } else try image_attachments.captureInlineImageBytesInMemory(
                alloc,
                pending.id,
                pending.media_type,
                pending.bytes,
            );
            errdefer types.freeImageAttachment(alloc, attachment);
            if (pending.source_ref) |value| attachment.source_ref = try alloc.dupe(u8, value);
            images[index] = attachment;
            captured += 1;
        }
        self.images = images;
    }

    fn noteStoredImages(self: *const ParsedPromptInput, session_alloc: Allocator, journal: *libfx_journal.Journal) Allocator.Error!void {
        std.debug.assert(self.images.len == self.pending_images.len);
        for (self.images, self.pending_images) |image, pending| {
            const name = pending.stored_name orelse continue;
            try journal.noteStoredImage(session_alloc, image, name);
        }
    }

    fn retainImageSnapshots(self: *ParsedPromptInput) void {
        self.retain_image_snapshots = true;
    }

    fn deinit(self: *ParsedPromptInput, alloc: Allocator) void {
        alloc.free(self.text);
        if (self.input_id) |id| alloc.free(id);
        if (self.turn_id) |id| alloc.free(id);
        for (self.rerun_call_ids) |id| alloc.free(id);
        if (self.rerun_call_ids.len > 0) alloc.free(self.rerun_call_ids);
        for (self.targets) |target| alloc.free(@constCast(target.path));
        if (self.targets.len > 0) alloc.free(self.targets);
        for (self.omissions) |omission| alloc.free(@constCast(omission.source));
        if (self.omissions.len > 0) alloc.free(self.omissions);
        for (self.pending_images) |*pending| pending.deinit(alloc);
        if (self.pending_images.len > 0) alloc.free(self.pending_images);
        if (self.images.len > 0) {
            if (self.retain_image_snapshots) {
                types.freeImageAttachmentSlice(alloc, self.images);
            } else {
                image_attachments.discardImageAttachmentSlice(alloc, self.images);
            }
        }
        self.* = undefined;
    }
};

fn decodePromptImageData(alloc: Allocator, data_value: std.json.Value) ![]u8 {
    if (data_value != .string) return error.InvalidPromptImage;
    const decoder = @import("../core/shared/base64_decode.zig").standard;
    const decoded_len = decoder.calcSizeForSlice(data_value.string) catch
        return error.InvalidPromptImage;
    if (decoded_len == 0) return error.InvalidPromptImage;
    if (decoded_len > image_attachments.max_image_bytes) {
        return error.ImageTooLarge;
    }
    if (std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(decoded_len) != data_value.string.len) {
        return error.InvalidPromptImage;
    }
    const decoded = try alloc.alloc(u8, decoded_len);
    errdefer alloc.free(decoded);
    decoder.decode(decoded, data_value.string) catch
        return error.InvalidPromptImage;
    return decoded;
}

fn takePromptImageAttachment(
    alloc: Allocator,
    attachments: ?host_attachments.Store,
    value: std.json.Value,
) ![]u8 {
    const store = attachments orelse return error.UnsupportedPromptImage;
    const id = host_attachments.idFromJson(value) orelse return error.InvalidPromptImage;
    const bytes = store.take(alloc, id, image_attachments.max_image_bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AttachmentTooLarge => error.ImageTooLarge,
        error.AttachmentUnavailable => error.InvalidPromptImage,
    };
    if (bytes.len == 0) {
        alloc.free(bytes);
        return error.InvalidPromptImage;
    }
    return bytes;
}

const max_rerun_calls = 128;
const max_call_id_bytes = 256;

fn ownedCallIds(alloc: Allocator, value: std.json.Value) Allocator.Error![][]u8 {
    if (value != .array) return &.{};
    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |id| alloc.free(id);
        ids.deinit(alloc);
    }
    for (value.array.items) |item| {
        if (ids.items.len == max_rerun_calls) break;
        if (item != .string or item.string.len == 0 or item.string.len > max_call_id_bytes) continue;
        try ids.append(alloc, try alloc.dupe(u8, item.string));
    }
    if (ids.items.len == 0) return &.{};
    return ids.toOwnedSlice(alloc);
}

fn parsePromptInputWithFirstImageId(
    alloc: Allocator,
    params_json: []const u8,
    first_image_id: usize,
    attachments: ?host_attachments.Store,
) !ParsedPromptInput {
    if (first_image_id == 0) return error.InvalidImageId;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params_json, .{}) catch
        return .{ .text = try alloc.dupe(u8, "") };
    defer parsed.deinit();

    if (parsed.value != .object) return .{ .text = try alloc.dupe(u8, "") };

    const continue_recovery = acp_types.fxMetaBool(parsed.value.object, "continueRecovery") orelse false;
    const host_stopped = acp_types.fxMetaBool(parsed.value.object, "hostStopped") orelse false;
    const fresh_output = acp_types.fxMetaBool(parsed.value.object, "freshOutput") orelse false;
    const input_id: ?[]const u8 = if (acp_types.fxMetaField(parsed.value.object, "inputId")) |value|
        if (value == .string and libfx_steering.validInputId(value.string)) value.string else null
    else
        null;
    const input_accepted = acp_types.fxMetaBool(parsed.value.object, "inputAccepted") orelse false;
    const turn_id: ?[]const u8 = if (acp_types.fxMetaField(parsed.value.object, "turnId")) |value|
        if (value == .string and libfx_steering.validInputId(value.string)) value.string else null
    else
        null;
    const rerun_value = acp_types.fxMetaField(parsed.value.object, "rerun");
    const yield_at_ms: ?i64 = if (acp_types.fxMetaInteger(parsed.value.object, "yieldAt")) |ms|
        if (ms > 0 and ms <= max_host_time_ms) ms else null
    else
        null;

    const prompt_arr = parsed.value.object.get("prompt") orelse
        return .{ .text = try alloc.dupe(u8, ""), .continue_recovery = continue_recovery, .host_stopped = host_stopped, .fresh_output = fresh_output };
    if (prompt_arr != .array) return .{ .text = try alloc.dupe(u8, ""), .continue_recovery = continue_recovery, .host_stopped = host_stopped, .fresh_output = fresh_output };

    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(alloc);
    var targets: std.ArrayList(context_contract.ApplicableTarget) = .empty;
    defer {
        for (targets.items) |target| alloc.free(@constCast(target.path));
        targets.deinit(alloc);
    }
    var omissions: std.ArrayList(context_contract.ContextOmissionInput) = .empty;
    var pending_images: std.ArrayList(PendingPromptImage) = .empty;
    defer {
        for (pending_images.items) |*pending| pending.deinit(alloc);
        pending_images.deinit(alloc);
    }
    var omission_summary: context_contract.ContextOmissionSummaryBuilder = .{};
    defer {
        for (omissions.items) |omission| alloc.free(@constCast(omission.source));
        omissions.deinit(alloc);
    }

    for (prompt_arr.array.items) |block| {
        if (block != .object) continue;
        const block_type = block.object.get("type") orelse continue;
        if (block_type != .string) continue;

        if (std.mem.eql(u8, block_type.string, "text")) {
            if (block.object.get("text")) |text_val| {
                if (text_val == .string) {
                    if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
                    try text_buf.appendSlice(alloc, text_val.string);
                }
            }
        } else if (std.mem.eql(u8, block_type.string, "image")) {
            const media_type_value = block.object.get("mimeType") orelse return error.InvalidPromptImage;
            if (media_type_value != .string or media_type_value.string.len == 0) {
                return error.InvalidPromptImage;
            }
            const source_ref_value: ?[]const u8 = if (block.object.get("sourceRef")) |value| ref: {
                if (value != .string or !image_data.validSourceRef(value.string)) return error.InvalidPromptImage;
                break :ref value.string;
            } else null;
            const decoded = if (acp_types.fxMetaField(block.object, "attachment")) |attachment| bytes: {
                if (block.object.get("data") != null) return error.InvalidPromptImage;
                break :bytes try takePromptImageAttachment(alloc, attachments, attachment);
            } else if (block.object.get("data")) |data_value|
                try decodePromptImageData(alloc, data_value)
            else bytes: {
                if (source_ref_value == null or !image_data.supportedMediaType(media_type_value.string)) return error.InvalidPromptImage;
                break :bytes try alloc.alloc(u8, 0);
            };
            errdefer alloc.free(decoded);
            const stored_name: ?session_codec.ImageName = if (acp_types.fxMetaField(block.object, "stored")) |value| name: {
                if (value != .string or decoded.len == 0) return error.InvalidPromptImage;
                break :name session_codec.imageName(value.string) orelse return error.InvalidPromptImage;
            } else null;

            const image_id = std.math.add(usize, first_image_id, pending_images.items.len) catch
                return error.ImageIdOverflow;
            if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
            var placeholder: std.Io.Writer.Allocating = .init(alloc);
            defer placeholder.deinit();
            try image_attachments.writeImagePlaceholder(&placeholder.writer, image_id);
            try text_buf.appendSlice(alloc, placeholder.writer.buffered());

            const media_type = try alloc.dupe(u8, media_type_value.string);
            errdefer alloc.free(media_type);
            const source_ref = if (source_ref_value) |value| try alloc.dupe(u8, value) else null;
            errdefer if (source_ref) |value| alloc.free(value);
            try pending_images.append(alloc, .{
                .id = image_id,
                .bytes = decoded,
                .media_type = media_type,
                .source_ref = source_ref,
                .stored_name = stored_name,
            });
        } else if (std.mem.eql(u8, block_type.string, "resource")) {
            if (block.object.get("resource")) |resource| {
                if (resource == .object) {
                    const uri = if (resource.object.get("uri")) |uri_value|
                        if (uri_value == .string) uri_value.string else ""
                    else
                        "";
                    if (uri.len > 0) {
                        if (try localFileTargetPath(alloc, uri)) |path| {
                            errdefer alloc.free(path);
                            try targets.append(alloc, .{ .path = path, .kind = .file });
                        } else {
                            var duplicate = false;
                            for (omissions.items) |omission| {
                                if (omission.reason == .unsafe_target and std.mem.eql(u8, omission.source, uri)) {
                                    duplicate = true;
                                    break;
                                }
                            }
                            if (!duplicate) {
                                if (omissions.items.len < context_contract.Limits.project_omission_records) {
                                    const source = try alloc.dupe(u8, uri);
                                    errdefer alloc.free(source);
                                    try omissions.append(alloc, .{
                                        .source = source,
                                        .reason = .unsafe_target,
                                    });
                                } else {
                                    omission_summary.add(uri, .unsafe_target);
                                }
                            }
                        }
                    }
                    if (resource.object.get("text")) |text_val| {
                        if (text_val == .string) {
                            if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
                            if (uri.len > 0) {
                                try text_buf.appendSlice(alloc, "File: ");
                                try text_buf.appendSlice(alloc, uri);
                                try text_buf.append(alloc, '\n');
                            }
                            try text_buf.appendSlice(alloc, text_val.string);
                        }
                    }
                }
            }
        }
    }

    var result = ParsedPromptInput{
        .text = try alloc.dupe(u8, text_buf.items),
        .continue_recovery = continue_recovery,
        .host_stopped = host_stopped,
        .fresh_output = fresh_output,
        .input_accepted = input_accepted,
        .yield_at_ms = yield_at_ms,
    };
    errdefer result.deinit(alloc);
    if (input_id) |id| result.input_id = try alloc.dupe(u8, id);
    if (turn_id) |id| result.turn_id = try alloc.dupe(u8, id);
    if (rerun_value) |value| result.rerun_call_ids = try ownedCallIds(alloc, value);
    result.targets = try targets.toOwnedSlice(alloc);
    result.omissions = try omissions.toOwnedSlice(alloc);
    result.pending_images = try pending_images.toOwnedSlice(alloc);
    result.omission_summary = omission_summary.finish();
    return result;
}

fn localFileTargetPath(alloc: Allocator, uri_text: []const u8) Allocator.Error!?[]u8 {
    const uri = std.Uri.parse(uri_text) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "file") or
        uri.user != null or
        uri.password != null or
        uri.host != null or
        uri.port != null or
        uri.query != null or
        uri.fragment != null)
    {
        return null;
    }

    const encoded_path = switch (uri.path) {
        .raw, .percent_encoded => |path| path,
    };
    const decoded_storage = try alloc.dupe(u8, encoded_path);
    defer alloc.free(decoded_storage);

    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < decoded_storage.len) {
        const byte = if (decoded_storage[read_index] == '%') blk: {
            if (decoded_storage.len - read_index < 3) return null;
            const value = std.fmt.parseInt(
                u8,
                decoded_storage[read_index + 1 .. read_index + 3],
                16,
            ) catch return null;
            read_index += 3;
            break :blk value;
        } else blk: {
            const value = decoded_storage[read_index];
            read_index += 1;
            break :blk value;
        };
        if (byte == 0) return null;
        decoded_storage[write_index] = byte;
        write_index += 1;
    }
    const decoded_path = decoded_storage[0..write_index];
    if (!std.Io.Dir.path.isAbsolute(decoded_path)) return null;

    var components = std.mem.splitScalar(u8, decoded_path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return null;
    }

    return io_mod.realpathAlloc(alloc, decoded_path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn acpCacheWarmer(state: *server.ServerState, session: *server.ActiveSessionState) ?*@import("../core/agent/runtime/cache_warmer.zig").Warmer {
    if (comptime @import("builtin").is_test or host_target.is_wasm) return null;
    if (state.cfg.minimalKernel() or !state.cache_warming) return null;
    return session.session_rt.cacheWarmer();
}

fn agentRuntimeDeps(ctx: *AcpContext) agent_runtime.AgentRuntimeDeps {
    const session = if (ctx.state.active_session) |*active| active else unreachable;
    session.capture_home = if (!ctx.state.workspace_capture)
        null
    else if (server.sessionsStore(ctx.state)) |store|
        store.home
    else
        null;
    var deps: agent_runtime.AgentRuntimeDeps = .{
        .ctx = @ptrCast(ctx),
        .observer = ctx.observer,
        .agent_stream_provider = server.streamProviderFor(ctx.state, ctx.state.active_session.?.provider),
        .report_usage = reportUsage,
        .flush_assistant_stream_per_content_chunk = host_target.is_wasm,
        .render_assistant_text = false,
        .tool_registry = ctx.toolRegistry(),
        .context_registry = ctx.state.cfg.context_registry,
        .context_enabled = ctx.state.context_enabled,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeSteeringBoundary,
        .cooperative_transport_pulse = if (comptime host_target.is_wasm) .{ .ctx = @ptrCast(ctx), .run = pulseHostSteering } else null,
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermissionOutcomeWithRequest,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermissionOutcomeForRuntime,
        .resolve_tool_action_display_target = if (ctx.state.cfg.allowsNativeTools()) resolveToolActionDisplayTarget else null,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolActionCompleted,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .execute_tool_call = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .publish_deferred_tool_completion = publishDeferredToolCompletion,
        .propagate_history_turn = propagateHistoryTurn,
        .append_turn_piece = if (session.sink.keeps(.turns))
            appendTurnPiece
        else if (session.journal != null)
            appendJournalToolIntent
        else
            null,
        .session_log_turns = false,
        .record_usage = if (session.sink.keeps(.usage)) recordUsage else null,
        .cache_warmer = acpCacheWarmer(ctx.state, session),
        .save_prompt_images = if (session.sink.keeps(.prompt_images)) savePromptImages else null,
        .start_workspace_capture = if (comptime !turn_capture.supported) null else if (session.sink.keeps(.workspace_captures) and session.capture_home != null) startWorkspaceCapture else null,
        .reach_workspace = if (comptime !turn_capture.supported) null else if (session.sink.keeps(.workspace_captures) and session.capture_home != null) reachWorkspace else null,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .cancel_intent = &session.cancel_intent,
        .recovery_checkpoint = if (session.journal != null)
            .{
                .set = setJournalProgress,
                .clear = clearJournalProgress,
            }
        else
            null,
        .propagate_grant = retainAcpGrant,
        .push_event = pushEvent,
        .push_text = pushText,
        .push_reasoning_delta = pushReasoningDelta,
        .push_route_recovery_status = pushRouteRecoveryStatus,
        .save_route_recovery_status = saveRouteRecoveryStatus,
        .save_recovery_record = if (session.sink.keeps(.turns)) saveRecoveryRecord else null,
        .push_tool_lifecycle = pushToolLifecycle,
        .push_diff_block = pushDiffBlock,
        .push_system_notice = pushSystemNotice,
        .push_turn_failure_notice = pushTurnFailureNotice,
        .push_hook_notice = pushHookNotice,
        .push_context_notice = pushContextNotice,
        .push_session_notice = pushSessionNotice,
        .push_command_output_complete = pushCommandOutputComplete,
        .push_http_error = pushHttpError,
        .refresh_gateway_credential = refreshGatewayCredential,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .model_catalog_failure = modelCatalogFailure,
        .format_tool_execution_error = formatToolExecutionError,
        .record_tool_call_rejected = recordToolCallRejected,
        .record_tool_call_failed = recordToolCallFailed,
    };
    if (ctx.state.cfg.allowsNativeTools()) deps.release_agent_terminal_lease = releaseAgentTerminalLease;
    return deps;
}

fn takeSteeringBoundary(
    raw_ctx: *anyopaque,
    arena: Allocator,
    _: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const close_if_empty = kind == .finalizing;
    if (comptime host_target.is_wasm) {
        server.noteSteeringBoundary(ctx.state);
        const host_steering = js_host_steering.state();
        if (host_steering == .open and host_steering.open.handoff) {
            server.noteHostSteeringHandoff(ctx.state);
            if (kind != .cancelled) return .handoff;
            _ = server.takeSteeringInterrupt(ctx.state);
            return .interrupt;
        }
        const steered = kind == .cancelled and host_steering != .closed and
            server.takeSteeringInterrupt(ctx.state) != null;
        const taken = try js_host_steering.takeAll(arena);
        if (taken.len > 0) {
            if (kind != .cancelled) server.releaseSteeringInterrupt(ctx.state);
            try acceptHostSteering(ctx, taken);
            const messages = try arena.alloc(worker_runtime.SteeringMessage, taken.len);
            for (taken, messages) |entry, *message| {
                message.* = .{ .text = entry.text };
                try publishSteeringReplay(ctx, entry.text, null, entry.id);
            }
            return .{ .continue_turn = messages };
        }
        if (steered) return .{ .continue_turn = &.{} };
        if (close_if_empty) {
            ctx.closed_host_steering = true;
            js_host_steering.close();
        }
        return if (kind == .cancelled) .interrupt else .none;
    }
    const kernel = ctx.state.cfg.minimalKernel();
    if (kind == .cancelled and !kernel) return .interrupt;
    if (kind == .cancelled) {
        const interrupt = server.takeSteeringInterrupt(ctx.state) orelse return .interrupt;
        if (interrupt == .handoff) return .interrupt;
    } else if (kernel and server.steeringHandoffPending(ctx.state)) {
        return .handoff;
    }
    const drained = try server.takeSteering(ctx.state, arena, close_if_empty and kernel);
    if (drained.texts.len == 0) return if (kind == .cancelled) .{ .continue_turn = &.{} } else .none;
    try noteJournalPlacement(ctx, drained.input_ids);
    if (kernel and kind != .cancelled) server.releaseSteeringInterrupt(ctx.state);
    for (drained.texts, drained.request_ids, 0..) |text, request_id, index| {
        const input_id: ?[]const u8 = if (index < drained.input_ids.len) drained.input_ids[index] else null;
        try publishSteeringReplay(ctx, text, request_id, input_id);
    }
    const messages = try arena.alloc(worker_runtime.SteeringMessage, drained.texts.len);
    for (drained.texts, messages, 0..) |text, *message, index| {
        const v2_input_id: ?u64 = if (comptime server.has_v2_session_store)
            (if (index < drained.v2_input_ids.len) drained.v2_input_ids[index] else null)
        else
            null;
        message.* = .{ .text = text, .input_id = v2_input_id };
    }
    return .{ .continue_turn = messages };
}

fn cancelOnHostSteeringClosed(ctx: *AcpContext) void {
    if (!ctx.saw_host_steering_open or ctx.closed_host_steering) return;
    const session = if (ctx.state.active_session) |*active| active else return;
    session.turn_cancel.store(true, .seq_cst);
    if (session.cancel_flag.swap(true, .seq_cst)) return;
    debug_trace.eventf("interrupt", "cancel_requested", .{}, "source=host_steering_closed", .{});
}

fn pulseHostSteering(raw_ctx: *anyopaque) anyerror!void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    switch (js_host_steering.state()) {
        .closed => cancelOnHostSteeringClosed(ctx),
        .open => |open| {
            ctx.saw_host_steering_open = true;
            if (open.handoff) {
                server.noteHostSteeringHandoff(ctx.state);
            } else if (server.claimHostSteeringInterrupt(ctx.state, open.queued)) {
                debug_trace.logf("acp", "host steering interrupts the streaming reply queued={d}", .{open.queued});
            }
        },
    }
}

fn noteJournalPlacement(ctx: *AcpContext, input_ids: []const ?[]u8) !void {
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    for (input_ids) |maybe_id| {
        const id = maybe_id orelse continue;
        try journal.notePlaced(ctx.state.alloc, &.{id});
    }
}

fn acceptHostSteering(ctx: *AcpContext, taken: []const js_host_steering.Taken) !void {
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    for (taken) |entry| {
        const id = entry.id orelse continue;
        try journal.append(ctx.alloc, session.session_id, .{ .input_accepted = .{ .id = id, .text = entry.text } });
        try journal.notePlaced(ctx.state.alloc, &.{id});
    }
}

fn publishSteeringReplay(ctx: *AcpContext, text: []const u8, request_id: ?jsonrpc.RequestId, input_id: ?[]const u8) !void {
    var message_id_storage: acp_types.MessageIdBuffer = undefined;
    const message_id = acp_types.generateMessageId(&message_id_storage);
    var update: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer update.deinit();
    try update.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(ctx.session_id, &update.writer);
    try update.writer.writeAll(",\"update\":");
    try acp_types.writeSteeringUserMessageChunk(&update.writer, message_id, text, request_id, input_id);
    try update.writer.writeByte('}');
    try ctx.state.writer.writeNotification(ctx.alloc, "session/update", update.written());
}

fn releaseAgentTerminalLease(raw_ctx: *anyopaque, session_id: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var sign_in = std.heap.ArenaAllocator.init(ctx.alloc);
    defer sign_in.deinit();
    return tool_runtime.release_agent_terminal_lease(try ctx.toolContext(sign_in.allocator()), session_id);
}

fn refreshGatewayCredential(
    raw: *anyopaque,
    alloc: Allocator,
    source: types.CredentialSource,
    mode: auth_runtime.CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?agent_runtime.RefreshedGatewayCredential {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    const token = (try server.refreshModelCredential(
        @ptrCast(ctx.state),
        alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    )) orelse return null;
    return .{ .token = token };
}

fn promptSession(ctx: *AcpContext) ?*server.ActiveSessionState {
    const active = if (ctx.state.active_session) |*session| session else return null;
    return if (std.mem.eql(u8, active.session_id, ctx.session_id)) active else null;
}

fn reportUsage(raw_ctx: *anyopaque, usage: types.Usage) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const active = promptSession(ctx) orelse return;
    const input = usage.input_tokens orelse return;
    const output = usage.output_tokens orelse return;
    const used = std.math.add(u64, input, output) catch return;
    active.context_used.store(std.math.cast(usize, used) orelse std.math.maxInt(usize), .release);
}

fn modelCatalogFailure(raw_ctx: *anyopaque) ?gateway_model_catalog.FailureCategory {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.capabilityResolver().downFailure();
}

fn resolveModelCapabilities(
    raw_ctx: *anyopaque,
    _: Allocator,
    model: []const u8,
) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else return .{};
    const route = ctx.routeView(session);
    const bundle = ctx.state.cfg.provider_set.select(route.provider);
    var sign_in_arena = std.heap.ArenaAllocator.init(ctx.state.alloc);
    defer sign_in_arena.deinit();
    const sign_in = ctx.toolSignIn(sign_in_arena.allocator()) catch |err| {
        debug_trace.logf("acp", "event=model_capabilities_fallback reason=sign_in_copy_failed err={s}", .{@errorName(err)});
        return bundle.fallbackModelCapabilities(model);
    };
    return ctx.capabilityResolver().resolveWithin(
        ctx.state.alloc,
        bundle.model_catalog orelse return bundle.fallbackModelCapabilities(model),
        .{
            .access = credentials.catalogAccessForCredentialAndAccount(
                sign_in.credential_source,
                sign_in.api_key,
                sign_in.gateway_team,
                sign_in.account_id,
            ),
            .endpoint = ctx.state.cfg.gateway_models_path,
            .cancel_flag = &session.cancel_flag,
        },
        model,
        bundle.fallbackModelCapabilities(model),
        gateway_provider.catalog_connect_wait_ms,
    );
}

fn resolveModelOverride(
    raw_ctx: ?*anyopaque,
    alloc: Allocator,
    raw_model: []const u8,
) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx.?));
    const session = if (ctx.state.active_session) |*active| active else return .no_catalog;
    const route = ctx.routeView(session);
    const bundle = ctx.state.cfg.provider_set.select(route.provider);
    if (!bundle.capabilities.authoritative_model_catalog) return .no_catalog;
    var sign_in_arena = std.heap.ArenaAllocator.init(ctx.state.alloc);
    defer sign_in_arena.deinit();
    const sign_in = try ctx.toolSignIn(sign_in_arena.allocator());
    const catalog_provider = bundle.model_catalog orelse return .no_catalog;
    _ = ctx.capabilityResolver().resolveWithin(
        ctx.state.alloc,
        catalog_provider,
        .{
            .access = credentials.catalogAccessForCredentialAndAccount(
                sign_in.credential_source,
                sign_in.api_key,
                sign_in.gateway_team,
                sign_in.account_id,
            ),
            .endpoint = ctx.state.cfg.gateway_models_path,
            .cancel_flag = &session.cancel_flag,
        },
        raw_model,
        bundle.fallbackModelCapabilities(raw_model),
        gateway_provider.catalog_connect_wait_ms,
    ) catch return .no_catalog;
    const entries = ctx.capabilityResolver().catalogEntries() orelse return .no_catalog;
    var ids = try gateway_model_catalog.projectModelIds(alloc, entries);
    defer {
        for (ids.items) |id| alloc.free(id);
        ids.deinit(alloc);
    }
    return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
}

fn availableModelCapabilities(
    raw_ctx: *anyopaque,
    model: []const u8,
) model_capabilities.Capabilities {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else return .{};
    return ctx.capabilityResolver().available(
        model,
        ctx.state.cfg.provider_set.select(ctx.routeView(session).provider).fallbackModelCapabilities(model),
    );
}

fn finalizeTurn(raw_ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
    std.debug.assert(turn_id != 0);
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.turn_kept = disposition == .kept_failure;
    if (disposition == .length_limited) {
        ctx.stop_reason = .max_output_tokens;
    } else if (disposition == .step_limited) {
        ctx.stop_reason = .max_model_turns;
    } else if (disposition == .kept_failure) {
        ctx.stop_reason = .end_turn;
    } else if (outcome == .failed or outcome == .paused) {
        ctx.stop_reason = .refused;
    } else if (outcome == .completed) {
        ctx.stop_reason = .end_turn;
    }
    const cancel_requested = if (ctx.state.active_session) |*session| session.cancel_flag.load(.seq_cst) else false;
    ctx.finishOpenToolCalls(unfinishedToolCallText(outcome, cancel_requested));
}

fn unfinishedToolCallText(outcome: types.TurnPresentationOutcome, cancel_requested: bool) []const u8 {
    if (cancel_requested) return "Cancelled";
    return switch (outcome) {
        .completed => "Tool completion was not reported",
        .interrupted => "Cancelled",
        .failed => "Tool failed",
        .paused => "Tool state preserved for recovery",
    };
}

fn appendRuntimeContext(raw_ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else unreachable;
    try ctx.state.cfg.context_registry.appendDefaultTransient(.{
        .workspace_root = ctx.state.workspace_root,
        .access_scope = ctx.state.workspace_access.scope(ctx.state.workspace_root),
        .interactive = false,
        .permission_mode = ctx.captured_permission_mode orelse session.permission_mode,
        .model = model,
        .subagents = if (ctx.state.cfg.allowsNativeTools())
            if (ctx.state.subagent_host) |team_host| try team_host.teamNote(arena, 0) else null
        else
            null,
    }, arena, messages);
}

fn appendStaticContext(raw_ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.state.cfg.context_registry.appendDefaultStatic(.{
        .project_context = ctx.modelVisibleProjectContext(),
    }, arena, messages);
}

fn snapshotMcpDefinition(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.snapshotMcpDefinition(try ctx.toolContext(arena), arena, name, known);
}

fn resolveUnselectedMcpTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.resolveUnselectedMcpTool(try ctx.toolContext(arena), arena, name);
}

fn validateToolCallTexts(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.state.active_session) |session| {
        const mode = ctx.captured_mode orelse session.mode;
        if (try ctx.state.cfg.mode_registry.toolPolicyDeniedJson(arena, activeToolSet(ctx.state), mode, call.name)) |reason| {
            return .{ .result = .{ .failure = reason } };
        }
    }
    return tool_runtime.validateToolCallTexts(try ctx.toolContext(arena), arena, call);
}

fn checkToolAvailability(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.checkToolAvailability(try ctx.toolContext(arena), arena, call);
}

fn grantsForAdmission(
    arena: Allocator,
    local_grants: []const PermissionGrant,
    session_grants: []const PermissionGrant,
    live_authority: ?agent_runtime.LiveToolAuthority,
) ![]const PermissionGrant {
    return if (live_authority == null)
        try tool_admission.appendGrants(arena, local_grants, session_grants)
    else
        local_grants;
}

fn requestPreparedFileMutationPermissionOutcomeForRuntime(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(try ctx.toolContext(arena), advertised_dynamic_tool_names);
    tool_ctx.permission_review_turn = review_turn;
    const merged_grants = try grantsForAdmission(arena, local_grants, tool_ctx.permission_grants, live_authority);
    const admission = tool_ctx.admissionInputWithLiveAuthority(live_authority);
    return tool_admission.requestPreparedFileMutationPermissionOutcome(
        admission,
        arena,
        call,
        prepared,
        permission_mode,
        merged_grants,
    );
}

fn requestToolPermissionOutcomeWithRequest(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(try ctx.toolContext(arena), advertised_dynamic_tool_names);
    tool_ctx.permission_review_turn = review_turn;
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    const merged_grants = try grantsForAdmission(arena, local_grants, tool_ctx.permission_grants, live_authority);
    const admission = tool_ctx.admissionInputWithLiveAuthority(live_authority);
    return if (revalidation) |request| switch (request) {
        .action => |action| tool_admission.revalidateLiveActionPermissionOutcome(
            admission,
            arena,
            call,
            permission_mode,
            merged_grants,
            action.authority,
            action.human_approval,
        ),
    } else tool_admission.requestPermissionOutcome(
        admission,
        arena,
        call,
        permission_mode,
        merged_grants,
    );
}

const TestReviewTurn = struct {
    tool_calls: [1]ToolCall,
    root_messages: [1][]const u8,

    fn init(root_text: []const u8, call: ToolCall) TestReviewTurn {
        return .{
            .tool_calls = .{call},
            .root_messages = .{root_text},
        };
    }

    fn context(self: *const TestReviewTurn) permission_auto_classifier.ReviewTurnContext {
        return .{
            .model = "openai/gpt-5",
            .pending_assistant = .{ .role = .assistant, .tool_calls = &self.tool_calls },
            .target_call_id = self.tool_calls[0].id,
            .origin = .root,
            .trusted_root_context = self.root_messages[0],
        };
    }
};

fn subagentCardAgent(call_id: []const u8) ?[]const u8 {
    const prefix = "subagent:";
    if (!std.mem.startsWith(u8, call_id, prefix)) return null;
    const rest = call_id[prefix.len..];
    const end = std.mem.findScalar(u8, rest, ':') orelse return null;
    if (end == 0) return null;
    return rest[0..end];
}

fn requestAcpPermission(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    _: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return askAcpPermission(ctx, alloc, request, call, null);
}

const BridgeTurnAsker = struct {
    ctx: *AcpContext,
    lease: *server.mcp_call_lease.TurnLease,
    turn: u64,
    agent: u32,

    fn start(self: *BridgeTurnAsker) void {
        self.lease.lend(self.prompter(), self.turn);
        mcp_call_bridge.turnStarted(self.agent);
    }

    fn end(self: *BridgeTurnAsker) void {
        mcp_call_bridge.turnEnded(self.agent);
        self.lease.revoke(withdrawMcpCallQuestions, @ptrCast(self.ctx.state));
    }

    fn prompter(self: *BridgeTurnAsker) permission_prompter.Prompter {
        return .{
            .observer = self.ctx.observer,
            .context = @ptrCast(self),
            .request_fn = requestAcpBridgePermission,
            .retain_grant_fn = retainAcpBridgeGrant,
            .person_answers = true,
        };
    }
};

fn withdrawMcpCallQuestions(raw: *anyopaque) void {
    server.cancelBridgePermissionRequests(@ptrCast(@alignCast(raw)));
}

fn mcpCallServes(state: *const server.ServerState) bool {
    if (comptime !mcp_call_bridge.supported) return false;
    return state.initialized and state.cfg.allowsNativeTools();
}

fn mcpCallAgent(state: *server.ServerState) mcp_call_capability.AgentCapability {
    return .{ .context = @ptrCast(state), .id = state.mcp_call_lease.agentId(), .open_fn = openMcpCall };
}

fn openMcpCall(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
    const state: *server.ServerState = @ptrCast(@alignCast(raw));
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    if (!state.mcp_call_lease.isAgent(opening.agent_id)) return error.AgentEnded;
    const session = if (state.active_session) |*active| active else return error.AgentEnded;
    const route = try arena.create(ModelRoute);
    route.* = try ModelRoute.take(arena, state, session);
    const ctx = try arena.create(AcpContext);
    ctx.* = .{
        .alloc = state.alloc,
        .state = state,
        .session_id = try arena.dupe(u8, session.session_id),
        .captured_mode = try arena.dupe(u8, session.mode),
        .captured_permission_mode = session.permission_mode,
        .captured_mcp_host = .{ .host = session.mcp_host },
        .route = route,
    };
    const sign_in = try ctx.toolSignInLocked(arena);
    const grants = try types.dupePermissionGrantSlice(arena, session.session_grants);
    var tc = ctx.toolContextWithSignIn(sign_in, grants);
    tc.session_grants = grants;
    tc.permission_prompter = try state.mcp_call_lease.prompter(arena);
    tc.cancel_flag = null;
    tc.observer = null;
    tc.on_mcp_progress = null;
    return tool_runtime.openBridgeRequest(arena, .{ .ctx = tc, .prompt_later = true }, opening);
}

fn requestAcpBridgePermission(
    raw: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    _: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const asker: *BridgeTurnAsker = @ptrCast(@alignCast(raw));
    return askAcpPermission(asker.ctx, alloc, request, call, asker);
}

fn retainAcpBridgeGrant(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
    const asker: *BridgeTurnAsker = @ptrCast(@alignCast(raw));
    return retainAcpGrant(@ptrCast(asker.ctx), tool_name, target_path, shell_epoch);
}

fn askAcpPermission(
    ctx: *AcpContext,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    asked_call: ToolCall,
    bridge: ?*BridgeTurnAsker,
) anyerror!permission_request.OwnedPermissionResponse {
    var validated_arguments: std.Io.Writer.Allocating = .init(alloc);
    defer validated_arguments.deinit();
    try writeValidatedToolArguments(alloc, &validated_arguments.writer, asked_call.arguments_json);

    var pending_arena = std.heap.ArenaAllocator.init(alloc);
    defer pending_arena.deinit();
    var call = asked_call;
    if (bridge) |asker| call.id = try pending_arena.allocator().print("{s}-turn-{d}", .{ asked_call.id, asker.turn });

    prompt_test_controls.pauseBeforePermissionInsert();
    if (server.outboundClosedOrCancelled(ctx.state)) return error.Cancelled;
    if (bridge) |asker| if (!asker.lease.startQuestion(asker.turn)) return error.PermissionPromptUnavailable;
    var question_started = bridge != null;
    defer if (question_started) bridge.?.lease.questionShown();
    const begun = if (bridge != null) server.beginBridgePermissionRequest(ctx.state) else server.beginPermissionRequest(ctx.state);
    const request_id = begun orelse
        return if (server.outboundClosedOrCancelled(ctx.state))
            error.Cancelled
        else
            error.PermissionRequestAlreadyPending;
    errdefer {
        server.cancelPermissionRequest(ctx.state, request_id);
        _ = server.awaitPermissionDecision(ctx.state, request_id);
    }

    const had_card = ctx.hasPublishedToolCall(call.id);
    const for_subagent = subagentCardAgent(call.id) != null;
    const tool_call_id = try ctx.sendToolCallPending(pending_arena.allocator(), call);

    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try params.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(ctx.session_id, &params.writer);
    try params.writer.writeAll(",\"toolCall\":{\"toolCallId\":");
    try jsonrpc.writeJsonStr(tool_call_id, &params.writer);
    try params.writer.writeAll(",\"name\":");
    try jsonrpc.writeJsonStr(acpToolName(call.name), &params.writer);
    try params.writer.writeAll(",\"title\":");
    try jsonrpc.writeJsonStr(request.label, &params.writer);
    try params.writer.writeAll(",\"kind\":");
    try jsonrpc.writeJsonStr(mapToolKind(call.name).jsonString(), &params.writer);
    try params.writer.writeAll(",\"status\":\"pending\",\"rawInput\":");
    try params.writer.writeAll(validated_arguments.written());
    if (request.explanation) |explanation| {
        try params.writer.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
        try jsonrpc.writeJsonStr(explanation, &params.writer);
        try params.writer.writeAll("}}]");
    }
    try params.writer.writeAll("},\"options\":[");
    try writePermissionOption(&params.writer, "allow_once", "Allow once", "allow_once");
    try params.writer.writeByte(',');
    try writePermissionOption(&params.writer, "allow_always", "Allow for this session", "allow_always");
    try params.writer.writeByte(',');
    try writePermissionOption(&params.writer, "reject_once", "Reject", "reject_once");
    try params.writer.writeAll("]}");

    try ctx.state.writer.writeRequest(
        alloc,
        .{ .integer = @intCast(request_id) },
        "session/request_permission",
        params.writer.buffered(),
    );
    if (question_started) {
        question_started = false;
        bridge.?.lease.questionShown();
    }
    const decision = server.awaitPermissionDecision(ctx.state, request_id);
    if (bridge) |asker| if (!had_card) {
        const finished = switch (decision) {
            .once, .always => ctx.sendToolCallCompletedWithCommandResult(tool_call_id, "Allowed. The command's fx mcp call runs.", null),
            else => ctx.sendToolCallError(tool_call_id, if (asker.lease.turnRuns(asker.turn))
                "Refused. The command's fx mcp call runs nothing."
            else
                "The turn ended before an answer. The command's fx mcp call asks again in the next turn."),
        };
        finished catch |err| debug_trace.logf("acp", "fx mcp call approval card not finished call_id={s} err={s}", .{ tool_call_id, @errorName(err) });
    };
    if (for_subagent and !had_card) {
        switch (decision) {
            .once, .always => ctx.sendToolCallCompletedWithCommandResult(tool_call_id, "The parent's check allowed this call.", null) catch |err|
                debug_trace.logf("acp", "approval check card not finished call_id={s} err={s}", .{ tool_call_id, @errorName(err) }),
            else => ctx.sendToolCallError(tool_call_id, "The parent's check refused this call.") catch |err|
                debug_trace.logf("acp", "approval check card not failed call_id={s} err={s}", .{ tool_call_id, @errorName(err) }),
        }
    }
    return permission_request.OwnedPermissionResponse.init(alloc, decision, null);
}

fn writeValidatedToolArguments(alloc: Allocator, writer: *std.Io.Writer, arguments_json: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToolArgumentsJson,
    };
    defer parsed.deinit();
    if (jsonrpc.exceedsValueDepth(parsed.value)) return error.InvalidToolArgumentsJson;
    try text_utils.writeJsonCompact(parsed.value, writer);
}

fn writePermissionOption(
    writer: *std.Io.Writer,
    option_id: []const u8,
    name: []const u8,
    kind: []const u8,
) !void {
    try writer.writeAll("{\"optionId\":");
    try jsonrpc.writeJsonStr(option_id, writer);
    try writer.writeAll(",\"name\":");
    try jsonrpc.writeJsonStr(name, writer);
    try writer.writeAll(",\"kind\":");
    try jsonrpc.writeJsonStr(kind, writer);
    try writer.writeByte('}');
}

fn describeToolAction(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
    });
}

fn resolveToolActionDisplayTarget(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        ctx.toolRegistry(),
        ctx.state.workspace_root,
        &ctx.state.terminal_client,
        &ctx.state.managed_executions,
        call,
    );
}

fn describeToolActionCompleted(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .completed)) |line| return line;
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
    });
}

fn describeToolActionDenied(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .{ .stopped = label })) |line| return line;
    const action = try tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
    });
    return arena.print("{s}: {s}", .{ label, action });
}

fn lifecycleDynamicMcpToolAvailable(ctx: *AcpContext, name: []const u8, advertised_dynamic_tool_names: []const []const u8) bool {
    if (comptime host_target.is_wasm) return false;
    if (ctx.mcpHost()) |h| {
        const capabilities = h.catalog.runtimeCapabilities();
        return dynamicMcpToolAvailable(ctx.toolRegistry(), name, advertised_dynamic_tool_names, capabilities.context, capabilities.has_tool, .unrestricted);
    }
    return false;
}

fn dynamicMcpToolAvailable(registry: tool_dispatch.Registry, name: []const u8, advertised_dynamic_tool_names: []const []const u8, mcp_ctx: ?*anyopaque, has_tool: ?McpHasToolFn, access: tool_mcp_runtime.Access) bool {
    if (!tool_presentation.isAdvertisedDynamicMcpName(registry, name, advertised_dynamic_tool_names)) return false;
    const raw_ctx = mcp_ctx orelse return false;
    const has = has_tool orelse return false;
    return has(raw_ctx, name, access);
}

fn permissionTargetForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        try ctx.toolContext(arena),
        advertised_dynamic_tool_names,
    );
    return tool_admission.permissionTargetForCall(tool_ctx.admissionInput(), arena, call);
}

fn pendingToolCallId(ctx: *AcpContext, arena: Allocator, call: ToolCall) Allocator.Error![]const u8 {
    return ctx.sendToolCallPending(arena, call) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "tool call card dropped, updates use call_unknown call={s} err={s}", .{ call.id, @errorName(err) });
            return "call_unknown";
        },
    };
}

fn executeToolCall(
    raw_ctx: *anyopaque,
    request: agent_runtime.ToolExecutionRequest,
) !ToolExecutionResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));

    const acp_id = try pendingToolCallId(ctx, request.call_allocator, request.call);
    ctx.sendToolCallProgressText(acp_id, null) catch {};

    var tool_sign_in = std.heap.ArenaAllocator.init(ctx.alloc);
    defer tool_sign_in.deinit();
    var tool_ctx = try ctx.toolContext(tool_sign_in.allocator());
    var elicitation_responder = AcpElicitationResponderContext{
        .acp = ctx,
        .tool_call_id = acp_id,
        .operation_cancel_flag = tool_ctx.cancel_flag,
    };
    defer elicitation_responder.deinit();
    if (comptime !host_target.is_wasm) tool_ctx.mcp_input_responder = elicitation_responder.responder();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_messages = request.root_user_messages;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    var progress_ctx = AcpWebSearchProgressContext{ .ctx = ctx, .tool_call_id = acp_id };
    var fetch_progress_ctx = AcpWebFetchProgressContext{ .ctx = ctx, .tool_call_id = acp_id };
    tool_ctx.web_search_progress_ctx = @ptrCast(&progress_ctx);
    tool_ctx.on_web_search_progress = onWebSearchProgress;
    tool_ctx.web_fetch_progress_ctx = @ptrCast(&fetch_progress_ctx);
    tool_ctx.on_web_fetch_progress = onWebFetchProgress;
    var execution_request = request;
    execution_request.session_grants = try grantsForAdmission(
        tool_sign_in.allocator(),
        request.session_grants,
        tool_ctx.permission_grants,
        request.live_authority,
    );
    tool_ctx.session_grants = execution_request.session_grants;
    tool_ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
    tool_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    const result = (if (comptime host_target.is_wasm)
        tool_runtime.executeHostToolCallAuthorized(tool_ctx, execution_request)
    else
        tool_runtime.executeToolCallAuthorized(tool_ctx, execution_request)) catch |err| {
        const err_text = try formatToolExecutionError(
            raw_ctx,
            request.result_allocator,
            request.call.name,
            err,
        );
        sendAuthorizedToolCallError(ctx, request, acp_id, err, err_text);
        return err;
    };

    return completeAuthorizedToolCallTransport(ctx, request, acp_id, result);
}

fn sendAuthorizedToolCallError(
    ctx: *AcpContext,
    _: agent_runtime.ToolExecutionRequest,
    acp_id: []const u8,
    _: anyerror,
    err_text: []const u8,
) void {
    ctx.sendToolCallError(acp_id, err_text) catch {};
}

fn completeAuthorizedToolCallTransport(
    ctx: *AcpContext,
    request: agent_runtime.ToolExecutionRequest,
    acp_id: []const u8,
    result: ToolExecutionResult,
) ToolExecutionResult {
    return completeToolCallTransport(ctx, request.call, acp_id, result);
}

fn recordJournalToolResult(ctx: *AcpContext, call: ToolCall, result: ToolExecutionResult) void {
    if (result.cancelled) return;
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    journal.recordToolResult(ctx.alloc, session.session_id, .{
        .id = call.id,
        .name = call.name,
        .failed = result.status == .failure,
        .output = result.model_output,
        .images = if (result.tool_result_memory) |memory| memory.tool_images else &.{},
    }) catch |err| {
        debug_trace.logf("session", "event=libfx_journal_tool_result_dropped call={s} err={s} answered_by=next_progress", .{ call.id, @errorName(err) });
    };
}

fn completeToolCallTransport(
    ctx: *AcpContext,
    call: ToolCall,
    acp_id: []const u8,
    result: ToolExecutionResult,
) ToolExecutionResult {
    recordJournalToolResult(ctx, call, result);
    const shell_text = tool_call_presentation.shellUpdateContentText(
        ctx.alloc,
        call.name,
        result.display_output orelse result.model_output,
    ) catch null;
    defer if (shell_text) |text| ctx.alloc.free(text);
    const output_text = shell_text orelse toolUpdateContentText(result);
    if (result.status == .failure) {
        ctx.sendToolCallErrorWithCommandResult(
            acp_id,
            output_text,
            result.command_result_json,
        ) catch {};
        return result;
    }
    if (file_mutation_contract.isToolName(call.name) and
        result.committed_file_handoff != null)
    {
        var deferred = result;
        deferred.deferred_tool_completion = .{
            .transport_id = acp_id,
            .content_text = output_text,
            .command_result_json = result.command_result_json,
        };
        return deferred;
    }
    ctx.sendToolCallCompletedWithCommandResult(
        acp_id,
        output_text,
        result.command_result_json,
    ) catch {};
    return result;
}

fn publishCommittedFileHandoff(
    _: *anyopaque,
    _: file_mutation.CommittedFileHandoff,
) agent_runtime.SecondaryPublicationReport {
    return .{ .diff = .skipped, .tracker = .skipped };
}

fn publishDeferredToolCompletion(
    raw_ctx: *anyopaque,
    completion: agent_runtime.DeferredToolCompletion,
) agent_runtime.TransportPublicationOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.sendToolCallCompletedWithCommandResult(
        completion.transport_id,
        completion.content_text,
        completion.command_result_json,
    ) catch |err| {
        debug_trace.logf(
            "acp",
            "deferred ACP completion publication failed call_id={s} err={s}",
            .{ completion.transport_id, @errorName(err) },
        );
        return .failed;
    };
    return .published;
}

const AcpWebSearchProgressContext = struct {
    ctx: *AcpContext,
    tool_call_id: []const u8,
};

const AcpWebFetchProgressContext = struct {
    ctx: *AcpContext,
    tool_call_id: []const u8,
};

fn onWebSearchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebSearchProgress) void {
    const progress_ctx: *AcpWebSearchProgressContext = @ptrCast(@alignCast(raw_ctx));
    progress_ctx.ctx.sendWebSearchProgress(progress_ctx.tool_call_id, progress) catch {};
}

fn onWebFetchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebFetchProgress) void {
    const progress_ctx: *AcpWebFetchProgressContext = @ptrCast(@alignCast(raw_ctx));
    progress_ctx.ctx.sendWebFetchProgress(progress_ctx.tool_call_id, progress) catch {};
}

fn writeWebSearchProgressUpdate(alloc: Allocator, writer: *std.Io.Writer, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
    const text = try tool_presentation.formatWebSearchProgressPlain(alloc, progress);
    defer alloc.free(text);
    try acp_types.writeToolCallUpdate(writer, tool_call_id, .in_progress, text);
}

fn writeWebFetchProgressUpdate(alloc: Allocator, writer: *std.Io.Writer, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
    const text = try tool_presentation.formatWebFetchProgressPlain(alloc, progress);
    defer alloc.free(text);
    try acp_types.writeToolCallUpdate(writer, tool_call_id, .in_progress, text);
}

fn recordToolCallRejected(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.finalUpdateSent(call.id)) return;
    if (call.provisional_id) |provisional_id| {
        if (ctx.finalUpdateSent(provisional_id)) return;
    }
    const acp_id = try pendingToolCallId(ctx, arena, call);
    ctx.sendToolCallErrorWithCommandResult(
        acp_id,
        toolUpdateContentText(.{
            .status = .failure,
            .model_output = model_output,
            .display_output = display_output,
        }),
        command_result_json,
    ) catch {};
}

fn recordToolCallFailed(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    display_output: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const acp_id = try pendingToolCallId(ctx, arena, call);
    ctx.sendToolCallErrorWithCommandResult(
        acp_id,
        toolUpdateContentText(.{
            .status = .failure,
            .model_output = model_output,
            .display_output = display_output,
        }),
        command_result_json,
    ) catch {};
}

fn toolUpdateContentText(result: ToolExecutionResult) []const u8 {
    return tool_call_presentation.toolUpdateContentText(
        result.status == .failure,
        if (result.status == .failure) (result.display_output orelse result.model_output) else result.model_output,
    );
}

fn propagateHistoryTurn(raw_ctx: *anyopaque, turn: HistoryTurn) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.state.active_session) |*session| {
        try persistAcpHistoryTurn(
            ctx.alloc,
            session,
            turn,
            ctx.current_prompt_input,
            ctx.state.alloc,
        );
        if (std.meta.activeTag(turn) != .compacted_summary) ctx.history_committed = true;
    }
}

fn appendTurnPiece(raw_ctx: *anyopaque, progress: agent_runtime.TurnProgress) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const stored_id = session.sink.id() orelse return;
    const intent = session.sink.turnProgress(progress.user, progress.execution, progress.saved_execution, .{ .calls = progress.running_calls, .assistant = progress.running_assistant }, progress.recovery_record) catch |err| {
        debug_trace.logf("session", "event=sessions_v2_stream_failed session={s} err={s}", .{ stored_id, @errorName(err) });
        return err;
    };
    try session.sink.store(intent);
}

fn saveRecoveryRecord(raw_ctx: *anyopaque, record: types.RecoveryRecordWrite) !bool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return false;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const saved = (try session.sink.requestRecord(record)) orelse return false;
    try session.sink.store(saved);
    return true;
}

fn recordUsage(raw_ctx: *anyopaque, usage: types.Usage) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    try session.sink.replyUsage(usage);
}

fn saveRouteRecoveryStatus(raw_ctx: *anyopaque, status: types.RouteRecoveryStatus) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    try session.sink.routeRecoveryStatus(status);
}

fn childCaptureTarget(state: *server.ServerState) ?turn_capture.Target {
    if (comptime !turn_capture.supported) return null;
    if (!state.workspace_capture) return null;
    const store = server.sessionsStore(state) orelse return null;
    const path = if (state.active_session) |*active| active.workspace_root else state.workspace_root;
    return .{ .home = store.home, .path = path };
}

fn workspaceCaptureContext(session: *server.ActiveSessionState) ?turn_capture.Context {
    const log = session.sink.captureLog() orelse return null;
    const home = session.capture_home orelse return null;
    return .{ .session = log, .home = home, .path = session.workspace_root, .alloc = std.heap.c_allocator, .cancel = &session.turn_cancel };
}

fn startWorkspaceCapture(raw_ctx: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return;
    if (step == .settle) return session.turn_capture.settle();
    const context = workspaceCaptureContext(session) orelse return;
    switch (step) {
        .begin => session.turn_capture.begin(context, fresh),
        .capture => session.turn_capture.start(context, &session.session_write_mutex),
        .settle => unreachable,
    }
}

fn reachWorkspace(raw_ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return;
    const context = workspaceCaptureContext(session) orelse return;
    session.turn_capture.reach(context, dir, tool_name, &session.session_write_mutex);
}

fn savePromptImages(raw_ctx: *anyopaque, alloc: std.mem.Allocator, images: []types.ImageAttachment) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const stored_id = session.sink.id() orelse return;
    session.sink.promptImages(alloc, images) catch |err| {
        debug_trace.logf("session", "event=sessions_v2_prompt_images_inline session={s} err={s}", .{ stored_id, @errorName(err) });
    };
}

fn appendJournalToolIntent(raw_ctx: *anyopaque, progress: agent_runtime.TurnProgress) !void {
    if (progress.running_calls.len == 0) return;
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return error.SessionPersistenceUnavailable;
    const registry = ctx.toolRegistry();
    const waits = for (progress.running_calls) |call| {
        const tool = registry.lookup(call.name) orelse continue;
        if (tool.provider_executed or (tool.host_idempotent and tool.host_concurrent)) continue;
        break true;
    } else false;
    const intent_mark = intent: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
        if (!waits) {
            try journal.append(ctx.alloc, session.session_id, .{ .tool_intent = progress.running_calls });
            break :intent null;
        }
        break :intent try journal.appendBarrier(ctx.alloc, session.session_id, .{ .tool_intent = progress.running_calls });
    };
    if (intent_mark) |mark| return storeJournal(ctx.state, ctx.alloc, session.session_id, mark);
}

fn storeJournal(state: *server.ServerState, alloc: Allocator, session_id: []const u8, mark: libfx_journal.Unstored) !void {
    try flushJournal(state, alloc, session_id);
    debug_trace.logf("session", "event=libfx_journal_barrier_stored session={s} seq={d}", .{ session_id, mark.seq });
}

fn flushJournal(state: *server.ServerState, alloc: Allocator, session_id: []const u8) !void {
    if (comptime host_target.is_wasm) return js_host_journal.flush();
    if (server.outboundClosedOrCancelled(state)) return error.Cancelled;
    const outbound_id = (server.beginOutboundRequest(state, .journal) catch
        return error.JournalFlushFailed) orelse
        return if (server.outboundClosedOrCancelled(state))
            error.Cancelled
        else
            error.JournalFlushFailed;
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(state, outbound_id);
        if (server.awaitOutboundResponse(state, outbound_id, .journal)) |owned| {
            var abandoned = owned;
            abandoned.deinit(state.alloc);
        }
    };
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try params.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(session_id, &params.writer);
    try params.writer.writeByte('}');
    state.writer.writeRequest(alloc, .{ .integer = @intCast(outbound_id) }, "libfx/journal_flush", params.written()) catch
        return error.JournalFlushFailed;
    var response = server.awaitOutboundResponse(state, outbound_id, .journal) orelse return error.JournalFlushFailed;
    awaiting = false;
    defer response.deinit(state.alloc);
    if (response.cancelled) return error.Cancelled;
    if (response.error_json != null or response.result_json == null) return error.JournalFlushFailed;
}

fn handBackUnplacedSteersLocked(alloc: Allocator, backing: Allocator, session: *server.ActiveSessionState, journal: *libfx_journal.Journal) !void {
    const ids = try session.steering.takeUnplacedInputs(backing, alloc);
    defer {
        for (ids) |id| alloc.free(id);
        if (ids.len > 0) alloc.free(ids);
    }
    for (ids) |id| try journal.append(alloc, session.session_id, .{ .input_withdrawn = id });
    if (ids.len > 0) debug_trace.logf("acp", "handed back unplaced libfx steers count={d}", .{ids.len});
}

fn copySessionGrants(
    alloc: Allocator,
    state: *server.ServerState,
    session: *const server.ActiveSessionState,
) Allocator.Error![]types.PermissionGrant {
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    return types.dupePermissionGrantSlice(alloc, session.session_grants);
}

const AcpUnansweredApprovalCheck = struct {
    ctx: *AcpContext,
    root_user_intent_context: []const u8,
    advertised_dynamic_tool_names: []const []const u8,

    fn check(raw: *anyopaque, arena: Allocator, agent: []const u8, call: ToolCall) anyerror!?[]const u8 {
        const self: *AcpUnansweredApprovalCheck = @ptrCast(@alignCast(raw));
        var tool_ctx = try self.ctx.toolContext(arena);
        tool_ctx.session_grants = tool_ctx.permission_grants;
        tool_ctx.advertised_dynamic_tool_names = self.advertised_dynamic_tool_names;
        tool_ctx.root_user_intent_context = self.root_user_intent_context;
        return tool_runtime.checkSubagentApprovalCall(tool_ctx, arena, agent, call);
    }
};

fn runReportTurns(
    state: *server.ServerState,
    session: *server.ActiveSessionState,
    alloc: Allocator,
    ctx: *AcpContext,
    deps: *const agent_runtime.AgentRuntimeDeps,
    agent_config: agent_runtime.Config,
    base: worker_runtime.QueuedPrompt,
    usage_total: *types.Usage,
) !?TerminalOutcome {
    if (!state.cfg.allowsNativeTools()) return null;
    const tree = state.subagent_host orelse return null;
    const advertised_dynamic_tool_names = try alloc.alloc([]const u8, agent_config.initial_dynamic_tools.len);
    defer alloc.free(advertised_dynamic_tool_names);
    for (agent_config.initial_dynamic_tools, advertised_dynamic_tool_names) |tool, *name| {
        name.* = tool.name;
    }
    while (true) {
        switch (tree.awaitMailOrQuiet(&state.worker, &session.cancel_flag)) {
            .quiet, .stopped => return null,
            .mail => {},
            .approvals_unanswered => {
                const history = try session.session_rt.snapshotHistory(alloc);
                defer types.freeHistoryTurnSlice(alloc, history);
                const root_user_intent_context = try auto_classifier_context.forTurn(alloc, null, history);
                defer alloc.free(root_user_intent_context);
                var check = AcpUnansweredApprovalCheck{
                    .ctx = ctx,
                    .root_user_intent_context = root_user_intent_context,
                    .advertised_dynamic_tool_names = advertised_dynamic_tool_names,
                };
                const resolved = tree.askUnansweredApprovals(&session.cancel_flag, .{
                    .context = &check,
                    .check_fn = AcpUnansweredApprovalCheck.check,
                });
                if (resolved == 0) {
                    debug_trace.eventf("mailbox", "approvals_prompt_empty", .{}, "reason=nothing_answered", .{});
                    if (session.cancel_flag.load(.seq_cst)) return null;
                    _ = state.worker.waitForPostOrNudgeTimeout(@TypeOf(tree.*).cancel_poll);
                }
                continue;
            },
        }
        const next = state.worker.takeQueuedPrompt(std.heap.c_allocator) orelse continue;
        defer worker_runtime.freeQueuedPrompt(std.heap.c_allocator, next);
        var answered = server.takeReportCall(state);
        defer if (answered) |*call| call.deinit(std.heap.c_allocator);
        const call_id = if (answered) |call| call.call_id else "";
        if (answered) |call| if (call.call_id.len > 0) {
            ctx.sendReportUpdate(call.call_id, next.prompt) catch |err| {
                debug_trace.logf("acp", "report update not sent call_id={s} err={s}", .{ call.call_id, @errorName(err) });
            };
            if (ctx.observer) |observer| if (call.outcome) |outcome| observer.emit(.{ .delegation = .{
                .call_id = call.call_id,
                .child_id = call.child_id,
                .work_id = call.work_id,
                .phase = switch (outcome) {
                    .completed => .completed,
                    .cancelled => .cancelled,
                    .failed, .interrupted, .lost => .failed,
                },
            } });
        };
        if (session.journal) |*journal| {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            journal.startTurn();
            journal.nameNextTurn(null);
        }
        if (session.sink.keeps(.turns)) {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            try session.sink.openTurn();
        }
        const history = try session.session_rt.snapshotHistory(alloc);
        defer types.freeHistoryTurnSlice(alloc, history);
        const image_catalog = try session.session_rt.snapshotImageCatalog(alloc, &.{});
        defer types.freeImageAttachmentSlice(alloc, image_catalog);
        var sign_in = try TurnSignIn.capture(alloc, state, session);
        defer sign_in.deinit(alloc);
        const report_grants = try copySessionGrants(alloc, state, session);
        defer types.freePermissionGrantSlice(alloc, report_grants);
        var job = base;
        sign_in.apply(&job);
        job.grants = report_grants;
        job.turn_id = 0;
        job.prompt = next.prompt;
        job.author = next.author;
        job.delivery = .continuation;
        job.images = &.{};
        job.authorized_image_catalog = image_catalog;
        job.attached_files = .{};
        job.history = history;
        job.unversioned_history_count = session.session_rt.unversionedHistoryEnd();
        job.resumed = .{};
        debug_trace.eventf("mailbox", "acp_next_turn", .{}, "author={s} call_id={s}", .{ @tagName(next.author), call_id });
        const report_turn = agent_runtime.processAgentPrompt(&session.session_rt.agent, deps, null, .{
            .view = state.lifecycle_view,
            .scope = .{
                .kind = .acp,
                .workspace_root = session.workspace_root,
                .session_id = session.session_id,
            },
            .outcome_allocator = alloc,
            .user_hooks = state.hooksRuntime(),
            .trust_required = true,
            .libfx = state.cfg.minimalKernel(),
        }, agent_config, job);
        usage_total.add(session.session_rt.agent.turn_usage);
        report_turn catch |err| {
            if (yieldedTurnStop(err)) |stop| return stop;
            endJournalTurn(alloc, state.alloc, session) catch |end_err| {
                debug_trace.logf("session", "event=libfx_journal_turn_end_failed err={s} turn_err={s}", .{ @errorName(end_err), @errorName(err) });
            };
            if (err == error.NonInteractivePermissionRequired) {
                ctx.applyRefusalStopReason();
                dropRefusedV2Turn(state, session, ctx.stop_reason);
                return null;
            }
            if (refusesAfterContentFilter(err, ctx.content_filter_blocked, state.cfg.minimalKernel())) {
                ctx.refuseAfterContentFilter();
                dropRefusedV2Turn(state, session, ctx.stop_reason);
                return null;
            }
            if (err == error.Cancelled and session.cancel_flag.load(.seq_cst)) return null;
            dropFailedV2Turn(state, session, err);
            return try promptExecutionFailure(err);
        };
        dropRefusedV2Turn(state, session, ctx.stop_reason);
        try endJournalTurn(alloc, state.alloc, session);
    }
}

fn dropRefusedV2Turn(state: *server.ServerState, session: *server.ActiveSessionState, stop_reason: acp_types.StopReason) void {
    if (stop_reason != .refused or state.cfg.minimalKernel()) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.dropOpenTurn("dropped_failure") catch |err| debug_trace.logf("session", "event=acp_refused_turn_drop_failed err={s}", .{@errorName(err)});
}

fn dropsFailedV2Turn(minimal_kernel: bool, err: anyerror) bool {
    return !minimal_kernel and !agent_runtime.sessionWriteFailure(err);
}

fn dropFailedV2Turn(state: *server.ServerState, session: *server.ActiveSessionState, err: anyerror) void {
    if (!dropsFailedV2Turn(state.cfg.minimalKernel(), err)) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.dropOpenTurn("dropped_failure") catch |drop_err| debug_trace.logf("session", "event=acp_failed_turn_drop_failed err={s}", .{@errorName(drop_err)});
}

fn endJournalTurn(alloc: Allocator, session_alloc: Allocator, session: *server.ActiveSessionState) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    try handBackUnplacedSteersLocked(alloc, session_alloc, session, journal);
    if (journal.progress_open) {
        debug_trace.logf("session", "event=libfx_journal_turn_closed reason=ended_without_commit", .{});
        try journal.clearProgress(alloc, session.session_id);
    }
    try journal.endUnplaced(alloc, session_alloc, session.session_id);
    if (journal.takeCancelledProgress()) |checkpoint| {
        var unused = checkpoint;
        unused.deinit(session_alloc);
    }
}

fn commitCancelledJournalTurn(alloc: Allocator, session_alloc: Allocator, session: *server.ActiveSessionState, prompt_input: *ParsedPromptInput) !void {
    var cancelled = cancelled: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const journal = if (session.journal) |*value| value else return;
        var checkpoint = journal.takeCancelledProgress() orelse return;
        if (!journal.progress_open) {
            checkpoint.deinit(session_alloc);
            return;
        }
        break :cancelled checkpoint;
    };
    defer cancelled.deinit(session_alloc);
    try persistAcpHistoryTurn(alloc, session, cancelled.interruptedTurn(), prompt_input, session_alloc);
}

fn resumeRecord(saved: ?recovery_rules.Record, yielded: bool) ?recovery_rules.Record {
    const record = saved orelse return null;
    var probe: recovery_rules.State = .{};
    const plan = recovery_rules.step(&probe, .{ .start = .{ .resume_from = record, .continues = yielded } }, 0);
    if (plan.send != null) return record;
    debug_trace.logf("session", "event=acp_resume_record_dropped reason=asks_user need={s}", .{if (probe.need) |need| @tagName(need) else "none"});
    return null;
}

fn returnStoppedTurn(session_alloc: Allocator, session: *server.ActiveSessionState, taken: session_runtime.SessionRuntime.TakenTurn) void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    session.sink.endFailedContinuation();
    session.session_rt.restoreTakenTurn(session_alloc, taken) catch |err| {
        debug_trace.logf("session", "event=acp_resume_turn_dropped reason=history_append_failed err={s}", .{@errorName(err)});
        types.freeHistoryTurn(session_alloc, taken.turn);
        return;
    };
    debug_trace.logf("session", "event=acp_resume_turn_returned reason=continued_turn_not_in_history", .{});
}

fn sessionChildCapability(session: *server.ActiveSessionState) ?*session_child_store.SessionChildCapability {
    return session.sink.childCapability() catch null;
}

var test_commit_failures = std.atomic.Value(u32).init(0);

fn testCommitFails() bool {
    if (comptime !server.has_v2_session_store or @import("build_options").libfx) return false;
    const raw = io_mod.getenv("FX_TEST_ACP_COMMIT_FAIL") orelse return false;
    const limit = std.fmt.parseInt(u32, raw, 10) catch return false;
    return test_commit_failures.fetchAdd(1, .seq_cst) < limit;
}

fn persistAcpHistoryTurn(
    alloc: Allocator,
    session: *server.ActiveSessionState,
    turn: HistoryTurn,
    current_prompt_input: ?*ParsedPromptInput,
    hand_back_alloc: ?Allocator,
) !void {
    if (comptime turn_capture.supported) {
        if (workspaceCaptureContext(session)) |context| _ = session.turn_capture.end(context, &session.session_write_mutex);
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    var prepared = try session.session_rt.prepareHistoryEntry(alloc, turn);
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurn(alloc, prepared);
    if (session.journal) |*journal| {
        if (hand_back_alloc) |backing| try handBackUnplacedSteersLocked(alloc, backing, session, journal);
        try journal.append(alloc, session.session_id, .{ .turn_committed = prepared });
    }
    if (comptime host_target.is_wasm) {
        session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
        prepared_owned = false;
        if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
        try keepImageWindow(alloc, session);
        if (session.wasm_state != null) try sessions.commitWasmSessionLocked(alloc, session);
        return;
    }
    if (session.sink.keeps(.turns)) {
        if (testCommitFails()) return error.NoSpaceLeft;
        try session.sink.prepareTurn(&prepared);
        const capture_token = session.turn_capture.token();
        const committed = if (capture_token) |token|
            session.sink.commitTurnWithCaptures(prepared, session.session_rt.languageSnapshot(), token)
        else
            session.sink.commitTurn(prepared, session.session_rt.languageSnapshot());
        committed catch |err| {
            if (session_adapter.writeMayHaveLanded(err)) if (current_prompt_input) |input| input.retainImageSnapshots();
            return err;
        };
        session.turn_capture.committed(capture_token);
        session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
        prepared_owned = false;
        if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
        return;
    }
    session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
    prepared_owned = false;
    if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
    try keepImageWindow(alloc, session);
}

fn keepImageWindow(alloc: Allocator, session: *server.ActiveSessionState) Allocator.Error!void {
    const journal = if (session.journal) |*value| value else return;
    try journal.dropOutsideWindow(alloc, alloc, session.session_rt.agent.history.items);
}

fn commitContextCompaction(
    raw_ctx: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return error.SessionPersistenceUnavailable;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const prepared = try session_runtime.prepareCompactedHistory(ctx.alloc, session.session_rt.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(session.session_rt.agent.history.items) });
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurnSlice(ctx.alloc, prepared);
    if (session.sink.keeps(.turns)) {
        session.sink.commitCompaction(summary, active_prefix != null, retained_from) catch |err| {
            if (session_adapter.writeMayHaveLanded(err) and active_prefix != null) {
                if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
            }
            return err;
        };
        if (active_prefix != null) {
            if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
        }
    }
    if (comptime host_target.is_wasm) {
        if (session.wasm_state) |*base| {
            var next = try base.dupe(ctx.alloc);
            var next_owned = true;
            defer if (next_owned) next.deinit(ctx.alloc);
            const history = try session_runtime.snapshotOwnedContextHistory(ctx.alloc, prepared, 0, 0);
            types.freeHistoryTurnSlice(ctx.alloc, next.history);
            next.history = history;
            const permission_state = try session.session_rt.snapshotPermissionState(ctx.alloc);
            next.permission_state.deinit(ctx.alloc);
            next.permission_state = permission_state;
            next.context_history_start = 0;
            next.conversation_language = session.session_rt.languageSnapshot();
            next.updated_at_ms = io_mod.milliTimestamp();
            const model = try ctx.alloc.dupe(u8, session.model);
            ctx.alloc.free(next.preferences.model);
            next.preferences.model = model;
            next.preferences.provider = session.provider;
            next.preferences.effort = session.effort;
            next.preferences.fast_mode = session.fast_mode;
            next.preferences.ultrafast_mode = session.ultrafast_mode;
            const revision = try @import("../core/session/js_host_session_store.zig").commit(ctx.alloc, next, session.wasm_revision);
            if (session.wasm_revision) |old| ctx.alloc.free(old);
            base.deinit(ctx.alloc);
            session.wasm_state = next;
            session.wasm_revision = revision;
            next_owned = false;
            if (active_prefix != null) {
                if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
            }
        }
    }
    if (session.journal) |*journal| try journal.append(ctx.alloc, session.session_id, .{ .history_replaced = prepared });
    session.session_rt.commitCompactedHistory(ctx.alloc, prepared);
    prepared_owned = false;
}

fn setJournalProgress(raw_ctx: *anyopaque, checkpoint: session_codec.RecoveryCheckpoint) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return error.SessionPersistenceUnavailable;
    var yields = false;
    const stop_requested = hostAskedToYield(session);
    const mark = mark: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
        const progress_mark = try journal.appendProgress(ctx.alloc, ctx.state.alloc, session.session_id, checkpoint, session.model);
        const kind: libfx_journal.QuiesceKind = if (!checkpoint.outstanding_reservation)
            .other
        else if (checkpoint.cause == .compaction_prepared)
            .compaction
        else
            .request;
        if (!journal.yieldsAt(io_mod.milliTimestamp(), kind, stop_requested)) break :mark progress_mark;
        yields = true;
        break :mark libfx_journal.Unstored.later(progress_mark, try journal.appendBarrier(ctx.alloc, session.session_id, .turn_yielded));
    };
    if (mark) |unstored| storeJournal(ctx.state, ctx.alloc, session.session_id, unstored) catch |err| {
        if (err == error.Cancelled) try keepCancelledProgress(ctx.state.alloc, session, checkpoint);
        return err;
    };
    if (!yields) return;
    {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
        try journal.keepYielded(ctx.state.alloc, checkpoint);
    }
    debug_trace.logf("session", "event=libfx_journal_turn_yielded session={s} requested={s}", .{ session.session_id, if (stop_requested) "host" else "deadline" });
    return error.TurnYielded;
}

fn hostAskedToYield(session: *const server.ActiveSessionState) bool {
    if (comptime host_target.is_wasm) return js_host_steering.yieldRequested();
    return session.yield_requested.load(.seq_cst);
}

fn keepCancelledProgress(session_alloc: Allocator, session: *server.ActiveSessionState, checkpoint: session_codec.RecoveryCheckpoint) !void {
    var owned = try checkpoint.dupe(session_alloc);
    errdefer owned.deinit(session_alloc);
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
    if (journal.cancelled_progress) |*old| old.deinit(session_alloc);
    journal.cancelled_progress = owned;
}

fn clearJournalProgress(raw_ctx: *anyopaque) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*value| value else return error.SessionPersistenceUnavailable;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return error.SessionPersistenceUnavailable;
    try handBackUnplacedSteersLocked(ctx.alloc, ctx.state.alloc, session, journal);
    try journal.clearProgress(ctx.alloc, session.session_id);
}

fn retainAcpGrant(raw_ctx: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.state.subagent_authority_mutex.unlock(io_mod.getIo());
    const session = if (ctx.state.active_session) |*active| active else return;
    try session.retainGrant(ctx.alloc, tool_name, target_path, shell_epoch);
}

fn pushEvent(raw_ctx: *anyopaque, event: worker_runtime.WorkerEvent) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    switch (event) {
        .clear_route_recovery_status => try ctx.clearModelRecoveryStatus(),
        .turn_phase_update => |update| if (ctx.state.cfg.minimalKernel()) {
            server.noteSteeringPhase(ctx.state, update.step_id, switch (update.phase) {
                .thinking, .generating => .reply,
                .running, .waiting_for_subagent => .tools,
            });
        },
        else => {},
    }
    worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
}

fn pushRouteRecoveryStatus(
    raw_ctx: *anyopaque,
    status: types.RouteRecoveryStatus,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (status.kind == .content_filter) ctx.content_filter_blocked = true;
    try ctx.sendModelRecoveryStatus(status);
}

fn pushText(raw_ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const text, const message_id = switch (emission) {
        .assistant_started => {
            ctx.message_kind = null;
            return;
        },
        .assistant_source => |text| .{ text, ctx.assistantMessageId() },
        .assistant_rendered => return,
        .assistant_restarted, .operational, .turn_failure, .saved_reply => |text| .{ text, ctx.operationalMessageId() },
    };
    if (text.len == 0) return;
    const notice = switch (emission) {
        .assistant_restarted, .operational => true,
        else => false,
    };
    if (notice and ctx.state.client_notices) return ctx.sendNotice(.info, text) catch |err| {
        debug_trace.logf("acp", "dropped {s} notice for ACP: bytes={d}: {s}", .{ @tagName(emission), text.len, @errorName(err) });
    };
    const sent = if (notice) ctx.sendNoticeAsText(message_id, text) else ctx.sendAgentText(message_id, text);
    sent catch |err| {
        debug_trace.logf("acp", "dropped {s} text for ACP: bytes={d}: {s}", .{ @tagName(emission), text.len, @errorName(err) });
    };
}

fn pushReasoningDelta(raw_ctx: *anyopaque, delta: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const text = acp_types.ChunkText.of(delta) orelse return;
    var update: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer update.deinit();
    try acp_types.writeAgentThoughtChunk(&update.writer, text);
    try ctx.sendUpdate(update.written());
}

fn pushToolLifecycle(raw_ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    switch (event) {
        .provisional => |provisional| {
            if (ctx.state.cfg.minimalKernel()) server.noteSteeringToolsPhase(ctx.state);
            const tool_name = provisional.tool_name orelse return;
            if (!tool_presentation.isProviderSearchAlias(tool_name)) return;
            var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer arena_state.deinit();
            _ = try ctx.sendToolCallPending(arena_state.allocator(), .{
                .id = provisional.id.call_id,
                .name = tool_name,
                .arguments_json = "{}",
                .provenance = .provider_executed,
            });
        },
        .authoritative_started => |started| {
            if (ctx.state.cfg.minimalKernel()) server.noteSteeringTool(ctx.state, started.id.call_id, true);
            var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer arena_state.deinit();
            _ = try ctx.sendToolCallPending(arena_state.allocator(), .{
                .id = started.id.call_id,
                .name = started.tool_name,
                .arguments_json = started.arguments_json orelse "{}",
                .resolved_display_target = started.resolved_display_target,
            });
        },
        .terminal => |terminal| {
            if (ctx.state.cfg.minimalKernel()) server.noteSteeringTool(ctx.state, terminal.id.call_id, false);
            try ctx.sendProviderTerminal(terminal.id.call_id, terminal.outcome, terminal.result);
        },
        .progress, .turn_finished => {},
    }
}

fn pushSystemNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const message_id = ctx.operationalMessageId();
    if (ctx.state.client_notices) return ctx.sendNotice(.warning, text) catch |err| {
        debug_trace.logf("acp", "dropped system notice for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
    };
    ctx.sendNoticeAsText(message_id, text) catch |err| {
        debug_trace.logf("acp", "dropped system notice for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
    };
}

fn pushTurnFailureNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.sendAgentText(ctx.operationalMessageId(), text) catch |err| {
        debug_trace.logf("acp", "dropped turn failure text for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
    };
}

fn hookNoticeSeverity(tone: agent_runtime.HookNoticeTone) []const u8 {
    return switch (tone) {
        .neutral => "info",
        .warning => "warning",
    };
}

fn pushHookNotice(raw_ctx: *anyopaque, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
    if (comptime host_target.is_wasm) return;
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (!ctx.state.client_notices) return pushSystemNotice(raw_ctx, text);
    ctx.sendHookNotice(tone, text) catch |err| {
        debug_trace.logf("hooks", "dropped hook notice for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
    };
}

pub fn sendSettingsHookNotices(
    state: *server.ServerState,
    alloc: Allocator,
    session_id: []const u8,
    notices: []const agent_runtime.HookNotice,
) void {
    if (comptime host_target.is_wasm) return;
    if (notices.len == 0) return;
    if (!state.client_notices) {
        if (debug_trace.isScopeEnabled("hooks")) {
            for (notices) |notice| {
                debug_trace.logf("hooks", "kept hook notice off ACP: client has no notices: bytes={d}", .{notice.text.len});
            }
        }
        return;
    }
    var ctx: AcpContext = .{ .alloc = alloc, .state = state, .session_id = session_id };
    for (notices) |notice| {
        pushHookNotice(&ctx, notice.tone, notice.text) catch |err| {
            debug_trace.logf("hooks", "dropped settings hook notice for ACP: bytes={d}: {s}", .{ notice.text.len, @errorName(err) });
        };
    }
}

pub fn sendStartupNotes(state: *server.ServerState, session_id: []const u8) void {
    if (comptime host_target.is_wasm) return;
    const notes = state.startup_notes.items;
    if (notes.len == 0) return;
    defer state.clearStartupNotes();
    if (!state.client_notices) {
        debug_trace.logf("acp", "kept startup notes off ACP: client has no notices: count={d}", .{notes.len});
        return;
    }
    var ctx: AcpContext = .{ .alloc = state.alloc, .state = state, .session_id = session_id };
    for (notes) |note| {
        ctx.sendNotice(if (note.warning) .warning else .info, note.text) catch |err| {
            debug_trace.logf("acp", "dropped startup note for ACP: bytes={d}: {s}", .{ note.text.len, @errorName(err) });
        };
    }
}

pub fn sendStoreNotice(state: *server.ServerState, session_id: []const u8, text: []const u8, replays_history: bool) void {
    if (!state.client_notices and !replays_history) {
        debug_trace.logf("acp", "kept a store notice off ACP: client has no notices and the open replays no history: bytes={d}", .{text.len});
        return;
    }
    const safe = text_utils.dupeTerminalSafeText(state.alloc, text) catch {
        debug_trace.logf("acp", "dropped a store notice for ACP: bytes={d}: OutOfMemory", .{text.len});
        return;
    };
    defer state.alloc.free(safe);
    var ctx: AcpContext = .{ .alloc = state.alloc, .state = state, .session_id = session_id };
    const sent = if (state.client_notices) ctx.sendNotice(.info, safe) else sent: {
        var message_id: acp_types.MessageIdBuffer = undefined;
        break :sent ctx.sendNoticeAsText(acp_types.generateMessageId(&message_id), safe);
    };
    sent catch |err| debug_trace.logf("acp", "dropped a store notice for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
}

pub fn sendHeldStoreNotices(state: *server.ServerState, session_id: []const u8, replays_history: bool) void {
    defer state.clearStoreNotices();
    for (state.store_notices.items) |text| sendStoreNotice(state, session_id, text, replays_history);
}

fn pushSessionNotice(raw_ctx: *anyopaque, _: []const u8, text: []const u8) !void {
    return pushInfoNotice(raw_ctx, text);
}

fn pushContextNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.state.cfg.minimalKernel()) {
        debug_trace.logf("acp", "kept context notice off libfx: bytes={d}", .{text.len});
        return;
    }
    return pushInfoNotice(raw_ctx, text);
}

fn pushInfoNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else return;
    if (!try session.session_rt.claimContextNotice(ctx.alloc, text)) return;
    if (ctx.state.client_notices) return ctx.sendNotice(.info, text) catch |err| {
        debug_trace.logf("acp", "dropped info notice for ACP: bytes={d}: {s}", .{ text.len, @errorName(err) });
    };
    try pushSystemNotice(raw_ctx, text);
}

fn pushDiffBlock(raw_ctx: *anyopaque, payload: agent_runtime.DiffEntryPayload) !void {
    defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const message_id = ctx.operationalMessageId();
    if (payload.preview.len == 0) return;
    ctx.sendAgentText(message_id, payload.preview) catch |err| {
        debug_trace.logf("acp", "dropped diff preview for ACP: bytes={d}: {s}", .{ payload.preview.len, @errorName(err) });
    };
}

fn pushCommandOutputComplete(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const id = lifecycle_id orelse return;
    try ctx.finishCommandOutput(id.call_id);
}

fn pushHttpError(raw_ctx: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var buf: [1024]u8 = undefined;
    const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
    const owned_message = if (auth_failure) |failure|
        try failure.renderText(ctx.alloc)
    else
        null;
    defer if (owned_message) |message| ctx.alloc.free(message);
    const msg = owned_message orelse if (detail.len > 0)
        std.mem.print(&buf, "HTTP {d}: {s}", .{ @backingInt(status), detail }) catch "HTTP error"
    else
        std.mem.print(&buf, "HTTP {d}", .{@backingInt(status)}) catch "HTTP error";
    ctx.sendAgentText(ctx.operationalMessageId(), msg) catch {};
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn onCommandOutputChunk(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const id = lifecycle_id orelse return;
    try ctx.sendCommandOutput(id.call_id, stream, chunk);
}

fn onMcpProgress(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.sendToolCallProgressText(lifecycle_id.call_id, text) catch |err| {
        debug_trace.logf("mcp", "failed to publish ACP MCP progress err={s}", .{@errorName(err)});
    };
}

const AcpInputResponse = struct {
    key: []const u8,
    json: []u8,

    fn deinit(self: *AcpInputResponse, alloc: Allocator) void {
        alloc.free(self.json);
        self.* = undefined;
    }
};

fn tellAcpMcpDeclined(raw_ctx: *anyopaque, text: []const u8) void {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    const ctx = responder.acp;
    if (ctx.state.client_notices) return ctx.sendNotice(.info, text) catch |err| debug_trace.logf("mcp", "MCP declined-question notice not sent err={s}", .{@errorName(err)});
    pushSystemNotice(@ptrCast(ctx), text) catch |err| debug_trace.logf("mcp", "MCP declined-question notice not sent err={s}", .{@errorName(err)});
}

fn respondToAcpMcpInput(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
) anyerror![]const u8 {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    const requests = try mrtr.readRequests(
        alloc,
        required.requests,
        required.input_requests_json,
        origin.wire,
        .{},
    );
    defer {
        for (requests) |*request| request.deinit(alloc);
        alloc.free(requests);
    }
    if (requests.len == 0) return error.McpInputRequired;

    const responses = try alloc.alloc(AcpInputResponse, requests.len);
    var response_count: usize = 0;
    errdefer {
        for (responses[0..response_count]) |*response| response.deinit(alloc);
        alloc.free(responses);
    }

    var cancelled = false;
    for (requests) |request| {
        const response_json = if (cancelled)
            try alloc.dupe(u8, "{\"action\":\"cancel\"}")
        else response: {
            const input_request = switch (request.payload) {
                .elicitation_create => |value| value,
                else => return error.McpInputRequired,
            };
            if (!responder.acp.state.client_elicitation.supports(input_request.mode)) {
                return error.McpInputRequired;
            }
            const direct = try requestAcpElicitation(
                responder,
                alloc,
                origin,
                input_request,
            );
            if (std.mem.eql(u8, direct, "{\"action\":\"cancel\"}")) cancelled = true;
            break :response direct;
        };
        responses[response_count] = .{ .key = request.key, .json = response_json };
        response_count += 1;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('{');
    for (responses, 0..) |response, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll(response.key);
        try out.writer.writeByte(':');
        try out.writer.writeAll(response.json);
    }
    try out.writer.writeByte('}');
    const result = try out.toOwnedSlice();
    for (responses) |*response| response.deinit(alloc);
    alloc.free(responses);
    return result;
}

fn requestAcpElicitation(
    responder: *AcpElicitationResponderContext,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    input_request: mcp_elicitation.Request,
) ![]u8 {
    const state = responder.acp.state;
    const outbound_id = (try server.beginOutboundRequest(state, .elicitation)) orelse
        return error.McpInputRequired;
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(state, outbound_id);
        if (server.awaitOutboundResponse(state, outbound_id, .elicitation)) |owned| {
            var response = owned;
            response.deinit(state.alloc);
        }
    };

    var id_buffer: [48]u8 = undefined;
    const url_id = if (input_request.mode == .url)
        try std.mem.print(&id_buffer, "fx-{d}", .{outbound_id})
    else
        null;
    const legacy_source_id = if (origin.wire.isLegacy() and input_request.mode == .url)
        input_request.elicitation_id orelse return error.McpInputRequired
    else
        null;
    var legacy_url_retained = false;
    if (legacy_source_id) |source_id| {
        if (!try server.reserveLegacyUrl(
            state,
            origin,
            source_id,
            url_id.?,
            responder.acp.session_id,
            responder.tool_call_id,
        )) return error.McpInputRequired;
    }
    defer if (legacy_source_id != null and !legacy_url_retained) {
        server.removeLegacyUrl(state, url_id.?);
    };
    const display_message = try formatAcpElicitationMessage(alloc, origin, input_request);
    defer alloc.free(display_message);
    const params = try mcp_elicitation.projectToAcpCreateParams(
        alloc,
        input_request,
        .{ .session = .{
            .session_id = responder.acp.session_id,
            .tool_call_id = responder.tool_call_id,
        } },
        url_id,
        display_message,
        .{},
    );
    defer alloc.free(params);
    const wait = if (responder.acp.observer) |observer| observer.beginWait(.{
        .kind = if (input_request.mode == .url) .mcp_url else .mcp_form,
        .call_id = responder.tool_call_id,
        .external_id = outbound_id,
        .prompt = display_message,
        .schema_json = input_request.requested_schema_json,
        .server_name = waitServerName(origin),
    }) else null;
    var wait_finished = false;
    var wait_outcome: observation.WaitOutcome = .failed;
    var wait_error: ?[]const u8 = null;
    defer if (!wait_finished) if (wait) |value| value.end(if (responder.operation_cancel_flag != null and responder.operation_cancel_flag.?.load(.seq_cst)) .cancelled else wait_outcome, &.{}, wait_error);
    try state.writer.writeRequest(
        alloc,
        .{ .integer = @intCast(outbound_id) },
        "elicitation/create",
        params,
    );

    const maybe_response = awaitAcpElicitationResponse(
        state,
        outbound_id,
        origin,
        responder.operation_cancel_flag,
    ) catch |err| {
        wait_outcome = if (err == error.Cancelled) .cancelled else if (err == error.Timeout or err == error.McpOperationTimedOut) .timed_out else .failed;
        wait_error = @errorName(err);
        return err;
    };
    awaiting = false;
    var response = maybe_response orelse {
        const explicitly_cancelled = (origin.lifecycle_cancel_flag != null and origin.lifecycle_cancel_flag.?.load(.acquire)) or
            (responder.operation_cancel_flag != null and responder.operation_cancel_flag.?.load(.acquire));
        wait_outcome = if (!explicitly_cancelled and acpAwakeMillis() >= origin.deadline_ms) .timed_out else .cancelled;
        return error.Cancelled;
    };
    defer response.deinit(state.alloc);
    if (response.cancelled) {
        wait_outcome = .cancelled;
        return error.Cancelled;
    }
    if (response.error_json != null) return error.McpInputRequired;
    const response_json = response.result_json orelse return error.McpInputRequired;

    var projected_request = try mcp_elicitation.parseRequest(alloc, .acp, params, .{});
    defer projected_request.deinit(alloc);
    const canonical_response = try mcp_elicitation.canonicalResponse(
        alloc,
        projected_request,
        response_json,
        .{},
    );
    errdefer alloc.free(canonical_response);
    const action = try mcp_elicitation.validateResponse(
        alloc,
        projected_request,
        canonical_response,
        .{},
    );
    var transition_state: mcp_elicitation.RequestState = .pending;
    const server_live = serverLive(origin, responder.acp.mcpHost() != null);
    const transition = mcp_elicitation.decideTransition(
        transition_state,
        bindingForAcpInput(responder, origin, outbound_id),
        answerBindingForAcpInput(responder, origin, null, outbound_id),
        acpAwakeMillis(),
        server_live,
    );
    switch (transition) {
        .consume => transition_state = .consumed,
        .reject => return error.McpInputRequired,
    }
    std.debug.assert(transition_state == .consumed);

    if (input_request.mode == .url and action == .accept) {
        if (legacy_source_id != null) {
            const sink = server.legacyUrlCompletionSink(state);
            if (!server_live) return error.McpInputRequired;
            const accept_result = sink.settleAccept(sink.accept(sink.context, origin, url_id.?)) orelse return error.McpInputRequired;
            if (accept_result == .awaiting_completion) {
                const retained_acp_id = try state.alloc.dupe(u8, url_id.?);
                errdefer state.alloc.free(retained_acp_id);
                try responder.accepted_legacy_urls.append(state.alloc, .{
                    .acp_id = retained_acp_id,
                });
                legacy_url_retained = true;
            }
        } else {
            const retained_id = try state.alloc.dupe(u8, url_id.?);
            errdefer state.alloc.free(retained_id);
            try responder.accepted_url_ids.append(state.alloc, retained_id);
        }
    }
    if (wait) |value| value.end(if (action == .accept) .accepted else if (action == .cancel) .cancelled else .denied, if (input_request.mode == .form) &.{canonical_response} else &.{}, null);
    wait_finished = true;
    return canonical_response;
}

fn formatAcpElicitationMessage(
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    request: mcp_elicitation.Request,
) ![]u8 {
    if (origin.kind == .host) return alloc.print("fx asks: {s}", .{request.message});
    const server_name = origin.server_name;
    return switch (request.mode) {
        .form => alloc.print(
            "fx received a form request from MCP server {s}. {s}",
            .{ server_name, request.message },
        ),
        .url => alloc.print(
            "fx received a URL request from MCP server {s} for host {s}. {s}",
            .{ server_name, request.url_host orelse "unknown", request.message },
        ),
        .unknown => error.McpInputRequired,
    };
}

fn waitServerName(origin: tool_mcp_runtime.InputOrigin) ?[]const u8 {
    return if (origin.kind == .mcp_server) origin.server_name else null;
}

fn serverLive(origin: tool_mcp_runtime.InputOrigin, mcp_host_present: bool) bool {
    return origin.kind == .host or mcp_host_present;
}

fn acpInputScope(
    kind: tool_mcp_runtime.OriginKind,
    session_id: []const u8,
    tool_call_id: []const u8,
    request_id: u64,
) mcp_elicitation.Scope {
    if (kind == .host) return .{ .acp_request = .{ .integer = @intCast(request_id) } };
    return .{ .acp_session = .{ .session_id = session_id, .tool_call_id = tool_call_id } };
}

fn bindingForAcpInput(
    responder: *AcpElicitationResponderContext,
    origin: tool_mcp_runtime.InputOrigin,
    request_id: u64,
) mcp_elicitation.Binding {
    return .{
        .server_name = origin.server_name,
        .scope = acpInputScope(origin.kind, responder.acp.session_id, responder.tool_call_id, request_id),
        .runtime_generation = origin.runtime_generation,
        .connection_generation = origin.connection_generation,
        .client_generation = origin.client_generation,
        .catalog_generation = origin.catalog_generation,
        .request_generation = origin.request_generation,
        .auth_generation = origin.auth_generation,
        .deadline_ms = origin.deadline_ms,
    };
}

fn answerBindingForAcpInput(
    responder: *AcpElicitationResponderContext,
    origin: tool_mcp_runtime.InputOrigin,
    witness: ?tool_mcp_runtime.InputIdentityWitness,
    request_id: u64,
) mcp_elicitation.AnswerBinding {
    const current: tool_mcp_runtime.InputIdentityWitness = witness orelse .{
        .runtime_generation = origin.runtime_generation,
        .connection_generation = origin.connection_generation,
        .client_generation = origin.client_generation,
        .catalog_generation = origin.catalog_generation,
        .auth_generation = origin.auth_generation,
    };
    return .{
        .server_name = origin.server_name,
        .scope = acpInputScope(origin.kind, responder.acp.session_id, responder.tool_call_id, request_id),
        .runtime_generation = current.runtime_generation,
        .connection_generation = current.connection_generation,
        .client_generation = current.client_generation,
        .catalog_generation = current.catalog_generation,
        .request_generation = origin.request_generation,
        .auth_generation = current.auth_generation,
    };
}

const AcpElicitationWait = union(enum) {
    response: ?server.OutboundResponse,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

const AcpElicitationCondition = struct {
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
    operation_cancel_flag: ?*const std.atomic.Value(bool),

    pub fn cancelled(condition: AcpElicitationCondition) bool {
        const lifecycle = if (condition.lifecycle_cancel_flag) |flag| flag.load(.acquire) else false;
        const operation = if (condition.operation_cancel_flag) |flag| flag.load(.acquire) else false;
        return lifecycle or operation;
    }

    pub fn expired(condition: AcpElicitationCondition, _: std.Io) bool {
        return acpAwakeMillis() >= condition.deadline_ms;
    }
};

const AcpElicitationWatch = select_watch.Watch(AcpElicitationCondition);

fn awaitAcpElicitationResponse(
    state: *server.ServerState,
    id: u64,
    origin: tool_mcp_runtime.InputOrigin,
    operation_cancel_flag: ?*const std.atomic.Value(bool),
) !?server.OutboundResponse {
    var watch: AcpElicitationWatch = .{};
    var select_buffer: [2]AcpElicitationWait = undefined;
    var select: std.Io.Select(AcpElicitationWait) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.response, server.awaitOutboundResponse, .{ state, id, server.OutboundKind.elicitation });
    select.concurrent(.watch, AcpElicitationWatch.run, .{ &watch, select.io, AcpElicitationCondition{
        .deadline_ms = origin.deadline_ms,
        .lifecycle_cancel_flag = origin.lifecycle_cancel_flag,
        .operation_cancel_flag = operation_cancel_flag,
    } }) catch |err| {
        server.cancelOutboundRequest(state, id);
        server.takeCancelledResponse(state, &select);
        return err;
    };
    const event = select.await() catch |err| {
        watch.stop(select.io);
        server.cancelOutboundRequest(state, id);
        while (select.cancel()) |item| switch (item) {
            .response => |maybe_response| if (maybe_response) |owned| {
                var response = owned;
                response.deinit(state.alloc);
            },
            .watch => {},
        };
        return err;
    };
    return switch (event) {
        .response => |response| result: {
            watch.finish(&select);
            break :result response;
        },
        .watch => result: {
            server.cancelOutboundRequest(state, id);
            server.takeCancelledResponse(state, &select);
            break :result null;
        },
    };
}

fn acpAwakeMillis() i64 {
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
        std.math.minInt(i64)
    else
        std.math.maxInt(i64);
}

fn finishAcpUrlElicitations(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    _: tool_mcp_runtime.InputOrigin,
    outcome: tool_mcp_runtime.ContinuationTerminal,
) void {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    for (responder.accepted_url_ids.items) |id| {
        if (outcome == .completed) {
            var params: std.Io.Writer.Allocating = .init(alloc);
            defer params.deinit();
            params.writer.writeAll("{\"elicitationId\":") catch continue;
            text_utils.writeJsonCompact(id, &params.writer) catch continue;
            params.writer.writeByte('}') catch continue;
            responder.acp.state.writer.writeNotification(
                alloc,
                "elicitation/complete",
                params.writer.buffered(),
            ) catch {};
        }
        responder.acp.state.alloc.free(id);
    }
    responder.accepted_url_ids.clearRetainingCapacity();
    for (responder.accepted_legacy_urls.items) |*accepted| {
        if (outcome != .completed) {
            server.removeLegacyUrl(responder.acp.state, accepted.acp_id);
        }
        accepted.deinit(responder.acp.state.alloc);
    }
    responder.accepted_legacy_urls.clearRetainingCapacity();
}

pub const mapToolKind = tool_call_presentation.mapToolKind;

const acpToolName = tool_call_presentation.acpToolName;

const describeToolTitle = tool_call_presentation.describeToolTitle;

fn providerTerminalStatus(outcome: types.ToolOutcomeKind) ?acp_types.ToolCallStatus {
    return switch (outcome) {
        .completed => .completed,
        .denied, .cancelled, .failed => .failed,
        .deferred => null,
    };
}

const TestAttachmentStore = struct {
    id: host_attachments.Id,
    bytes: ?[]const u8,
    too_large: bool = false,
    taken: usize = 0,

    fn store(self: *TestAttachmentStore) host_attachments.Store {
        return .{ .context = self, .take_fn = take, .put_fn = put };
    }

    fn take(
        raw: ?*anyopaque,
        alloc: Allocator,
        id: host_attachments.Id,
        max_bytes: usize,
    ) host_attachments.TakeError![]u8 {
        const self: *TestAttachmentStore = @ptrCast(@alignCast(raw.?));
        if (id != self.id) return error.AttachmentUnavailable;
        const bytes = self.bytes orelse return error.AttachmentUnavailable;
        self.bytes = null;
        self.taken += 1;
        if (self.too_large or bytes.len > max_bytes) return error.AttachmentTooLarge;
        return alloc.dupe(u8, bytes);
    }

    fn put(_: ?*anyopaque, _: []const u8) host_attachments.PutError!host_attachments.Id {
        return error.AttachmentStoreFull;
    }
};

const ProgressCapture = struct {
    alloc: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *ProgressCapture = @ptrCast(@alignCast(raw.?));
        try self.out.appendSlice(self.alloc, bytes);
    }

    fn progressText(self: *const ProgressCapture, call_id: []const u8) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(self.alloc);
        var finished = false;
        var frames = std.mem.splitScalar(u8, self.out.items, '\n');
        while (frames.next()) |frame| {
            if (frame.len == 0) continue;
            try std.testing.expect(std.unicode.utf8ValidateSlice(frame));
            const parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, frame, .{});
            defer parsed.deinit();
            const update = parsed.value.object.get("params").?.object.get("update").?.object;
            if (!std.mem.eql(u8, update.get("toolCallId").?.string, call_id)) continue;
            try std.testing.expect(!finished);
            if (update.get("status")) |status| {
                try std.testing.expect(!finished);
                if (!std.mem.eql(u8, status.string, "in_progress")) {
                    finished = true;
                    continue;
                }
            }
            for (update.get("content").?.array.items) |item| {
                try text.appendSlice(self.alloc, item.object.get("content").?.object.get("text").?.string);
            }
        }
        try std.testing.expect(finished);
        return text.toOwnedSlice(self.alloc);
    }
};

const HookNoticeCapture = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *HookNoticeCapture = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(std.testing.allocator, frame);
    }
};

const AgentTextCapture = struct {
    text: std.ArrayList(u8) = .empty,
    notices: usize = 0,
    empty_chunks: usize = 0,

    fn write(raw: ?*anyopaque, frame: []const u8) anyerror!void {
        const self: *AgentTextCapture = @ptrCast(@alignCast(raw.?));
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
        defer parsed.deinit();
        const update = parsed.value.object.get("params").?.object.get("update").?.object;
        const kind = update.get("sessionUpdate").?.string;
        if (std.mem.eql(u8, kind, "notice")) self.notices += 1;
        if (!std.mem.eql(u8, kind, "agent_message_chunk")) return;
        const text = update.get("content").?.object.get("text").?.string;
        if (text.len == 0) self.empty_chunks += 1;
        try self.text.appendSlice(std.testing.allocator, text);
    }
};

const AcpContextRegistryFixture = struct {
    var gather_calls: usize = 0;
    var gather_error: ?context_contract.ProviderError = null;
    var static_context: ?[]const u8 = null;
    var transient_calls: usize = 0;
    var transient_permission_mode: ?PermissionMode = null;

    fn reset() void {
        gather_calls = 0;
        gather_error = null;
        static_context = null;
        transient_calls = 0;
        transient_permission_mode = null;
    }

    fn gather(alloc: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
        gather_calls += 1;
        if (gather_error) |err| return err;
        return .{ .content = try alloc.print("ACP registry context {d}", .{gather_calls}) };
    }

    fn appendStatic(input: context_contract.StaticContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
        static_context = input.project_context;
        try messages.append(alloc, .{ .role = .system, .content = input.project_context });
    }

    fn appendTransient(input: context_contract.TransientContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
        transient_calls += 1;
        transient_permission_mode = input.permission_mode;
        try messages.append(alloc, .{ .role = .system, .content = "ACP registry transient" });
    }
};

const test_acp_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.acp_context",
    .gather_project_context_fn = AcpContextRegistryFixture.gather,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = AcpContextRegistryFixture.appendStatic,
    .append_transient_fn = AcpContextRegistryFixture.appendTransient,
} };

const test_acp_modes = [_]mode_registry.ModeSpec{
    .{ .id = "normal", .name = "Normal" },
    .{
        .id = "plan",
        .name = "Plan",
        .permission_mode = .ask,
        .tool_policy = .read_only,
        .tool_policy_denial_message = "Plan mode only allows read-only workspace inspection tools.",
    },
};

const test_acp_mode_registry = mode_registry.Registry{
    .default_mode_id = "normal",
    .modes = test_acp_modes[0..],
};

fn testModelPromptOverlay(model: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, model, "test-model")) "ACP test model overlay" else null;
}

pub fn testServerConfig() server.Config {
    return .{
        .default_model = "test-model",
        .default_agent_step_limit = 4,
        .gateway_retry_count = 0,
        .gateway_chat_url = "http://127.0.0.1",
        .gateway_models_path = "/models",
        .gateway_provider = test_builtin_gateway.provider,
        .provider_set = provider_set.gateway_only(test_builtin_gateway.provider_bundle),
        .secret_store = host.unavailable_secret_store,
        .prompt_policy = .{
            .system_prompt = "test",
            .model_prompt_overlay_fn = testModelPromptOverlay,
        },
        .ignored_list_entries = &.{},
        .max_list_entries = 32,
        .max_read_file_bytes = 1024 * 1024,
        .max_read_file_lines = 1000,
        .max_read_file_line_len = 4096,
        .max_command_output_bytes = 1024 * 1024,
        .max_tool_result_bytes = 1024 * 1024,
        .max_history_turns = 8,
        .context_registry = test_acp_context_registry,
        .mode_registry = test_acp_mode_registry,
    };
}

const SignInRace = struct {
    state: *server.ServerState,
    publishes: u32,
    rounds: u32,
    publisher_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    published: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    captures: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    torn: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn publish(state: *server.ServerState, number: u32) !void {
        const alloc = state.alloc;
        var credential: credentials.Credential = .{
            .token = try alloc.print("key-{d}", .{number}),
            .source = .ai_gateway_api_key,
        };
        defer credential.deinit(alloc);
        credential.account_id = try alloc.print("account-{d}", .{number});
        credential.team_id = try alloc.print("team-{d}", .{number});
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        server.adoptServerCredential(state, &credential);
    }

    fn runPublisher(self: *SignInRace) void {
        defer self.publisher_done.store(true, .release);
        var number: u32 = 1;
        while (number <= self.publishes) : (number += 1) {
            publish(self.state, number) catch return;
            _ = self.published.fetchAdd(1, .release);
        }
    }

    fn runCapturer(self: *SignInRace) void {
        const alloc = std.testing.allocator;
        while (self.published.load(.acquire) == 0 and
            !self.publisher_done.load(.acquire)) std.atomic.spinLoopHint();
        for (0..self.rounds) |_| {
            var sign_in = TurnSignIn.capture(alloc, self.state, &self.state.active_session.?) catch {
                _ = self.torn.fetchAdd(1, .monotonic);
                continue;
            };
            defer sign_in.deinit(alloc);
            if (!isOneCredential(sign_in)) _ = self.torn.fetchAdd(1, .monotonic);
            _ = self.captures.fetchAdd(1, .monotonic);
        }
    }

    fn isOneCredential(sign_in: TurnSignIn) bool {
        if (!std.mem.startsWith(u8, sign_in.api_key, "key-")) return false;
        const number = sign_in.api_key["key-".len..];
        const account = sign_in.account_id orelse return false;
        const team = sign_in.gateway_team orelse return false;
        return std.mem.startsWith(u8, account, "account-") and
            std.mem.eql(u8, account["account-".len..], number) and
            std.mem.startsWith(u8, team, "team-") and
            std.mem.eql(u8, team["team-".len..], number);
    }
};
