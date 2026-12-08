const std = @import("std");
const text_utils = @import("text_utils.zig");
const durable_model = @import("durable_model.zig");
const recovery = @import("../recovery/recovery.zig");
const quiet_notice = @import("../execution/quiet_notice.zig");
const json_decode = @import("json_decode.zig");
const json_depth = @import("json_depth.zig");
const tls_roots = @import("tls_roots.zig");

pub const Layout = struct {
    rows: u16,
    cols: u16,
    content_bottom: u16,
    divider_top_row: u16,
    input_row: u16,
    divider_bottom_row: u16,
    hint_row: u16,
};

pub const Metrics = struct {
    ansi_bytes: usize = 0,
    full_redraws: usize = 0,
    debounced_resizes: usize = 0,
    footer_line_updates: usize = 0,
    stream_chunks: usize = 0,
};

pub const NoticeTone = enum {
    information,
    success,
    warning,
    @"error",
    cancelled,
    neutral,
};

pub const NoticeVisibility = enum {
    compact_and_full,
    full_only,
};

pub const SemanticNotice = struct {
    topic: []const u8,
    tone: NoticeTone,
    body: []const u8,
    visibility: NoticeVisibility = .compact_and_full,
    detail: []const u8 = "",
    detail_visibility: NoticeVisibility = .compact_and_full,
    at_ms: ?i64 = null,
    of_stopped_turn: bool = false,
};

pub fn noticeGlyph(tone: NoticeTone) []const u8 {
    return switch (tone) {
        .information => "i",
        .success => "✓",
        .warning => "⚠",
        .@"error" => "✗",
        .cancelled => "⊘",
        .neutral => "*",
    };
}

pub fn dupeSemanticNotice(alloc: std.mem.Allocator, notice: SemanticNotice) std.mem.Allocator.Error!SemanticNotice {
    const topic = try alloc.dupe(u8, notice.topic);
    errdefer alloc.free(topic);
    const body = try alloc.dupe(u8, notice.body);
    errdefer alloc.free(body);
    return .{
        .topic = topic,
        .tone = notice.tone,
        .body = body,
        .visibility = notice.visibility,
        .detail = try alloc.dupe(u8, notice.detail),
        .detail_visibility = notice.detail_visibility,
        .at_ms = notice.at_ms,
        .of_stopped_turn = notice.of_stopped_turn,
    };
}

pub fn freeSemanticNotice(alloc: std.mem.Allocator, notice: SemanticNotice) void {
    alloc.free(notice.topic);
    alloc.free(notice.body);
    alloc.free(notice.detail);
}

pub fn renderContextNoticeBody(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();

    var lines = std.mem.splitScalar(u8, text, '\n');
    var needs_separator = false;
    while (lines.next()) |line| {
        if (needs_separator) try body.writer.writeByte('\n');
        needs_separator = true;
        if (std.mem.eql(u8, line, "[context]")) continue;
        const legacy_prefix = "[context] ";
        try body.writer.writeAll(if (std.mem.startsWith(u8, line, legacy_prefix)) line[legacy_prefix.len..] else line);
    }
    return body.toOwnedSlice();
}

pub const CredentialSource = enum {
    vercel_oidc_token,
    ai_gateway_api_key,
    fx_login,
    stored_key,
    chatgpt_subscription,
    grok_subscription,
    gemini_api_key,
    google_subscription,
    host_managed,
    configured,
};

pub const DirectCredentialLease = struct {
    secret_bytes: []const u8 = "",
    source: ?CredentialSource = null,
    account_id: ?[]const u8 = null,
    tenant_context: ?[]const u8 = null,
};

pub const CredentialLease = union(enum) {
    direct: DirectCredentialLease,
    host_managed,

    pub fn secret(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| if (direct.secret_bytes.len > 0) direct.secret_bytes else null,
            .host_managed => null,
        };
    }

    pub fn credentialSource(self: CredentialLease) ?CredentialSource {
        return switch (self) {
            .direct => |direct| direct.source,
            .host_managed => .host_managed,
        };
    }

    pub fn accountId(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| direct.account_id,
            .host_managed => null,
        };
    }

    pub fn tenant(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| direct.tenant_context,
            .host_managed => null,
        };
    }
};

pub fn parseCredentialSource(text: []const u8) ?CredentialSource {
    const source = parseRuntimeCredentialSource(text) orelse return null;
    return if (source == .host_managed or source == .configured) null else source;
}

pub fn parseRuntimeCredentialSource(text: []const u8) ?CredentialSource {
    return std.meta.stringToEnum(CredentialSource, text);
}

pub const TurnPresentationOutcome = enum {
    completed,
    interrupted,
    failed,
    paused,
};

pub const TurnFinished = struct {
    turn_id: u64,
    outcome: TurnPresentationOutcome,
    disposition: ?ProviderCompletionDisposition = null,
};

const output_limit_failure = "output_limit: the reply was cut off at its output-token limit";

pub fn turnFailureFor(finished: TurnFinished) ?ModelFailureDiagnostic {
    if (finished.outcome != .failed) return null;
    const disposition = finished.disposition orelse return null;
    return switch (disposition) {
        .length_limited => ModelFailureDiagnostic.init(output_limit_failure),
        else => null,
    };
}

pub const ToolLifecycleId = struct {
    turn_id: u64,
    call_id: []const u8,
};

pub const ToolPresentationGroupId = struct {
    turn_id: u64,
    anchor_step_id: u64,
};

pub const ToolOutcomeKind = enum {
    completed,
    denied,
    cancelled,
    failed,
    deferred,
};

pub const ToolOutcome = struct {
    kind: ToolOutcomeKind,
    summary: []const u8,
};

pub const McpToolName = struct {
    server: []const u8,
    tool: []const u8,
};

pub const CommandPlacement = enum {
    local,
    remote,
    isolated,

    pub fn runnerPhrase(self: CommandPlacement) ?[]const u8 {
        return switch (self) {
            .local => null,
            .remote => "on remote",
            .isolated => "on isolated",
        };
    }
};

pub const ToolLifecycleEvent = union(enum) {
    provisional: struct {
        id: ToolLifecycleId,
        presentation_group_id: ?ToolPresentationGroupId = null,
        tool_name: ?[]const u8,
        activity_kind: ToolActivityKind,
        arguments_json: ?[]const u8 = null,
        mcp_tool: ?McpToolName = null,
    },
    authoritative_started: struct {
        id: ToolLifecycleId,
        presentation_group_id: ?ToolPresentationGroupId = null,
        reconciles_provisional_call_id: ?[]const u8,
        tool_name: []const u8,
        activity_kind: ToolActivityKind,
        arguments_json: ?[]const u8 = null,
        own_arguments_json: ?[]const u8 = null,
        place_after_current_transcript: bool = false,
        resolved_display_target: ?[]const u8 = null,
        mcp_tool: ?McpToolName = null,
        command_placement: ?CommandPlacement = null,
    },
    progress: struct {
        id: ToolLifecycleId,
        text: []const u8,
    },
    terminal: struct {
        id: ToolLifecycleId,
        outcome: ToolOutcome,
        result: ?[]const u8 = null,
        result_memory: ?ToolResultMemory = null,
        command_artifact_handle: ?[]const u8 = null,
        check_found_command_ended: bool = false,
        resolved_path: ?[]const u8 = null,
    },
    turn_finished: TurnFinished,
};

pub const TurnPhase = enum {
    thinking,
    generating,
    running,
    waiting_for_subagent,
};

pub const TurnPhaseUpdate = struct {
    turn_id: u64,
    step_id: u64,
    phase: TurnPhase,
};

pub const StreamState = struct {
    active: bool = false,
    phase: TurnPhase = .thinking,
    phase_step_id: u64 = 0,
    chunks: usize = 0,
    read_count: usize = 0,
    list_count: usize = 0,
    write_count: usize = 0,
    edit_count: usize = 0,
    open_count: usize = 0,
    command_count: usize = 0,
    subagent_count: usize = 0,
    mcp_count: usize = 0,
    token_progress: TurnTokenProgress = .{},
    last_activity_kind: ?ToolActivityKind = null,
    turn_started_ms: i64 = 0,
    waiting_since_ms: i64 = 0,
};

pub const RouteRecoveryUnsafeReason = enum {
    assistant_output,
    tool_start,
};

pub const RouteRecoveryStatusTone = enum {
    live,
    warning,
    success,
    danger,
};

pub fn isRetryableServerStatus(code: u16) bool {
    return code >= 500 and code <= 599 and code != 501 and code != 505;
}

pub const ModelRecoveryCause = enum {
    network_interrupted,
    connectivity_lost,
    response_interrupted,
    provider_stream_timeout,
    provider_unavailable,
    rate_limited,
    authentication,
    request_limit_reached,
    compaction_prepared,
};

pub const ModelRecoveryAction = enum {
    retrying_request,
    continuing_response,
    regenerating_tool,
    continuing_after_tool,
    reconciling_tool,
    waiting_for_connectivity,
    checking_liveness,
    paused,
    delivering_response,
};

pub const ModelFailureDiagnostic = struct {
    pub const max_bytes: usize = 256;

    bytes: [max_bytes]u8 = @splat(0),
    len: u16 = 0,

    pub fn defaultTextForCause(cause: ModelRecoveryCause) []const u8 {
        return switch (cause) {
            .network_interrupted => "NetworkInterrupted",
            .connectivity_lost => "ConnectionUnavailable",
            .response_interrupted => "StreamInterrupted",
            .provider_stream_timeout => "gateway_stream_timeout",
            .provider_unavailable => "provider_error",
            .rate_limited => "HTTP 429",
            .authentication => "AuthenticationExpired",
            .request_limit_reached => "ProviderRequestLimitReached",
            .compaction_prepared => "CompactionPrepared",
        };
    }

    pub fn init(text: []const u8) ModelFailureDiagnostic {
        var diagnostic: ModelFailureDiagnostic = .{};
        if (text.len <= max_bytes) {
            @memcpy(diagnostic.bytes[0..text.len], text);
            diagnostic.len = @intCast(text.len);
            return diagnostic;
        }

        const marker = "...";
        const prefix = text_utils.utf8PrefixByBytes(text, max_bytes - marker.len);
        @memcpy(diagnostic.bytes[0..prefix.len], prefix);
        @memcpy(diagnostic.bytes[prefix.len .. prefix.len + marker.len], marker);
        diagnostic.len = @intCast(prefix.len + marker.len);
        return diagnostic;
    }

    pub fn view(self: *const ModelFailureDiagnostic) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn humanText(self: *const ModelFailureDiagnostic, buf: []u8) []const u8 {
        return plainErrorText(self.view(), buf);
    }
};

pub fn plainErrorText(raw: []const u8, buf: []u8) []const u8 {
    const pairs = .{
        .{ "ReadFailed", "connection dropped" },
        .{ "WriteFailed", "connection dropped" },
        .{ "EndOfStream", "connection closed" },
        .{ "HttpConnectionClosing", "connection closed" },
        .{ "ConnectionResetByPeer", "connection reset" },
        .{ "ConnectionRefused", "connection refused" },
        .{ "ConnectionTimedOut", "connection timed out" },
        .{ "ConnectionSetupTimedOut", "connection took too long to open" },
        .{ "TlsInitializationFailed", "couldn't make a secure connection" },
        .{ "CertificateBundleLoadFailure", tls_roots.load_failed_text },
        .{ "SslCertFileUnusable", tls_roots.unusable_file_text },
        .{ "ProxyAuthenticationRequired", "the proxy rejected its credentials (407); check the user and password in HTTPS_PROXY" },
        .{ "ProxyConnectFailed", "the proxy refused the connection" },
        .{ "Timeout", "timed out" },
        .{ "StreamStalled", "stream stalled" },
        .{ "UnknownHostName", "cannot resolve host" },
        .{ "NameServerFailure", "DNS lookup failed" },
        .{ "NetworkUnreachable", "network unreachable" },
        .{ "NetworkDown", "network is down" },
        .{ "HostUnreachable", "host unreachable" },
        .{ "NetworkInterrupted", "network interrupted" },
        .{ "StreamInterrupted", "stream interrupted" },
        .{ "InvalidGatewaySseEvent", "unreadable reply" },
        .{ "InvalidOpenAICodexSseEvent", "unreadable reply" },
        .{ "InvalidXaiGrokSseEvent", "unreadable reply" },
        .{ "MalformedGatewaySseEvent", "unreadable reply" },
        .{ "MalformedOpenAICodexSseEvent", "unreadable reply" },
        .{ "MalformedXaiGrokSseEvent", "unreadable reply" },
        .{ "MalformedChatCompletionsChunk", "unreadable reply" },
        .{ "InvalidResponsesEvent", "unreadable reply" },
        .{ "MalformedResponsesEvent", "unreadable reply" },
        .{ "MalformedMessagesEvent", "unreadable reply" },
        .{ "ResponsesEventTooLarge", "reply too large to read" },
        .{ "InvalidProviderFinishReason", "unreadable reply" },
        .{ "GatewaySseEventTooLarge", "reply too large to read" },
        .{ "OpenAICodexSseEventTooLarge", "reply too large to read" },
        .{ "XaiGrokSseEventTooLarge", "reply too large to read" },
        .{ "AccessDenied", "permission denied" },
        .{ "ReadOnlyFileSystem", "the disk is read-only" },
        .{ "NoSpaceLeft", "the disk is full" },
        .{ "FileTooBig", "a file-size limit was reached" },
        .{ "InputOutput", "a disk read or write failed" },
        .{ "SessionPersistenceUncertain", "compaction could not confirm saved context; reopen the session before retrying" },
        .{ "OutputWriteFailed", "couldn't write the output" },
        .{ "CompactionBlockedByHook", "a PreCompact hook stopped the summary this session needs" },
    };
    inline for (pairs) |pair| {
        if (std.mem.eql(u8, raw, pair[0])) return pair[1];
    }
    if (!isErrorName(raw)) return raw;
    var len: usize = 0;
    for (raw, 0..) |c, i| {
        const starts_word = i > 0 and std.ascii.isUpper(c) and
            (std.ascii.isLower(raw[i - 1]) or (i + 1 < raw.len and std.ascii.isLower(raw[i + 1])));
        if (starts_word) {
            if (len >= buf.len) break;
            buf[len] = ' ';
            len += 1;
        }
        if (len >= buf.len) break;
        buf[len] = std.ascii.toLower(c);
        len += 1;
    }
    return buf[0..len];
}

fn isErrorName(raw: []const u8) bool {
    if (raw.len == 0 or !std.ascii.isUpper(raw[0])) return false;
    var lower = false;
    for (raw) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
        lower = lower or std.ascii.isLower(c);
    }
    return lower;
}

pub const RouteRecoveryStatus = struct {
    pub const label_max_bytes: usize = 512;

    pub const Kind = enum {
        waiting,
        retrying,
        need_user,
        recovered,
        failed,
        terminal_provider_error,
        unsafe_assistant_output,
        unsafe_tool_start,
        content_filter,
    };

    kind: Kind,
    need: ?recovery.Status.Need = null,
    text: recovery.Text = .{},
    short: recovery.Text = .{},
    attempt: usize = 0,
    failure: ?recovery.Failure.Kind = null,
    cause: ?ModelRecoveryCause = null,
    diagnostic: ?ModelFailureDiagnostic = null,

    pub fn fromRecovery(status: recovery.Status, attempt: usize) ?RouteRecoveryStatus {
        const kind: Kind = switch (status.kind) {
            .clear => return null,
            .waiting => .waiting,
            .retrying => .retrying,
            .need_user => .need_user,
        };
        return .{
            .kind = kind,
            .need = status.need,
            .text = status.text,
            .short = status.short,
            .attempt = attempt,
        };
    }

    pub fn fromModule(self: RouteRecoveryStatus) bool {
        return switch (self.kind) {
            .waiting, .retrying, .need_user => true,
            .recovered,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => false,
        };
    }

    pub const Report = struct {
        state: ReportedState,
        attempt: usize,
        cause: ?recovery.Failure.Kind = null,
        need: ?recovery.Status.Need = null,
        message: ?[]const u8 = null,

        pub fn writeJson(self: Report, writer: *std.Io.Writer) !void {
            try writer.writeAll("{\"state\":");
            try text_utils.writeJsonCompact(@tagName(self.state), writer);
            try writer.print(",\"attempt\":{d}", .{self.attempt});
            if (self.cause) |cause| {
                try writer.writeAll(",\"cause\":");
                try text_utils.writeJsonCompact(@tagName(cause), writer);
            }
            if (self.need) |need| {
                try writer.writeAll(",\"need\":");
                try text_utils.writeJsonCompact(@tagName(need), writer);
            }
            if (self.message) |message| {
                try writer.writeAll(",\"message\":");
                try text_utils.writeJsonCompact(message, writer);
            }
            try writer.writeByte('}');
        }
    };

    pub fn report(self: RouteRecoveryStatus, buf: []u8) Report {
        const message = self.label(buf);
        return .{
            .state = self.reportedState(),
            .attempt = self.attempt,
            .cause = self.failure,
            .need = self.need,
            .message = if (message.len == 0) null else message,
        };
    }

    pub const ReportedState = enum {
        waiting,
        retrying,
        need_user,
        recovered,
        failed,
        interrupted,
    };

    fn reportedState(self: RouteRecoveryStatus) ReportedState {
        return switch (self.kind) {
            .waiting => .waiting,
            .retrying => .retrying,
            .need_user => .need_user,
            .recovered => .recovered,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => .failed,
        };
    }

    pub fn tone(self: RouteRecoveryStatus) RouteRecoveryStatusTone {
        return switch (self.kind) {
            .retrying => .live,
            .waiting, .need_user => .warning,
            .recovered => .success,
            .failed,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => .danger,
        };
    }

    pub fn label(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        if (self.text.len > 0) {
            const len = @min(self.text.len, buf.len);
            @memcpy(buf[0..len], self.text.bytes[0..len]);
            return buf[0..len];
        }
        return switch (self.kind) {
            .waiting, .retrying, .need_user, .recovered, .failed => "",
            .terminal_provider_error => self.terminalLabel(buf),
            .unsafe_assistant_output => self.fixedFailureLabel(
                buf,
                "Response interrupted",
                "partial output preserved",
            ),
            .unsafe_tool_start => self.fixedFailureLabel(
                buf,
                "Tool state needs review",
                "context preserved",
            ),
            .content_filter => self.fixedFailureLabel(buf, "blocked", "content filter"),
        };
    }

    fn fixedFailureLabel(
        self: RouteRecoveryStatus,
        buf: []u8,
        cause: []const u8,
        action: []const u8,
    ) []const u8 {
        if (self.diagnostic) |diagnostic| {
            var words: [ModelFailureDiagnostic.max_bytes]u8 = undefined;
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · {s}",
                .{ cause, diagnostic.humanText(&words), action },
            ) catch "⚠ Model response failed";
        }
        return std.mem.print(buf, "⚠ {s} · {s}", .{ cause, action }) catch "⚠ Model response failed";
    }

    fn causeDisplayName(cause: ModelRecoveryCause) []const u8 {
        return switch (cause) {
            .network_interrupted => "Network interrupted",
            .connectivity_lost => "Connection lost",
            .response_interrupted => "Response ended early",
            .provider_stream_timeout => "Gateway stream timed out",
            .provider_unavailable => "Provider unavailable",
            .rate_limited => "Rate limited",
            .authentication => "Authentication expired",
            .request_limit_reached => "Provider request limit reached",
            .compaction_prepared => "Saved compaction",
        };
    }

    fn terminalLabel(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        const name = if (self.cause) |cause| causeDisplayName(cause) else "Provider unavailable";
        const plural: []const u8 = if (self.attempt == 1) "" else "s";
        if (self.diagnostic) |diagnostic| {
            var words: [ModelFailureDiagnostic.max_bytes]u8 = undefined;
            return std.mem.print(
                buf,
                "⚠ {s} · {s} · stopped after {d} attempt{s}",
                .{ name, diagnostic.humanText(&words), self.attempt, plural },
            ) catch "⚠ Model response recovery ended";
        }
        return std.mem.print(
            buf,
            "⚠ {s} · stopped after {d} attempt{s}",
            .{ name, self.attempt, plural },
        ) catch "⚠ Model response recovery ended";
    }
};

pub fn testRecoveryText(comptime value: []const u8) recovery.Text {
    if (value.len > recovery.Text.capacity) {
        @compileError("recovery text is longer than recovery.Text.capacity: " ++ value);
    }
    var text: recovery.Text = .{};
    @memcpy(text.bytes[0..value.len], value);
    text.len = value.len;
    return text;
}

pub const ChatRole = enum {
    system,
    user,
    assistant,
    tool,
};

pub const FinalToolIdentity = enum {
    valid,
    absent,
    empty,
    wrong_type,
};

pub const ToolExecutionProvenance = enum {
    fx_local,
    provider_executed,
};

pub const ProviderResultIdentityFailure = enum {
    absent,
    empty,
    wrong_type,
    unmatched,
    ambiguous,
    missing_result,
    incomplete_streamed_input,
    invalid_tool_input,
    conflicting_tool_name,
    malformed_provider_executed,
    provenance_contradiction,
    malformed_preliminary,
    duplicate_result,
};

pub const ToolArgumentIntegrity = enum {
    valid,
    malformed_json,
    non_object_json,

    pub fn classifySerialized(
        alloc: std.mem.Allocator,
        serialized: []const u8,
    ) std.mem.Allocator.Error!ToolArgumentIntegrity {
        if (json_depth.exceedsDepth(serialized, json_depth.stringify_max_depth)) return .malformed_json;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, serialized, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .malformed_json,
        };
        defer parsed.deinit();
        return .valid;
    }

    pub fn classifyFunctionInput(
        alloc: std.mem.Allocator,
        serialized: []const u8,
    ) std.mem.Allocator.Error!ToolArgumentIntegrity {
        const integrity = try classifySerialized(alloc, serialized);
        if (integrity != .valid) return integrity;
        return if (std.mem.trimStart(u8, serialized, " \t\r\n")[0] == '{') .valid else .non_object_json;
    }
};

pub const SavedArguments = struct {
    arguments_json: []const u8,
    argument_integrity: ToolArgumentIntegrity,
};

pub fn savedArguments(arguments_json: []const u8, argument_integrity: ToolArgumentIntegrity) SavedArguments {
    if (argument_integrity == .valid and json_depth.exceedsDepth(arguments_json, json_depth.stringify_max_depth)) {
        return .{ .arguments_json = "{}", .argument_integrity = .malformed_json };
    }
    return .{ .arguments_json = arguments_json, .argument_integrity = argument_integrity };
}

pub const ToolArgumentDiagnostic = struct {
    pub const Failure = enum {
        truncated,
        syntax_error,
        rejected_value,
    };

    failure: Failure,
    input_bytes: usize,
    error_offset: ?usize,

    pub fn diagnose(scratch: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!ToolArgumentDiagnostic {
        var scanner = std.json.Scanner.initCompleteInput(scratch, raw);
        defer scanner.deinit();
        var position: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&position);
        while (true) {
            const token = scanner.next() catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.UnexpectedEndOfInput, error.BufferUnderrun => .{
                    .failure = .truncated,
                    .input_bytes = raw.len,
                    .error_offset = raw.len,
                },
                error.SyntaxError => .{
                    .failure = .syntax_error,
                    .input_bytes = raw.len,
                    .error_offset = @min(raw.len, std.math.cast(usize, position.getByteOffset()) orelse raw.len),
                },
            };
            if (token == .end_of_document) return .{
                .failure = .rejected_value,
                .input_bytes = raw.len,
                .error_offset = null,
            };
        }
    }
};

pub const McpToolBinding = struct {
    runtime_generation: u64,
    connection_generation: u64,
    catalog_generation: u64,
    auth_generation: u64,
    authority_id: u64 = 0,
    definition_digest: [32]u8 = @splat(0),

    pub fn sameDefinition(self: McpToolBinding, other: McpToolBinding) bool {
        return self.runtime_generation == other.runtime_generation and
            self.authority_id == other.authority_id and
            std.mem.eql(u8, &self.definition_digest, &other.definition_digest);
    }
};

pub const ToolboxLookup = struct {
    permission: []const u8,
    target: []const u8,
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments_json: []const u8,
    argument_integrity: ToolArgumentIntegrity = .valid,
    argument_diagnostic: ?ToolArgumentDiagnostic = null,
    provisional_id: ?[]const u8 = null,
    provider_result: ?[]const u8 = null,
    final_identity: FinalToolIdentity = .valid,
    provenance: ToolExecutionProvenance = .fx_local,
    resolved_display_target: ?[]const u8 = null,
    carried_by: ?[]const u8 = null,
    toolbox_lookup: ?ToolboxLookup = null,
    command_placement: ?CommandPlacement = null,

    pub fn calledName(self: ToolCall) []const u8 {
        return self.carried_by orelse self.name;
    }
};

pub const mcp_tool_prefix = "mcp_";

pub fn isMcpToolName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, mcp_tool_prefix);
}

pub const WebSearchProgress = union(enum) {
    query_started: []const u8,
    results_received: struct {
        query: []const u8,
        result_count: usize,
    },
};

pub const WebSearchCompletion = struct {
    searches: u32,
    duration_ms: u64,
};

pub const WebFetchProgress = union(enum) {
    fetching: []const u8,
    converting: []const u8,
};

pub const WebFetchArtifactState = enum {
    none,
    stored,
    unavailable,
};

pub const WebFetchCompletion = struct {
    pub const max_url_len: usize = 192;

    url_buf: [max_url_len]u8 = @splat(0),
    url_len: u8 = 0,
    bytes: u64 = 0,
    status: u16 = 0,
    duration_ms: u64 = 0,
    cache_hit: bool = false,
    artifact_state: WebFetchArtifactState = .none,

    pub fn setUrl(self: *WebFetchCompletion, url_value: []const u8) void {
        const n = @min(url_value.len, max_url_len);
        if (n > 0) @memcpy(self.url_buf[0..n], url_value[0..n]);
        self.url_len = @intCast(n);
    }

    pub fn url(self: *const WebFetchCompletion) []const u8 {
        return self.url_buf[0..self.url_len];
    }
};

pub const SubagentStatus = struct {
    session_title: ?[]const u8 = null,
    model: []const u8,
    effort: ReasoningEffort,
    input_tokens: u64,
    context_window: ?u32,
};

pub const SubagentStatusRenderer = struct {
    ctx: *anyopaque,
    render_fn: *const fn (*anyopaque, buf: []u8, SubagentStatus) []const u8,

    pub fn render(self: SubagentStatusRenderer, buf: []u8, status: SubagentStatus) []const u8 {
        return self.render_fn(self.ctx, buf, status);
    }
};

pub const PersistedToolStatus = enum {
    success,
    failure,
};

pub const FileEvidenceAction = enum {
    read,
    write,
    edit,
    delete,
    rename,
    copy,
    search,
    list,
    unknown,
};

pub const CommittedFilePresentationKind = enum {
    added,
    edited,
};

pub const CommittedFilePresentationLineKind = enum {
    context,
    addition,
    deletion,
    elision,
    notice,
};

pub const CommittedFilePresentationLine = struct {
    kind: CommittedFilePresentationLineKind,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

pub const CommittedFilePresentation = struct {
    path: []const u8,
    kind: CommittedFilePresentationKind,
    lines: []const CommittedFilePresentationLine,
    additions: usize,
    deletions: usize,
    truncated: bool,
    previous_content: ?[]const u8 = null,
    after_content: ?[]const u8 = null,
    lifecycle_id: ?ToolLifecycleId = null,
    content_handle: ?[]const u8 = null,
    review_lines: ?[]const CommittedFilePresentationLine = null,

    pub fn jsonStringify(self: CommittedFilePresentation, writer: anytype) !void {
        try writer.beginObject();
        inline for (@typeInfo(CommittedFilePresentation).@"struct".field_names) |field_name| {
            const optional = comptime std.mem.eql(u8, field_name, "review_lines");
            if (!optional or self.review_lines != null) {
                try writer.objectField(field_name);
                try writer.write(@field(self, field_name));
            }
        }
        try writer.endObject();
    }
};

pub fn committedFilePresentationContentSourceValid(
    presentation: CommittedFilePresentation,
) bool {
    if (presentation.review_lines != null) {
        return presentation.previous_content == null and
            presentation.after_content == null and
            presentation.content_handle == null;
    }
    const handle = presentation.content_handle orelse return true;
    return presentation.previous_content == null and
        presentation.after_content == null and
        std.mem.startsWith(u8, handle, "diff-") and
        std.mem.endsWith(u8, handle, ".json");
}

pub const PersistedToolResult = struct {
    tool_images: []ToolImage = &.{},
    tool_image_handle: ?[]u8 = null,
    tool_call_id: []u8,
    tool_name: []u8,
    status: PersistedToolStatus,
    output: []u8,
    output_handle: ?[]u8 = null,
    preview: ?[]u8 = null,
    output_bytes: usize,
    stored_output_bytes: usize,
    truncated: bool = false,
    provider_native: bool = false,
    review_feedback: bool = false,
    created_at_ms: i64 = 0,
    permission_feedback: [][]u8 = &.{},
    committed_file_presentation: ?CommittedFilePresentation = null,
    command_output_replay: ?CommandOutputReplay = null,
    command_process_presentation: ?CommandProcessPresentation = null,
    terminal_action_presentation: ?TerminalActionPresentation = null,
    subagent_started: bool = false,
    opened_record: ?OpenedRecord = null,
    display_output: ?[]u8 = null,
};

pub const OpenedRecord = struct {
    kind: Kind,
    target: []const u8,

    pub const Kind = enum { read, search, run, fetch, edit, write, mcp };

    pub const max_target_bytes = 1024;

    pub fn validTarget(target: []const u8) bool {
        return target.len > 0 and target.len <= max_target_bytes and std.unicode.utf8ValidateSlice(target);
    }
};

pub fn dupeOpenedRecord(alloc: std.mem.Allocator, record: ?OpenedRecord) !?OpenedRecord {
    const value = record orelse return null;
    return .{ .kind = value.kind, .target = try alloc.dupe(u8, value.target) };
}

pub fn freeOpenedRecord(alloc: std.mem.Allocator, record: ?OpenedRecord) void {
    if (record) |value| alloc.free(value.target);
}

pub const CommandOutputReplayDescriptor = struct {
    handle: []const u8,
    framed_bytes: usize,
};

pub const CommandOutputReplay = union(enum) {
    available: CommandOutputReplayDescriptor,
    unavailable,
};

pub const CancelledCommandPresentation = struct {
    output_replay: ?CommandOutputReplay = null,
    command_artifact_handle: ?[]const u8 = null,
};

pub const CancelledWaitPresentation = struct {
    waited_for: ?[]const u8 = null,
};

pub const CommandProcessPresentation = union(enum) {
    exit_code: i64,
    signal: u32,
    timed_out,
    output_capture_failed,
};

pub const TerminalReturnPresentation = union(enum) {
    started,
    condition_met,
    safety_ceiling,
    cancelled,
    exited: i32,
    signal: u32,
};

pub const TerminalFailurePresentation = enum {
    invalid_request,
    path_outside_workspace,
    unsupported_host,
    shell_unavailable,
    pty_unavailable,
    startup_failed,
    process_identity_unavailable,
    session_lost,
    session_not_found,
    invalid_lifecycle,
    authority_denied,
    authority_retired,
    lease_conflict,
    cursor_gap,
    screen_unavailable,
    protocol_incompatible,
    capacity_exceeded,
    cancelled,

    pub fn detail(self: TerminalFailurePresentation) []const u8 {
        return switch (self) {
            .invalid_request => "invalid request",
            .path_outside_workspace => "path is outside the workspace",
            .unsupported_host => "terminal host is unavailable",
            .shell_unavailable => "terminal shell is unavailable",
            .pty_unavailable => "terminal PTY is unavailable",
            .startup_failed => "terminal startup failed",
            .process_identity_unavailable => "terminal process identity is unavailable",
            .session_lost => "terminal session was lost",
            .session_not_found => "terminal session not found",
            .invalid_lifecycle => "terminal session is in an invalid lifecycle state",
            .authority_denied => "terminal authority denied",
            .authority_retired => "saved terminal authority is from an older fx version; start a new terminal",
            .lease_conflict => "terminal control lease conflict",
            .cursor_gap => "terminal output cursor gap",
            .screen_unavailable => "terminal screen is unavailable",
            .protocol_incompatible => "terminal protocol is incompatible",
            .capacity_exceeded => "terminal capacity exceeded",
            .cancelled => "terminal action was cancelled",
        };
    }
};

pub const TerminalActionPresentation = union(enum) {
    returned: TerminalReturnPresentation,
    failed: TerminalFailurePresentation,

    pub fn outcomeKind(self: TerminalActionPresentation) ToolOutcomeKind {
        return switch (self) {
            .returned => |returned| switch (returned) {
                .started, .condition_met, .safety_ceiling => .completed,
                .cancelled => .cancelled,
                .exited => |code| if (code == 0) .completed else .failed,
                .signal => .failed,
            },
            .failed => |failed| if (failed == .cancelled)
                .cancelled
            else
                .failed,
        };
    }
};

pub const deferred_tool_result_output = "Not executed";
pub const context_deferred_tool_result_output = "Scoped project instructions were added before execution. Review them and reissue this tool call if it is still appropriate.";
pub const context_deferred_tool_status_label = "Reading project instructions before continuing:";
pub const scoped_instructions_pending_tool_result_output = "Not executed: new scoped project instructions apply to this path. Reissue this tool call so fx can load them before execution.";
pub const target_changed_tool_result_output = "Not executed: the target of this call changed after this step was prepared. Reissue the call to run it on the current target.";
pub const target_unavailable_tool_result_output = "Not executed: the target of this call was deleted or can no longer be resolved after this step was prepared. Reissue the call if you still want to run it.";
pub const file_mutation_target_changed_tool_result_output = "Not executed: the file target of this mutation changed after this step was prepared. Reissue the call to prepare and run it on the current target.";
pub const non_file_mutation_tool_result_output = "Not executed: this tool does not use built-in file-mutation target verification.";

pub fn isContextDeferredToolResult(result: PersistedToolResult) bool {
    return result.status == .failure and
        std.mem.eql(u8, result.output, context_deferred_tool_result_output);
}

pub fn isDeferredToolResult(result: PersistedToolResult) bool {
    return result.status == .failure and
        (std.mem.eql(u8, result.output, deferred_tool_result_output) or
            std.mem.eql(u8, result.output, context_deferred_tool_result_output) or
            std.mem.eql(u8, result.output, scoped_instructions_pending_tool_result_output) or
            std.mem.eql(u8, result.output, target_changed_tool_result_output) or
            std.mem.eql(u8, result.output, target_unavailable_tool_result_output) or
            std.mem.eql(u8, result.output, file_mutation_target_changed_tool_result_output) or
            std.mem.eql(u8, result.output, non_file_mutation_tool_result_output));
}

pub const ToolResultMemory = struct {
    review_feedback: bool = false,
    tool_images: []const ToolImage = &.{},
    tool_image_handle: ?[]const u8 = null,
    output_handle: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    notice: ?[]const u8 = null,
    output_bytes: usize = 0,
    stored_output_bytes: usize = 0,
    truncated: bool = false,
    model_view_covers_full_file: ?bool = null,
    committed_file_presentation: ?CommittedFilePresentation = null,
    command_output_replay: ?CommandOutputReplay = null,
    command_process_presentation: ?CommandProcessPresentation = null,
    terminal_action_presentation: ?TerminalActionPresentation = null,
    quiet_crossing: ?QuietCrossing = null,
    subagent_started: bool = false,
    opened_record: ?OpenedRecord = null,
    command_placement: ?CommandPlacement = null,
    display_output: ?[]const u8 = null,
};

pub const QuietCrossing = struct {
    command: []const u8,
    quiet_ms: u64,
    activity: quiet_notice.Activity = .{},
};

pub const ToolExecutionStep = struct {
    assistant: ?[]u8 = null,
    tool_calls: []ToolCall = &.{},
    tool_results: []PersistedToolResult = &.{},
    provider_replay: ?ProviderReplay = null,
};

pub const PersistedSteering = struct {
    text: []u8,
    assistant_prefix: ?[]u8 = null,
    after_tool_step_count: usize,
    input_id: ?u64 = null,
};

pub const ContextNoteSource = struct {
    path: []const u8,
    stamp: u64,
};

pub const PersistedContextNote = struct {
    text: []u8,
    after_tool_step_count: usize,
    sources: []ContextNoteSource = &.{},
};

pub const ModelCallPurpose = enum { turn, compaction };

pub const ModelCallOutcome = enum { completed, failed, cancelled };

pub const RequestEstimate = struct {
    serialized_bytes: u64,
    text_tokens: u64,
    estimated_input_tokens: u64,
    image_identity: ?[32]u8 = null,
    compaction_count: ?u64 = null,
};

pub const ModelCallRecord = struct {
    at_ms: i64,
    elapsed_ms: u64 = 0,
    purpose: ModelCallPurpose = .turn,
    outcome: ModelCallOutcome = .completed,
    provider: []const u8,
    model: []const u8,
    served_by: ?[]const u8 = null,
    served_model: ?[]const u8 = null,
    generation_id: ?[]const u8 = null,
    finish: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    retry_after_s: ?u32 = null,
    next_try: ?u32 = null,
    retry_cause: ?[]const u8 = null,
    recovered_on_try: ?u32 = null,
    resent_as_try: ?u32 = null,
    resent_cause: ?[]const u8 = null,
    showed_text: bool = false,
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    after_tool_step_count: usize = 0,
    after_steering_count: usize = 0,
    request_estimate: ?RequestEstimate = null,
};

pub const model_call_text_max_bytes = 256;

pub fn validModelCallText(text: []const u8) bool {
    return validCallRecordText(text, model_call_text_max_bytes);
}

pub fn withShowableRetryCauses(record: ModelCallRecord) ModelCallRecord {
    var kept = record;
    if (kept.retry_cause) |text| if (!validModelCallText(text)) {
        kept.retry_cause = null;
    };
    if (kept.resent_cause) |text| if (!validModelCallText(text)) {
        kept.resent_cause = null;
    };
    return kept;
}

pub fn validModelCallModel(text: []const u8) bool {
    return validCallRecordText(text, durable_model.max_bytes);
}

fn validCallRecordText(text: []const u8, max_bytes: usize) bool {
    if (text.len == 0 or text.len > max_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

pub fn dupeModelCallRecords(alloc: std.mem.Allocator, records: []const ModelCallRecord) ![]ModelCallRecord {
    const copies = try alloc.alloc(ModelCallRecord, records.len);
    var done: usize = 0;
    errdefer {
        for (copies[0..done]) |copy| freeModelCallRecordStrings(alloc, copy);
        alloc.free(copies);
    }
    for (records, copies) |record, *copy| {
        copy.* = try dupeModelCallRecord(alloc, record);
        done += 1;
    }
    return copies;
}

pub fn dupeModelCallRecord(alloc: std.mem.Allocator, record: ModelCallRecord) !ModelCallRecord {
    var copy = record;
    copy.provider = try alloc.dupe(u8, record.provider);
    errdefer alloc.free(copy.provider);
    copy.model = try alloc.dupe(u8, record.model);
    errdefer alloc.free(copy.model);
    copy.served_by = try dupeOptionalText(alloc, record.served_by);
    errdefer if (copy.served_by) |text| alloc.free(text);
    copy.served_model = try dupeOptionalText(alloc, record.served_model);
    errdefer if (copy.served_model) |text| alloc.free(text);
    copy.generation_id = try dupeOptionalText(alloc, record.generation_id);
    errdefer if (copy.generation_id) |text| alloc.free(text);
    copy.finish = try dupeOptionalText(alloc, record.finish);
    errdefer if (copy.finish) |text| alloc.free(text);
    copy.failure = try dupeOptionalText(alloc, record.failure);
    errdefer if (copy.failure) |text| alloc.free(text);
    copy.retry_cause = try dupeOptionalText(alloc, record.retry_cause);
    errdefer if (copy.retry_cause) |text| alloc.free(text);
    copy.resent_cause = try dupeOptionalText(alloc, record.resent_cause);
    return copy;
}

fn dupeOptionalText(alloc: std.mem.Allocator, text: ?[]const u8) !?[]const u8 {
    return if (text) |value| try alloc.dupe(u8, value) else null;
}

pub fn freeModelCallRecordStrings(alloc: std.mem.Allocator, record: ModelCallRecord) void {
    alloc.free(record.provider);
    alloc.free(record.model);
    inline for (.{ record.served_by, record.served_model, record.generation_id, record.finish, record.failure, record.retry_cause, record.resent_cause }) |text| {
        if (text) |value| alloc.free(value);
    }
}

pub fn freeModelCallRecords(alloc: std.mem.Allocator, records: []const ModelCallRecord) void {
    for (records) |record| freeModelCallRecordStrings(alloc, record);
    alloc.free(records);
}

pub const BridgeCallOutcome = enum {
    completed,
    failed,
    cancelled,

    pub fn toolOutcome(self: BridgeCallOutcome) ToolOutcomeKind {
        return switch (self) {
            .completed => .completed,
            .failed => .failed,
            .cancelled => .cancelled,
        };
    }
};

pub const BridgeCallRecord = struct {
    call_id: []const u8,
    request_id: []const u8,
    tool: []const u8,
    outcome: BridgeCallOutcome,
};

pub fn validBridgeCallRecord(record: BridgeCallRecord) bool {
    inline for (.{ record.call_id, record.request_id, record.tool }) |text| {
        if (!validModelCallText(text)) return false;
    }
    return true;
}

pub fn dupeBridgeCallRecord(alloc: std.mem.Allocator, record: BridgeCallRecord) !BridgeCallRecord {
    const call_id = try alloc.dupe(u8, record.call_id);
    errdefer alloc.free(call_id);
    const request_id = try alloc.dupe(u8, record.request_id);
    errdefer alloc.free(request_id);
    return .{ .call_id = call_id, .request_id = request_id, .tool = try alloc.dupe(u8, record.tool), .outcome = record.outcome };
}

pub fn freeBridgeCallRecordStrings(alloc: std.mem.Allocator, record: BridgeCallRecord) void {
    alloc.free(record.call_id);
    alloc.free(record.request_id);
    alloc.free(record.tool);
}

pub fn dupeBridgeCallRecords(alloc: std.mem.Allocator, records: []const BridgeCallRecord) ![]BridgeCallRecord {
    const copies = try alloc.alloc(BridgeCallRecord, records.len);
    var done: usize = 0;
    errdefer {
        for (copies[0..done]) |copy| freeBridgeCallRecordStrings(alloc, copy);
        alloc.free(copies);
    }
    for (records, copies) |record, *copy| {
        copy.* = try dupeBridgeCallRecord(alloc, record);
        done += 1;
    }
    return copies;
}

pub fn freeBridgeCallRecords(alloc: std.mem.Allocator, records: []const BridgeCallRecord) void {
    for (records) |record| freeBridgeCallRecordStrings(alloc, record);
    alloc.free(records);
}

pub const SteeringDelivery = enum(u8) { queued, applied, not_applied };

pub const FileEvidence = struct {
    path: []u8,
    new_path: ?[]u8 = null,
    tool_call_id: []u8,
    tool_name: []u8,
    action: FileEvidenceAction = .unknown,
    status: PersistedToolStatus = .success,
    model_view_covers_full_file: bool = false,
    stale: bool = false,
};

pub const SavedToolboxMenu = struct {
    text: []u8,
    entries_hash: u64,
};

pub const ToolboxNoted = struct {
    entries_hash: u64,
    compaction_count: usize,
};

pub const ExecutionMemory = struct {
    tool_steps: []ToolExecutionStep = &.{},
    files: []FileEvidence = &.{},
    steering: []PersistedSteering = &.{},
    context_notes: []PersistedContextNote = &.{},
    runtime_context: ?[][]u8 = null,
    toolbox_menu: ?SavedToolboxMenu = null,
    toolbox_noted: ?ToolboxNoted = null,
    turn_effort: ?ReasoningEffort = null,
    effort_update: ?ReasoningEffort = null,
    turn_summary: ?TurnSummary = null,
    model_calls: []ModelCallRecord = &.{},
    bridge_calls: []BridgeCallRecord = &.{},

    pub fn isEmpty(self: ExecutionMemory) bool {
        return self.tool_steps.len == 0 and self.files.len == 0 and self.steering.len == 0 and self.context_notes.len == 0;
    }
};

pub const ToolImage = struct {
    data: []u8,
    mime_type: []u8,
    source_ref: ?[]u8 = null,
    name: ?[64]u8 = null,

    pub fn droppedFromSession(self: ToolImage) bool {
        return self.data.len == 0 and self.name != null;
    }
};

pub fn freeToolImages(alloc: std.mem.Allocator, images: []const ToolImage) void {
    for (images) |image| {
        alloc.free(image.data);
        alloc.free(image.mime_type);
        if (image.source_ref) |source_ref| alloc.free(source_ref);
    }
    alloc.free(images);
}

pub fn dupeToolImages(alloc: std.mem.Allocator, images: []const ToolImage) ![]ToolImage {
    const copies = try alloc.alloc(ToolImage, images.len);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |image| {
            alloc.free(image.data);
            alloc.free(image.mime_type);
            if (image.source_ref) |source_ref| alloc.free(source_ref);
        }
        alloc.free(copies);
    }
    for (images, 0..) |image, index| {
        const data = try alloc.dupe(u8, image.data);
        errdefer alloc.free(data);
        const mime_type = try alloc.dupe(u8, image.mime_type);
        errdefer alloc.free(mime_type);
        copies[index] = .{
            .data = data,
            .mime_type = mime_type,
            .source_ref = if (image.source_ref) |source_ref| try alloc.dupe(u8, source_ref) else null,
            .name = image.name,
        };
        initialized += 1;
    }
    return copies;
}

pub fn dupeToolResultMemory(alloc: std.mem.Allocator, memory: ToolResultMemory) !ToolResultMemory {
    const tool_images = try dupeToolImages(alloc, memory.tool_images);
    errdefer freeToolImages(alloc, tool_images);
    const tool_image_handle = if (memory.tool_image_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (tool_image_handle) |handle| alloc.free(handle);
    const output_handle = if (memory.output_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (output_handle) |handle| alloc.free(handle);
    const preview = if (memory.preview) |value| try alloc.dupe(u8, value) else null;
    errdefer if (preview) |value| alloc.free(value);
    const committed_file_presentation = if (memory.committed_file_presentation) |presentation|
        try dupeCommittedFilePresentation(alloc, presentation)
    else
        null;
    errdefer if (committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    const command_output_replay = if (memory.command_output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    const quiet_crossing: ?QuietCrossing = if (memory.quiet_crossing) |crossing|
        .{ .command = try alloc.dupe(u8, crossing.command), .quiet_ms = crossing.quiet_ms, .activity = crossing.activity }
    else
        null;
    errdefer if (quiet_crossing) |crossing| alloc.free(crossing.command);
    const opened_record = try dupeOpenedRecord(alloc, memory.opened_record);
    errdefer freeOpenedRecord(alloc, opened_record);
    const display_output = if (memory.display_output) |value| try alloc.dupe(u8, value) else null;
    errdefer if (display_output) |value| alloc.free(value);
    return .{
        .review_feedback = memory.review_feedback,
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = memory.output_bytes,
        .stored_output_bytes = memory.stored_output_bytes,
        .truncated = memory.truncated,
        .model_view_covers_full_file = memory.model_view_covers_full_file,
        .committed_file_presentation = committed_file_presentation,
        .command_output_replay = command_output_replay,
        .command_process_presentation = memory.command_process_presentation,
        .terminal_action_presentation = memory.terminal_action_presentation,
        .quiet_crossing = quiet_crossing,
        .subagent_started = memory.subagent_started,
        .opened_record = opened_record,
        .command_placement = memory.command_placement,
        .display_output = display_output,
    };
}

pub fn freeToolResultMemory(alloc: std.mem.Allocator, memory: ToolResultMemory) void {
    freeToolImages(alloc, memory.tool_images);
    if (memory.tool_image_handle) |handle| alloc.free(handle);
    if (memory.output_handle) |handle| alloc.free(handle);
    if (memory.preview) |value| alloc.free(value);
    if (memory.committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    if (memory.command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    if (memory.quiet_crossing) |crossing| alloc.free(crossing.command);
    freeOpenedRecord(alloc, memory.opened_record);
    if (memory.display_output) |value| alloc.free(value);
}

pub const ContextHistoryCut = struct {
    turns: usize = 0,
    tool_steps: usize = 0,
    steering: usize = 0,
};

pub const ImageAttachment = struct {
    id: usize = 0,
    path: []u8,
    media_type: []u8,
    snapshot_path: ?[]u8 = null,
    snapshot_sha256: ?[]u8 = null,
    inline_data: ?[]u8 = null,
    source_ref: ?[]u8 = null,
    blob_path: ?[]u8 = null,

    pub fn droppedFromSession(self: ImageAttachment) bool {
        return self.inline_data == null and self.snapshot_path == null and self.blob_path == null and self.snapshot_sha256 != null;
    }
};

pub const MessageAuthor = enum {
    user,
    parent,
    child,
};

pub const UserTurn = struct {
    text: []u8,
    images: []ImageAttachment = &.{},
    work_id: ?[]u8 = null,
    author: MessageAuthor = .user,
    sent_at_ms: i64 = 0,
    input_id: ?u64 = null,
};

pub const ProviderReplay = struct {
    pub const max_bytes: usize = 4 * 1024 * 1024;
    pub const max_source_model_bytes: usize = durable_model.max_bytes;
    pub const message_separator = "\n\n";
    pub const openai_compaction_kind = "openai.compaction";
    source: @import("../config/model_provider.zig").ProviderSelection,
    parts_json: []const u8,

    pub fn matches(self: ProviderReplay, source: @import("../config/model_provider.zig").ProviderSelection) bool {
        return self.source.provider.same_authority(source.provider) and std.mem.eql(u8, self.source.model, source.model);
    }
};

pub fn dupeProviderReplay(alloc: std.mem.Allocator, value: ProviderReplay) !ProviderReplay {
    const model = try alloc.dupe(u8, value.source.model);
    errdefer alloc.free(model);
    const parts = try alloc.dupe(u8, value.parts_json);
    return .{ .source = .{ .provider = value.source.provider, .model = model }, .parts_json = parts };
}

pub fn freeProviderReplay(alloc: std.mem.Allocator, value: ProviderReplay) void {
    alloc.free(value.source.model);
    alloc.free(value.parts_json);
}

pub const ChatMessage = struct {
    role: ChatRole,
    content: ?[]const u8 = null,
    images: []const ImageAttachment = &.{},
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    provider_replay: ?ProviderReplay = null,
    tool_result_status: ?PersistedToolStatus = null,
    tool_result_memory: ?ToolResultMemory = null,
    tool_result_created_at_ms: ?i64 = null,
    permission_feedback: bool = false,
    restored_steering: bool = false,
    recovery_prompt: bool = false,
    context_note: bool = false,
    context_note_sources: []const ContextNoteSource = &.{},
    context_origin: enum { ordinary, user_turn, handoff } = .ordinary,
    standalone_response: bool = false,
    cache_breakpoint: bool = false,
    input_id: ?u64 = null,
    replay_fallback: ?[]const u8 = null,
    effort_update: ?ReasoningEffort = null,
    user_answer: bool = false,
    stored_user_answer: bool = false,
};

pub const user_question_tool_name = "ask_user_question";

pub fn answeredQuestions(arena: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error!?[]const QuestionAnswer {
    return json_decode.text_only.parseFromSliceLeaky([]const QuestionAnswer, arena, output, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

pub fn questionAnswers(arena: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error!?[]const []const u8 {
    const pairs = try answeredQuestions(arena, output) orelse return null;
    const answers = try arena.alloc([]const u8, pairs.len);
    for (answers, pairs) |*answer, pair| answer.* = pair.answer;
    return answers;
}

pub fn isUserAnswer(alloc: std.mem.Allocator, ran_tool: []const u8, status: ?PersistedToolStatus, output: []const u8) std.mem.Allocator.Error!bool {
    if (!std.mem.eql(u8, ran_tool, user_question_tool_name) or status == .failure) return false;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    return try answeredQuestions(scratch.allocator(), output) != null;
}

pub fn isStoredUserAnswer(ran_tool: []const u8, status: ?PersistedToolStatus, memory: ?ToolResultMemory) bool {
    if (!std.mem.eql(u8, ran_tool, user_question_tool_name) or status == .failure) return false;
    const stored = memory orelse return false;
    return stored.truncated and stored.output_handle != null;
}

pub fn projectProviderReplay(
    alloc: std.mem.Allocator,
    messages: []const ChatMessage,
    source: @import("../config/model_provider.zig").ProviderSelection,
) !?[]ChatMessage {
    var projected: ?[]ChatMessage = null;
    errdefer if (projected) |owned| alloc.free(owned);
    for (messages, 0..) |message, index| {
        const replay = message.provider_replay orelse continue;
        if (replay.matches(source)) continue;
        if (projected == null) projected = try alloc.dupe(ChatMessage, messages);
        projected.?[index].provider_replay = null;
        if (message.replay_fallback) |text| projected.?[index] = .{ .role = .user, .content = text, .context_origin = message.context_origin };
    }
    return projected;
}

pub const Usage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_write_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,

    pub fn add(self: *Usage, other: Usage) void {
        inline for (@typeInfo(Usage).@"struct".field_names) |name| {
            if (@field(other, name)) |amount| {
                @field(self, name) = std.math.add(u64, @field(self, name) orelse 0, amount) catch std.math.maxInt(u64);
            }
        }
    }
};

pub const TurnTokenProgress = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    input_exact: bool = true,
    output_exact: bool = true,
};

pub const ToolUsage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    web_search_requests: u32 = 0,
};

pub const TurnSummary = struct {
    started_at_ms: i64 = 0,
    completed_at_ms: i64 = 0,
    thinking_duration_ms: u64 = 0,
    turn_duration_ms: u64 = 0,
    token_progress: TurnTokenProgress = .{},
};

pub const ProviderFinishReason = enum {
    stop,
    length,
    content_filter,
    tool_calls,
    provider_error,
    other,

    pub fn parse_unified(raw: []const u8) ?ProviderFinishReason {
        if (std.mem.eql(u8, raw, "stop")) return .stop;
        if (std.mem.eql(u8, raw, "length")) return .length;
        if (std.mem.eql(u8, raw, "content-filter")) return .content_filter;
        if (std.mem.eql(u8, raw, "tool-calls")) return .tool_calls;
        if (std.mem.eql(u8, raw, "error")) return .provider_error;
        if (std.mem.eql(u8, raw, "other")) return .other;
        return null;
    }

    pub fn parse_legacy(raw: []const u8) ?ProviderFinishReason {
        if (std.mem.eql(u8, raw, "tool_calls")) return .tool_calls;
        if (std.mem.eql(u8, raw, "content_filter")) return .content_filter;
        return parse_unified(raw);
    }

    pub fn label(self: ProviderFinishReason) []const u8 {
        return switch (self) {
            .stop => "stop",
            .length => "length",
            .content_filter => "content-filter",
            .tool_calls => "tool-calls",
            .provider_error => "error",
            .other => "other",
        };
    }
};

pub const ProviderFinishRaw = struct {
    pub const capacity = 48;

    bytes: [capacity]u8 = @splat(0),
    len: u8 = 0,

    pub fn init(raw: []const u8) ProviderFinishRaw {
        var result: ProviderFinishRaw = .{};
        const kept = raw[0..@min(raw.len, capacity)];
        for (kept, result.bytes[0..kept.len]) |byte, *out| {
            out.* = if (byte >= 0x21 and byte <= 0x7e) byte else '?';
        }
        result.len = @intCast(kept.len);
        return result;
    }

    pub fn slice(self: *const ProviderFinishRaw) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const malformed_function_call_reason = "MALFORMED_FUNCTION_CALL";

pub fn isMalformedToolCallFinish(
    finish_reason: ?ProviderFinishReason,
    finish_reason_raw: ProviderFinishRaw,
) bool {
    const reason = finish_reason orelse return false;
    return reason == .provider_error and
        std.mem.eql(u8, finish_reason_raw.slice(), malformed_function_call_reason);
}

pub const ProviderFailureCause = enum {
    gateway_stream_timeout,
    non_retryable,
    rate_limited,
    uncoded_error,
    unexplained_error_finish,
};

pub const ProviderServiceTier = enum {
    standard,
    flex,
    priority,
    ultrafast,

    pub fn parse(raw: []const u8) ?ProviderServiceTier {
        if (std.mem.eql(u8, raw, "default") or std.mem.eql(u8, raw, "standard")) return .standard;
        if (std.mem.eql(u8, raw, "priority") or std.mem.eql(u8, raw, "fast")) return .priority;
        if (std.mem.eql(u8, raw, "flex")) return .flex;
        if (std.mem.eql(u8, raw, "ultrafast")) return .ultrafast;
        return null;
    }
};

pub const ModelCompletion = struct {
    content: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    generation_id: ?[]const u8 = null,
    resolved_provider: ?[]const u8 = null,
    served_model: ?[]const u8 = null,
    service_tier: ?ProviderServiceTier = null,
    generation_metadata_invalid: bool = false,
    delivery_ambiguous: bool = false,
    provider_result_identity_failure: ?ProviderResultIdentityFailure = null,
    provider_failure_cause: ?ProviderFailureCause = null,
    provider_failure_detail: ?[]const u8 = null,
    provider_state_json: ?[]const u8 = null,
    finish_reason: ?ProviderFinishReason = null,
    finish_reason_raw: ProviderFinishRaw = .{},
    usage: Usage = .{},
};

pub fn validGatewayGenerationId(id: []const u8) bool {
    if (id.len != 30 or !std.mem.startsWith(u8, id, "gen_")) return false;
    for (id[4..]) |char| switch (char) {
        '0'...'9', 'A'...'H', 'J'...'K', 'M'...'N', 'P'...'T', 'V'...'Z' => {},
        else => return false,
    };
    return true;
}

pub fn validGatewayTeam(team: []const u8) bool {
    if (team.len == 0 or team.len > 128) return false;
    for (team) |char| switch (char) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

pub fn displayGatewayTeam(slug: ?[]const u8, id: ?[]const u8) ?[]const u8 {
    if (slug) |value| if (validGatewayTeam(value)) return value;
    if (id) |value| if (validGatewayTeam(value)) return value;
    return null;
}

pub fn validCredentialAccountId(account_id: []const u8) bool {
    if (account_id.len == 0 or account_id.len > 1024) return false;
    for (account_id) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

pub const ProviderCompletionDisposition = enum {
    completed,
    length_limited,
    interrupted,
    provider_failure,
    invalid_completion,
    step_limited,
    kept_failure,
};

pub fn allToolCallsProviderExecuted(tool_calls: []const ToolCall) bool {
    if (tool_calls.len == 0) return false;
    for (tool_calls) |call| {
        if (call.provenance != .provider_executed) return false;
    }
    return true;
}

pub fn classifyProviderCompletion(completion: ModelCompletion) ProviderCompletionDisposition {
    const finish_reason = completion.finish_reason orelse return .interrupted;
    return switch (finish_reason) {
        .provider_error, .content_filter => .provider_failure,
        .length => .length_limited,
        .tool_calls => if (completion.tool_calls.len > 0) .completed else .invalid_completion,
        .stop => if (completion.tool_calls.len == 0 or allToolCallsProviderExecuted(completion.tool_calls)) .completed else .invalid_completion,
        .other => if (completion.tool_calls.len == 0) .completed else .invalid_completion,
    };
}

pub const ConversationIdentity = struct {
    pub const max_bytes: usize = 256;
    pub const Failure = enum { empty, too_long, invalid_utf8 };

    pub fn invalidReason(value: []const u8) ?Failure {
        return invalidReasonWithin(value, max_bytes);
    }

    pub fn invalidReasonWithin(value: []const u8, max: usize) ?Failure {
        if (value.len == 0) return .empty;
        if (value.len > max) return .too_long;
        if (!std.unicode.utf8ValidateSlice(value)) return .invalid_utf8;
        return null;
    }

    pub fn isBlank(value: []const u8) bool {
        return std.mem.trim(u8, value, " \t\r\n").len == 0;
    }
};

pub const AuthoritativeToolAdmission = union(enum) {
    admitted,
    reject_malformed_identity: FinalToolIdentity,
    reject_unstorable_identity: struct {
        field: enum { id, name, provisional_id },
        reason: ConversationIdentity.Failure,
    },
    reject_malformed_provider_result: ProviderResultIdentityFailure,
    reject_malformed_provider_arguments,
    reject_duplicate_identity,
};

pub fn authoritativeToolAdmission(completion: ModelCompletion) AuthoritativeToolAdmission {
    if (completion.provider_result_identity_failure) |failure| {
        return .{ .reject_malformed_provider_result = failure };
    }

    for (completion.tool_calls) |call| {
        const final_identity = if (call.final_identity == .valid and ConversationIdentity.isBlank(call.id))
            FinalToolIdentity.empty
        else
            call.final_identity;
        if (final_identity != .valid) {
            return if (call.provenance == .provider_executed)
                .{ .reject_malformed_provider_result = switch (final_identity) {
                    .absent => .absent,
                    .empty => .empty,
                    .wrong_type => .wrong_type,
                    .valid => unreachable,
                } }
            else
                .{ .reject_malformed_identity = final_identity };
        }
    }

    for (completion.tool_calls, 0..) |call, i| {
        for (completion.tool_calls[0..i]) |prior| {
            if (std.mem.eql(u8, prior.id, call.id)) return .reject_duplicate_identity;
        }
    }

    for (completion.tool_calls) |call| {
        if (ConversationIdentity.invalidReason(call.id)) |reason| {
            return .{ .reject_unstorable_identity = .{ .field = .id, .reason = reason } };
        }
        if (ConversationIdentity.invalidReason(call.name)) |reason| {
            return .{ .reject_unstorable_identity = .{ .field = .name, .reason = reason } };
        }
        if (call.provisional_id) |id| {
            if (ConversationIdentity.invalidReason(id)) |reason| {
                return .{ .reject_unstorable_identity = .{ .field = .provisional_id, .reason = reason } };
            }
        }
    }

    for (completion.tool_calls) |call| {
        if (call.provenance == .provider_executed and
            call.argument_integrity == .malformed_json)
        {
            return .reject_malformed_provider_arguments;
        }
    }

    for (completion.tool_calls) |call| {
        if (call.provenance == .provider_executed and call.provider_result == null) {
            return .{ .reject_malformed_provider_result = .missing_result };
        }
    }

    return .admitted;
}

pub const ConversationLanguage = struct {
    pub const max_len: usize = 24;

    bytes: [max_len]u8 = @splat(0),
    len: u8 = 0,

    pub fn default() ConversationLanguage {
        return literal("und");
    }

    pub fn literal(comptime tag: []const u8) ConversationLanguage {
        if (tag.len == 0 or tag.len > max_len) @compileError("invalid conversation language literal");

        var value: ConversationLanguage = .{};
        value.len = @intCast(tag.len);
        @memcpy(value.bytes[0..tag.len], tag);
        return value;
    }

    pub fn fromSlice(tag: []const u8) !ConversationLanguage {
        const trimmed = std.mem.trim(u8, tag, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > max_len) return error.InvalidConversationLanguage;

        var value: ConversationLanguage = .{};
        value.len = @intCast(trimmed.len);
        @memcpy(value.bytes[0..trimmed.len], trimmed);
        return value;
    }

    pub fn view(self: *const ConversationLanguage) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const AssistantHistoryTurn = struct {
    user: UserTurn,
    assistant: []u8,
    execution: ExecutionMemory = .{},
    provider_replay: ?ProviderReplay = null,
    saved_execution: ?ExecutionMemory = null,
};

pub const RecoveryResume = struct {
    record: ?[32]u8 = null,
    crashes: u8 = 0,
    continues: bool = false,
};

pub const RecoveryRecordWrite = union(enum) {
    keep,
    save: SavedRecoveryRecord,
    clear,
};

pub const SavedRecoveryRecord = struct {
    record: [32]u8,
    own_resend: ?OwnResend = null,
};

pub const OwnResend = struct {
    try_number: u16,
    cause: recovery.Text = .{},

    pub fn of(state: *const recovery.State) ?OwnResend {
        var resend: OwnResend = .{ .try_number = recovery.nextAutomaticTry(state) orelse return null };
        const words = recovery.automaticRetryCause(state) orelse return resend;
        const len = @min(words.len, recovery.Text.capacity);
        @memcpy(resend.cause.bytes[0..len], words[0..len]);
        resend.cause.len = @intCast(len);
        return resend;
    }

    pub fn recordCause(self: *const OwnResend) ?[]const u8 {
        const words = self.cause.slice();
        return if (validModelCallText(words)) words else null;
    }
};

pub const InterruptedTerminalReason = enum {
    cancelled,
    failed,
};

pub const CancellationOrigin = enum {
    turn,
    compaction,
};

pub const InterruptedHistoryTurn = struct {
    user: UserTurn,
    assistant: ?[]u8 = null,
    tool_call: ?ToolCall = null,
    completed_tool_names: [][]u8 = &.{},
    execution: ExecutionMemory = .{},
    cancelled_command: ?CancelledCommandPresentation = null,
    cancelled_wait: ?CancelledWaitPresentation = null,
    terminal_reason: InterruptedTerminalReason = .cancelled,
    cancellation_origin: CancellationOrigin = .turn,
    stopped_by_exit: bool = false,
    yielded: bool = false,
    saved_execution: ?ExecutionMemory = null,
};

pub const CompactedSummaryHistoryTurn = struct {
    summary: []u8,
    removed_turn_count: usize,
    compaction_count: usize,
    root_user_messages: [][]u8 = &.{},
    root_user_messages_complete: bool = true,
    permission_feedback: [][]u8 = &.{},
    permission_feedback_complete: bool = true,
    kept_turns: usize = 0,
};

pub const HistoryTurn = union(enum) {
    compacted_summary: CompactedSummaryHistoryTurn,
    assistant: AssistantHistoryTurn,
    interrupted: InterruptedHistoryTurn,
};

pub fn setHistoryTurnSummary(turn: *HistoryTurn, summary: TurnSummary) void {
    switch (turn.*) {
        .assistant => |*entry| {
            entry.execution.turn_summary = summary;
            if (entry.saved_execution) |*whole| whole.turn_summary = summary;
        },
        .interrupted => |*entry| {
            entry.execution.turn_summary = summary;
            if (entry.saved_execution) |*whole| whole.turn_summary = summary;
        },
        .compacted_summary => {},
    }
}

pub fn historyTurnSummary(turn: HistoryTurn) ?TurnSummary {
    return switch (turn) {
        .assistant => |entry| entry.execution.turn_summary,
        .interrupted => |entry| entry.execution.turn_summary,
        .compacted_summary => null,
    };
}

pub const FinishedPromptProjection = enum {
    history_default,
    assistant_text,
};

pub const SnapshotFileOwnership = struct {
    ctx: *anyopaque,
    retain_fn: *const fn (*anyopaque) void,
    release_fn: *const fn (*anyopaque) void,
    transfer_fn: *const fn (*anyopaque) void,

    pub fn retain(self: SnapshotFileOwnership) void {
        self.retain_fn(self.ctx);
    }

    pub fn release(self: SnapshotFileOwnership) void {
        self.release_fn(self.ctx);
    }

    pub fn transfer(self: SnapshotFileOwnership) void {
        self.transfer_fn(self.ctx);
    }
};

pub const FinishedPrompt = struct {
    turn: HistoryTurn,
    presentation_text: ?[]const u8 = null,
    summary: ?TurnSummary = null,
    terminal_projection: FinishedPromptProjection = .history_default,
    terminal_outcome: ?TurnPresentationOutcome = null,
    snapshot_file_ownership: ?SnapshotFileOwnership = null,
    capture_turn: u64 = 0,
};

pub const PermissionMode = enum {
    ask,
    auto,
    yolo,

    pub fn parse(raw: []const u8) ?PermissionMode {
        if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "full-access") or
            std.ascii.eqlIgnoreCase(raw, "full access") or
            std.ascii.eqlIgnoreCase(raw, "yolo")) return .yolo;
        return null;
    }

    pub fn label(self: PermissionMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto => "auto",
            .yolo => "full-access",
        };
    }
};

pub const RuleDecision = enum {
    none,
    allow,
    ask,
    deny,
};

pub const ContentHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const ToolChoice = enum {
    auto,
    none,
    required,

    pub fn label(self: ToolChoice) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?ToolChoice {
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "none")) return .none;
        return null;
    }
};

pub const ReasoningEffort = union(enum) {
    auto,
    named: Name,

    pub const max_name_bytes = 64;
    pub const max_options = 16;

    pub const Name = struct {
        bytes: [max_name_bytes]u8,
        len: u8,

        fn parse(raw: []const u8) ?Name {
            if (raw.len == 0 or raw.len > max_name_bytes) return null;
            for (raw) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return null;
            }

            var name = Name{
                .bytes = @as([max_name_bytes]u8, @splat(0)),
                .len = @intCast(raw.len),
            };
            @memcpy(name.bytes[0..raw.len], raw);
            return name;
        }

        fn literal(comptime raw: []const u8) Name {
            const parsed = comptime Name.parse(raw);
            if (parsed) |name| return name;
            @compileError("invalid reasoning effort literal: " ++ raw);
        }

        fn view(self: *const Name) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn literal(comptime raw: []const u8) ReasoningEffort {
        return .{ .named = Name.literal(raw) };
    }

    pub fn label(self: *const ReasoningEffort) []const u8 {
        return switch (self.*) {
            .auto => "auto",
            .named => |*name| name.view(),
        };
    }

    pub fn displayLabel(self: *const ReasoningEffort) []const u8 {
        return switch (self.*) {
            .auto => "default",
            .named => self.label(),
        };
    }

    pub fn gatewayValue(self: *const ReasoningEffort) ?[]const u8 {
        return switch (self.*) {
            .auto => null,
            .named => self.label(),
        };
    }

    pub fn parse(raw: []const u8) ?ReasoningEffort {
        if (std.ascii.eqlIgnoreCase(raw, "auto") or
            std.ascii.eqlIgnoreCase(raw, "adaptive") or
            std.ascii.eqlIgnoreCase(raw, "default")) return .auto;
        return .{ .named = Name.parse(raw) orelse return null };
    }

    pub fn parseDisplayLabel(raw: []const u8) ?ReasoningEffort {
        return parse(raw);
    }

    pub fn eql(a: ReasoningEffort, b: ReasoningEffort) bool {
        return switch (a) {
            .auto => b == .auto,
            .named => |a_name| switch (b) {
                .auto => false,
                .named => |b_name| std.mem.eql(u8, a_name.view(), b_name.view()),
            },
        };
    }

    pub fn isDefault(self: ReasoningEffort) bool {
        return self == .auto;
    }
};

pub const ToolPermissionDenialReason = enum {
    user_denied,
    auto_denied,
    review_caution,
    review_evidence_incomplete,
    review_unavailable,
    policy_denied,
    permission_required,
};

pub const ToolPermissionDecision = enum {
    once,
    always,
    deny,
    policy_denied,
    permission_required,

    pub fn isDenied(self: ToolPermissionDecision) bool {
        return switch (self) {
            .deny, .policy_denied, .permission_required => true,
            .once, .always => false,
        };
    }

    pub fn denialReason(self: ToolPermissionDecision) ?ToolPermissionDenialReason {
        return switch (self) {
            .deny => .user_denied,
            .policy_denied => .policy_denied,
            .permission_required => .permission_required,
            .once, .always => null,
        };
    }
};

pub const PermissionGrant = struct {
    tool_name: []u8,
    target_path: []u8,
    shell_epoch: u64,
};

pub const PermissionAction = enum {
    allow,
    ask,
    deny,
};

pub const PermissionRule = struct {
    permission: []u8,
    pattern: []u8,
    action: PermissionAction,
};

pub const PermissionRuleSet = struct {
    rules: []PermissionRule = &.{},

    pub fn deinit(self: *PermissionRuleSet, alloc: std.mem.Allocator) void {
        freePermissionRuleSlice(alloc, self.rules);
        self.* = .{};
    }
};

pub const ToolActivityKind = enum {
    read,
    list,
    write,
    edit,
    open,
    command,
    subagent,
    ask,
    mcp,
};

pub const QuestionOption = struct {
    label: []const u8,
    description: ?[]const u8 = null,
};

pub const QuestionBatchEntry = struct {
    question: []const u8,
    markdown: bool = false,
    options: []const QuestionOption,
    submission: enum { none, input, choice } = .none,
};

pub const QuestionAnswer = struct {
    question: []const u8 = "",
    answer: []const u8,
};

pub const ResolveMode = enum {
    existing,
    create,
};

pub fn freeHistoryTurn(alloc: std.mem.Allocator, turn: HistoryTurn) void {
    switch (turn) {
        .compacted_summary => |entry| {
            alloc.free(entry.summary);
            freeCompletedToolNames(alloc, entry.root_user_messages);
            freePermissionFeedback(alloc, entry.permission_feedback);
        },
        .assistant => |entry| {
            freeUserTurn(alloc, entry.user);
            alloc.free(entry.assistant);
            if (entry.provider_replay) |replay| freeProviderReplay(alloc, replay);
            freeExecutionMemory(alloc, entry.execution);
            if (entry.saved_execution) |saved| freeExecutionMemory(alloc, saved);
        },
        .interrupted => |entry| {
            freeUserTurn(alloc, entry.user);
            if (entry.assistant) |assistant| alloc.free(assistant);
            if (entry.tool_call) |tool_call| freeToolCall(alloc, tool_call);
            freeCompletedToolNames(alloc, entry.completed_tool_names);
            freeExecutionMemory(alloc, entry.execution);
            if (entry.saved_execution) |saved| freeExecutionMemory(alloc, saved);
            if (entry.cancelled_command) |presentation| {
                freeCancelledCommandPresentation(alloc, presentation);
            }
            if (entry.cancelled_wait) |presentation| freeCancelledWaitPresentation(alloc, presentation);
        },
    }
}

pub fn savedHistoryTurn(turn: HistoryTurn) HistoryTurn {
    var saved = turn;
    switch (saved) {
        .assistant => |*entry| if (entry.saved_execution) |whole| {
            entry.execution = whole;
            entry.saved_execution = null;
        },
        .interrupted => |*entry| if (entry.saved_execution) |whole| {
            entry.execution = whole;
            entry.saved_execution = null;
        },
        .compacted_summary => {},
    }
    return saved;
}

pub fn dropSavedExecution(alloc: std.mem.Allocator, turn: *HistoryTurn) void {
    const saved = switch (turn.*) {
        .assistant => |*entry| &entry.saved_execution,
        .interrupted => |*entry| &entry.saved_execution,
        .compacted_summary => return,
    };
    if (saved.*) |whole| freeExecutionMemory(alloc, whole);
    saved.* = null;
}

pub fn freeHistoryTurnSlice(alloc: std.mem.Allocator, turns: []HistoryTurn) void {
    for (turns) |turn| {
        freeHistoryTurn(alloc, turn);
    }
    alloc.free(turns);
}

pub fn freeFinishedPrompt(alloc: std.mem.Allocator, finished: FinishedPrompt) void {
    freeHistoryTurn(alloc, finished.turn);
    if (finished.presentation_text) |text| alloc.free(text);
    if (finished.snapshot_file_ownership) |ownership| ownership.release();
}

pub fn dupeHistoryTurn(alloc: std.mem.Allocator, turn: HistoryTurn) !HistoryTurn {
    return switch (turn) {
        .compacted_summary => |entry| blk: {
            const summary = try alloc.dupe(u8, entry.summary);
            errdefer alloc.free(summary);
            const root_user_messages = try dupeCompletedToolNames(
                alloc,
                entry.root_user_messages,
            );
            errdefer freeCompletedToolNames(alloc, root_user_messages);
            const permission_feedback = try dupePermissionFeedback(
                alloc,
                entry.permission_feedback,
            );
            break :blk .{ .compacted_summary = .{
                .summary = summary,
                .removed_turn_count = entry.removed_turn_count,
                .compaction_count = entry.compaction_count,
                .root_user_messages = root_user_messages,
                .root_user_messages_complete = entry.root_user_messages_complete,
                .permission_feedback = permission_feedback,
                .permission_feedback_complete = entry.permission_feedback_complete,
                .kept_turns = entry.kept_turns,
            } };
        },
        .assistant => |entry| blk: {
            const user = try dupeUserTurn(alloc, entry.user);
            errdefer freeUserTurn(alloc, user);

            const assistant = try alloc.dupe(u8, entry.assistant);
            errdefer alloc.free(assistant);

            const execution = try dupeExecutionMemory(alloc, entry.execution);
            errdefer freeExecutionMemory(alloc, execution);
            const saved_execution = if (entry.saved_execution) |saved| try dupeExecutionMemory(alloc, saved) else null;
            errdefer if (saved_execution) |saved| freeExecutionMemory(alloc, saved);
            const replay = if (entry.provider_replay) |value| try dupeProviderReplay(alloc, value) else null;
            break :blk .{ .assistant = .{
                .user = user,
                .assistant = assistant,
                .execution = execution,
                .provider_replay = replay,
                .saved_execution = saved_execution,
            } };
        },
        .interrupted => |entry| blk: {
            const user = try dupeUserTurn(alloc, entry.user);
            errdefer freeUserTurn(alloc, user);

            const assistant = if (entry.assistant) |text| try alloc.dupe(u8, text) else null;
            errdefer if (assistant) |text| alloc.free(text);

            const tool_call = if (entry.tool_call) |call| try dupeToolCall(alloc, call) else null;
            errdefer if (tool_call) |call| freeToolCall(alloc, call);

            const completed_tool_names = try dupeCompletedToolNames(alloc, entry.completed_tool_names);
            errdefer freeCompletedToolNames(alloc, completed_tool_names);

            const cancelled_command = if (entry.cancelled_command) |presentation|
                try dupeCancelledCommandPresentation(alloc, presentation)
            else
                null;
            errdefer if (cancelled_command) |presentation| {
                freeCancelledCommandPresentation(alloc, presentation);
            };

            const cancelled_wait = if (entry.cancelled_wait) |presentation|
                try dupeCancelledWaitPresentation(alloc, presentation)
            else
                null;
            errdefer if (cancelled_wait) |presentation| freeCancelledWaitPresentation(alloc, presentation);

            const execution = try dupeExecutionMemory(alloc, entry.execution);
            errdefer freeExecutionMemory(alloc, execution);
            const saved_execution = if (entry.saved_execution) |saved| try dupeExecutionMemory(alloc, saved) else null;

            break :blk .{ .interrupted = .{
                .user = user,
                .assistant = assistant,
                .tool_call = tool_call,
                .completed_tool_names = completed_tool_names,
                .execution = execution,
                .cancelled_command = cancelled_command,
                .cancelled_wait = cancelled_wait,
                .terminal_reason = entry.terminal_reason,
                .cancellation_origin = entry.cancellation_origin,
                .stopped_by_exit = entry.stopped_by_exit,
                .yielded = entry.yielded,
                .saved_execution = saved_execution,
            } };
        },
    };
}

pub fn dupeCancelledCommandPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledCommandPresentation,
) !CancelledCommandPresentation {
    const output_replay = if (presentation.output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    return .{
        .output_replay = output_replay,
        .command_artifact_handle = if (presentation.command_artifact_handle) |handle|
            try alloc.dupe(u8, handle)
        else
            null,
    };
}

pub fn freeCancelledCommandPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledCommandPresentation,
) void {
    if (presentation.output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    if (presentation.command_artifact_handle) |handle| alloc.free(@constCast(handle));
}

pub fn dupeCancelledWaitPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledWaitPresentation,
) !CancelledWaitPresentation {
    return .{ .waited_for = if (presentation.waited_for) |names| try alloc.dupe(u8, names) else null };
}

pub fn freeCancelledWaitPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledWaitPresentation,
) void {
    if (presentation.waited_for) |names| alloc.free(@constCast(names));
}

pub fn dupeFinishedPrompt(alloc: std.mem.Allocator, finished: FinishedPrompt) !FinishedPrompt {
    const turn = try dupeHistoryTurn(alloc, finished.turn);
    errdefer freeHistoryTurn(alloc, turn);
    const presentation_text = if (finished.presentation_text) |text| try alloc.dupe(u8, text) else null;
    if (finished.snapshot_file_ownership) |ownership| ownership.retain();
    return .{
        .turn = turn,
        .presentation_text = presentation_text,
        .summary = finished.summary,
        .terminal_projection = finished.terminal_projection,
        .terminal_outcome = finished.terminal_outcome,
        .snapshot_file_ownership = finished.snapshot_file_ownership,
        .capture_turn = finished.capture_turn,
    };
}

pub fn dupeCompletedToolNames(alloc: std.mem.Allocator, items: []const []u8) ![][]u8 {
    if (items.len == 0) return &.{};

    const copy = try alloc.alloc([]u8, items.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            alloc.free(copy[i]);
        }
    }

    for (items, 0..) |item, i| {
        copy[i] = try alloc.dupe(u8, item);
        copied += 1;
    }
    return copy;
}

pub fn freeCompletedToolNames(alloc: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| alloc.free(item);
    if (items.len > 0) alloc.free(items);
}

pub fn dupeExecutionMemory(alloc: std.mem.Allocator, memory: ExecutionMemory) !ExecutionMemory {
    const tool_steps = try dupeToolExecutionSteps(alloc, memory.tool_steps);
    errdefer freeToolExecutionSteps(alloc, tool_steps);
    const files = try dupeFileEvidenceSlice(alloc, memory.files);
    errdefer freeFileEvidenceSlice(alloc, files);
    const steering = try dupePersistedSteering(alloc, memory.steering);
    errdefer freePersistedSteering(alloc, steering);
    const context_notes = try dupePersistedContextNotes(alloc, memory.context_notes);
    errdefer freePersistedContextNotes(alloc, context_notes);
    const runtime_context = if (memory.runtime_context) |texts| try dupeRuntimeContext(alloc, texts) else null;
    errdefer if (runtime_context) |texts| freeRuntimeContext(alloc, texts);
    const toolbox_menu: ?SavedToolboxMenu = if (memory.toolbox_menu) |menu|
        .{ .text = try alloc.dupe(u8, menu.text), .entries_hash = menu.entries_hash }
    else
        null;
    errdefer if (toolbox_menu) |menu| alloc.free(menu.text);
    const model_calls = try dupeModelCallRecords(alloc, memory.model_calls);
    errdefer freeModelCallRecords(alloc, model_calls);
    const bridge_calls = try dupeBridgeCallRecords(alloc, memory.bridge_calls);
    return .{
        .tool_steps = tool_steps,
        .files = files,
        .steering = steering,
        .context_notes = context_notes,
        .runtime_context = runtime_context,
        .toolbox_menu = toolbox_menu,
        .toolbox_noted = memory.toolbox_noted,
        .turn_effort = memory.turn_effort,
        .effort_update = memory.effort_update,
        .turn_summary = memory.turn_summary,
        .model_calls = model_calls,
        .bridge_calls = bridge_calls,
    };
}

pub fn freeExecutionMemory(alloc: std.mem.Allocator, memory: ExecutionMemory) void {
    freeBridgeCallRecords(alloc, memory.bridge_calls);
    freeModelCallRecords(alloc, memory.model_calls);
    freeToolExecutionSteps(alloc, memory.tool_steps);
    freeFileEvidenceSlice(alloc, memory.files);
    freePersistedSteering(alloc, memory.steering);
    freePersistedContextNotes(alloc, memory.context_notes);
    if (memory.runtime_context) |texts| freeRuntimeContext(alloc, texts);
    if (memory.toolbox_menu) |menu| alloc.free(menu.text);
}

pub fn dupeRuntimeContext(alloc: std.mem.Allocator, texts: []const []const u8) ![][]u8 {
    const copies = try alloc.alloc([]u8, texts.len);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |text| alloc.free(text);
        alloc.free(copies);
    }
    for (texts, copies) |text, *copy| {
        copy.* = try alloc.dupe(u8, text);
        initialized += 1;
    }
    return copies;
}

pub fn freeRuntimeContext(alloc: std.mem.Allocator, texts: []const []u8) void {
    for (texts) |text| alloc.free(text);
    alloc.free(texts);
}

fn dupePersistedContextNotes(
    alloc: std.mem.Allocator,
    notes: []const PersistedContextNote,
) ![]PersistedContextNote {
    if (notes.len == 0) return &.{};
    const copy = try alloc.alloc(PersistedContextNote, notes.len);
    errdefer alloc.free(copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |item| freePersistedContextNote(alloc, item);
    for (notes, copy) |item, *dest| {
        const text = try alloc.dupe(u8, item.text);
        errdefer alloc.free(text);
        dest.* = .{
            .text = text,
            .after_tool_step_count = item.after_tool_step_count,
            .sources = try dupeNoteSources(alloc, item.sources),
        };
        copied += 1;
    }
    return copy;
}

pub fn dupeNoteSources(alloc: std.mem.Allocator, sources: []const ContextNoteSource) ![]ContextNoteSource {
    if (sources.len == 0) return &.{};
    const copy = try alloc.alloc(ContextNoteSource, sources.len);
    errdefer alloc.free(copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |source| alloc.free(source.path);
    for (sources, copy) |source, *dest| {
        dest.* = .{ .path = try alloc.dupe(u8, source.path), .stamp = source.stamp };
        copied += 1;
    }
    return copy;
}

pub fn freeNoteSources(alloc: std.mem.Allocator, sources: []const ContextNoteSource) void {
    for (sources) |source| alloc.free(source.path);
    if (sources.len > 0) alloc.free(sources);
}

pub fn freePersistedContextNotes(alloc: std.mem.Allocator, notes: []PersistedContextNote) void {
    for (notes) |item| freePersistedContextNote(alloc, item);
    if (notes.len > 0) alloc.free(notes);
}

pub fn freePersistedContextNote(alloc: std.mem.Allocator, note: PersistedContextNote) void {
    alloc.free(note.text);
    freeNoteSources(alloc, note.sources);
}

pub fn dupePersistedSteering(
    alloc: std.mem.Allocator,
    steering: []const PersistedSteering,
) ![]PersistedSteering {
    if (steering.len == 0) return &.{};
    const copy = try alloc.alloc(PersistedSteering, steering.len);
    errdefer alloc.free(copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |item| {
        alloc.free(item.text);
        if (item.assistant_prefix) |prefix| alloc.free(prefix);
    };
    for (steering, copy) |item, *dest| {
        const text = try alloc.dupe(u8, item.text);
        errdefer alloc.free(text);
        const assistant_prefix = if (item.assistant_prefix) |prefix|
            try alloc.dupe(u8, prefix)
        else
            null;
        errdefer if (assistant_prefix) |prefix| alloc.free(prefix);
        dest.* = .{
            .text = text,
            .assistant_prefix = assistant_prefix,
            .after_tool_step_count = item.after_tool_step_count,
            .input_id = item.input_id,
        };
        copied += 1;
    }
    return copy;
}

pub fn freePersistedSteering(alloc: std.mem.Allocator, steering: []PersistedSteering) void {
    for (steering) |item| {
        alloc.free(item.text);
        if (item.assistant_prefix) |prefix| alloc.free(prefix);
    }
    if (steering.len > 0) alloc.free(steering);
}

pub fn dupeToolExecutionSteps(alloc: std.mem.Allocator, steps: []const ToolExecutionStep) ![]ToolExecutionStep {
    if (steps.len == 0) return &.{};

    const copy = try alloc.alloc(ToolExecutionStep, steps.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeToolExecutionStep(alloc, copy[i]);
    }

    for (steps, 0..) |step, i| {
        copy[i] = try dupeToolExecutionStep(alloc, step);
        copied += 1;
    }
    return copy;
}

pub fn freeToolExecutionSteps(alloc: std.mem.Allocator, steps: []ToolExecutionStep) void {
    for (steps) |step| freeToolExecutionStep(alloc, step);
    if (steps.len > 0) alloc.free(steps);
}

fn dupeToolExecutionStep(alloc: std.mem.Allocator, step: ToolExecutionStep) !ToolExecutionStep {
    const assistant = if (step.assistant) |text| try alloc.dupe(u8, text) else null;
    errdefer if (assistant) |text| alloc.free(text);
    const tool_calls = try dupeToolCallSlice(alloc, step.tool_calls);
    errdefer freeToolCallSlice(alloc, tool_calls);
    const tool_results = try dupePersistedToolResults(alloc, step.tool_results);
    errdefer freePersistedToolResults(alloc, tool_results);
    const replay = if (step.provider_replay) |value| try dupeProviderReplay(alloc, value) else null;

    return .{
        .assistant = assistant,
        .provider_replay = replay,
        .tool_calls = tool_calls,
        .tool_results = tool_results,
    };
}

fn freeToolExecutionStep(alloc: std.mem.Allocator, step: ToolExecutionStep) void {
    if (step.assistant) |assistant| alloc.free(assistant);
    if (step.provider_replay) |replay| freeProviderReplay(alloc, replay);
    freeToolCallSlice(alloc, step.tool_calls);
    freePersistedToolResults(alloc, step.tool_results);
}

pub fn dupeToolCallSlice(alloc: std.mem.Allocator, calls: []const ToolCall) ![]ToolCall {
    if (calls.len == 0) return &.{};

    const copy = try alloc.alloc(ToolCall, calls.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeToolCall(alloc, copy[i]);
    }

    for (calls, 0..) |call, i| {
        copy[i] = try dupeToolCall(alloc, call);
        copied += 1;
    }
    return copy;
}

pub fn freeToolCallSlice(alloc: std.mem.Allocator, calls: []ToolCall) void {
    for (calls) |call| freeToolCall(alloc, call);
    if (calls.len > 0) alloc.free(calls);
}

pub fn dupePersistedToolResults(alloc: std.mem.Allocator, results: []const PersistedToolResult) ![]PersistedToolResult {
    if (results.len == 0) return &.{};

    const copy = try alloc.alloc(PersistedToolResult, results.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freePersistedToolResult(alloc, copy[i]);
    }

    for (results, 0..) |result, i| {
        copy[i] = try dupePersistedToolResult(alloc, result);
        copied += 1;
    }
    return copy;
}

pub fn freePersistedToolResults(alloc: std.mem.Allocator, results: []PersistedToolResult) void {
    for (results) |result| freePersistedToolResult(alloc, result);
    if (results.len > 0) alloc.free(results);
}

pub fn dupeCommittedFilePresentationLines(
    alloc: std.mem.Allocator,
    lines: []const CommittedFilePresentationLine,
) ![]CommittedFilePresentationLine {
    const copy = try alloc.alloc(CommittedFilePresentationLine, lines.len);
    errdefer alloc.free(copy);
    var copied_lines: usize = 0;
    errdefer {
        for (copy[0..copied_lines]) |line| alloc.free(@constCast(line.text));
    }
    for (lines, 0..) |line, index| {
        copy[index] = .{
            .kind = line.kind,
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = try alloc.dupe(u8, line.text),
        };
        copied_lines += 1;
    }
    return copy;
}

pub fn freeCommittedFilePresentationLines(
    alloc: std.mem.Allocator,
    lines: []const CommittedFilePresentationLine,
) void {
    for (lines) |line| alloc.free(@constCast(line.text));
    if (lines.len > 0) alloc.free(@constCast(lines));
}

pub fn dupeCommittedFilePresentation(
    alloc: std.mem.Allocator,
    presentation: CommittedFilePresentation,
) !CommittedFilePresentation {
    const path = try alloc.dupe(u8, presentation.path);
    errdefer alloc.free(path);
    const lines = try dupeCommittedFilePresentationLines(alloc, presentation.lines);
    errdefer freeCommittedFilePresentationLines(alloc, lines);
    const previous_content = if (presentation.previous_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (previous_content) |content| alloc.free(content);
    const after_content = if (presentation.after_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (after_content) |content| alloc.free(content);
    const lifecycle_id: ?ToolLifecycleId = if (presentation.lifecycle_id) |id| .{
        .turn_id = id.turn_id,
        .call_id = try alloc.dupe(u8, id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    const content_handle = if (presentation.content_handle) |handle|
        try alloc.dupe(u8, handle)
    else
        null;
    errdefer if (content_handle) |handle| alloc.free(handle);
    const review_lines = if (presentation.review_lines) |rows|
        try dupeCommittedFilePresentationLines(alloc, rows)
    else
        null;
    return .{
        .path = path,
        .kind = presentation.kind,
        .lines = lines,
        .additions = presentation.additions,
        .deletions = presentation.deletions,
        .truncated = presentation.truncated,
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
        .content_handle = content_handle,
        .review_lines = review_lines,
    };
}

pub fn freeCommittedFilePresentation(
    alloc: std.mem.Allocator,
    presentation: CommittedFilePresentation,
) void {
    alloc.free(@constCast(presentation.path));
    freeCommittedFilePresentationLines(alloc, presentation.lines);
    if (presentation.previous_content) |content| alloc.free(@constCast(content));
    if (presentation.after_content) |content| alloc.free(@constCast(content));
    if (presentation.lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    if (presentation.content_handle) |handle| alloc.free(@constCast(handle));
    if (presentation.review_lines) |rows| freeCommittedFilePresentationLines(alloc, rows);
}

fn dupePersistedToolResult(alloc: std.mem.Allocator, result: PersistedToolResult) !PersistedToolResult {
    const tool_call_id = try alloc.dupe(u8, result.tool_call_id);
    errdefer alloc.free(tool_call_id);
    const tool_name = try alloc.dupe(u8, result.tool_name);
    errdefer alloc.free(tool_name);
    const output = try alloc.dupe(u8, result.output);
    errdefer alloc.free(output);
    const output_handle = if (result.output_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (output_handle) |handle| alloc.free(handle);
    const preview = if (result.preview) |text| try alloc.dupe(u8, text) else null;
    errdefer if (preview) |text| alloc.free(text);
    const permission_feedback = try dupePermissionFeedback(alloc, result.permission_feedback);
    errdefer freePermissionFeedback(alloc, permission_feedback);
    const committed_file_presentation = if (result.committed_file_presentation) |presentation|
        try dupeCommittedFilePresentation(alloc, presentation)
    else
        null;
    errdefer if (committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    const command_output_replay = if (result.command_output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    const tool_image_handle = if (result.tool_image_handle) |handle| try alloc.dupe(u8, handle) else null;
    errdefer if (tool_image_handle) |handle| alloc.free(handle);
    const opened_record = try dupeOpenedRecord(alloc, result.opened_record);
    errdefer freeOpenedRecord(alloc, opened_record);
    const display_output = if (result.display_output) |value| try alloc.dupe(u8, value) else null;
    errdefer if (display_output) |value| alloc.free(value);
    const tool_images = try dupeToolImages(alloc, result.tool_images);
    return .{
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .status = result.status,
        .output = output,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = result.output_bytes,
        .stored_output_bytes = result.stored_output_bytes,
        .truncated = result.truncated,
        .provider_native = result.provider_native,
        .review_feedback = result.review_feedback,
        .created_at_ms = result.created_at_ms,
        .permission_feedback = permission_feedback,
        .committed_file_presentation = committed_file_presentation,
        .command_output_replay = command_output_replay,
        .command_process_presentation = result.command_process_presentation,
        .terminal_action_presentation = result.terminal_action_presentation,
        .subagent_started = result.subagent_started,
        .opened_record = opened_record,
        .display_output = display_output,
    };
}

pub fn freePersistedToolResult(alloc: std.mem.Allocator, result: PersistedToolResult) void {
    alloc.free(result.tool_call_id);
    alloc.free(result.tool_name);
    alloc.free(result.output);
    freeToolImages(alloc, result.tool_images);
    if (result.tool_image_handle) |handle| alloc.free(handle);
    if (result.output_handle) |handle| alloc.free(handle);
    if (result.preview) |preview| alloc.free(preview);
    freePermissionFeedback(alloc, result.permission_feedback);
    if (result.committed_file_presentation) |presentation| {
        freeCommittedFilePresentation(alloc, presentation);
    }
    if (result.command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    freeOpenedRecord(alloc, result.opened_record);
    if (result.display_output) |value| alloc.free(value);
}

pub fn dupeCommandOutputReplay(
    alloc: std.mem.Allocator,
    replay: CommandOutputReplay,
) !CommandOutputReplay {
    return switch (replay) {
        .available => |descriptor| .{ .available = .{
            .handle = try alloc.dupe(u8, descriptor.handle),
            .framed_bytes = descriptor.framed_bytes,
        } },
        .unavailable => .unavailable,
    };
}

pub fn freeCommandOutputReplay(
    alloc: std.mem.Allocator,
    replay: CommandOutputReplay,
) void {
    switch (replay) {
        .available => |descriptor| alloc.free(@constCast(descriptor.handle)),
        .unavailable => {},
    }
}

pub fn dupePermissionFeedback(
    alloc: std.mem.Allocator,
    feedback: []const []const u8,
) ![][]u8 {
    if (feedback.len == 0) return &.{};

    const copy = try alloc.alloc([]u8, feedback.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |text| alloc.free(text);
    }
    for (feedback, 0..) |text, i| {
        copy[i] = try alloc.dupe(u8, text);
        copied += 1;
    }
    return copy;
}

pub fn freePermissionFeedback(alloc: std.mem.Allocator, feedback: [][]u8) void {
    for (feedback) |text| alloc.free(text);
    if (feedback.len > 0) alloc.free(feedback);
}

pub fn dupeFileEvidenceSlice(alloc: std.mem.Allocator, files: []const FileEvidence) ![]FileEvidence {
    if (files.len == 0) return &.{};

    const copy = try alloc.alloc(FileEvidence, files.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeFileEvidence(alloc, copy[i]);
    }

    for (files, 0..) |file, i| {
        copy[i] = try dupeFileEvidence(alloc, file);
        copied += 1;
    }
    return copy;
}

pub fn freeFileEvidenceSlice(alloc: std.mem.Allocator, files: []FileEvidence) void {
    for (files) |file| freeFileEvidence(alloc, file);
    if (files.len > 0) alloc.free(files);
}

fn dupeFileEvidence(alloc: std.mem.Allocator, file: FileEvidence) !FileEvidence {
    const path = try alloc.dupe(u8, file.path);
    errdefer alloc.free(path);
    const new_path = if (file.new_path) |value| try alloc.dupe(u8, value) else null;
    errdefer if (new_path) |value| alloc.free(value);
    const tool_call_id = try alloc.dupe(u8, file.tool_call_id);
    errdefer alloc.free(tool_call_id);
    const tool_name = try alloc.dupe(u8, file.tool_name);
    return .{
        .path = path,
        .new_path = new_path,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .action = file.action,
        .status = file.status,
        .model_view_covers_full_file = file.model_view_covers_full_file,
        .stale = file.stale,
    };
}

pub fn freeFileEvidence(alloc: std.mem.Allocator, file: FileEvidence) void {
    alloc.free(file.path);
    if (file.new_path) |new_path| alloc.free(new_path);
    alloc.free(file.tool_call_id);
    alloc.free(file.tool_name);
}

pub fn dupeToolCall(alloc: std.mem.Allocator, call: ToolCall) !ToolCall {
    const id = try alloc.dupe(u8, call.id);
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, call.name);
    errdefer alloc.free(name);
    const arguments_json = try alloc.dupe(u8, call.arguments_json);
    errdefer alloc.free(arguments_json);
    const provisional_id = if (call.provisional_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (provisional_id) |value| alloc.free(value);
    const provider_result = if (call.provider_result) |result| try alloc.dupe(u8, result) else null;
    errdefer if (provider_result) |result| alloc.free(result);
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .argument_integrity = call.argument_integrity,
        .argument_diagnostic = call.argument_diagnostic,
        .provisional_id = provisional_id,
        .provider_result = provider_result,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
    };
}

pub fn freeToolCall(alloc: std.mem.Allocator, call: ToolCall) void {
    alloc.free(call.id);
    alloc.free(call.name);
    alloc.free(call.arguments_json);
    if (call.provisional_id) |provisional_id| alloc.free(provisional_id);
    if (call.provider_result) |provider_result| alloc.free(provider_result);
}

pub fn freeUserTurn(alloc: std.mem.Allocator, user: UserTurn) void {
    alloc.free(user.text);
    freeImageAttachmentSlice(alloc, user.images);
    if (user.work_id) |work_id| alloc.free(work_id);
}

pub fn dupeUserTurn(alloc: std.mem.Allocator, user: UserTurn) !UserTurn {
    const text = try alloc.dupe(u8, user.text);
    errdefer alloc.free(text);

    const images = try dupeImageAttachmentSlice(alloc, user.images);
    errdefer freeImageAttachmentSlice(alloc, images);

    const work_id = if (user.work_id) |value| try alloc.dupe(u8, value) else null;

    return .{
        .text = text,
        .images = images,
        .work_id = work_id,
        .author = user.author,
        .sent_at_ms = user.sent_at_ms,
        .input_id = user.input_id,
    };
}

pub fn dupeImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []const ImageAttachment) ![]ImageAttachment {
    if (attachments.len == 0) return &.{};

    const copy = try alloc.alloc(ImageAttachment, attachments.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            freeImageAttachment(alloc, copy[i]);
        }
    }

    for (attachments, 0..) |attachment, i| {
        copy[i] = try dupeImageAttachment(alloc, attachment);
        copied += 1;
    }
    return copy;
}

pub fn dupeImageAttachment(alloc: std.mem.Allocator, attachment: ImageAttachment) !ImageAttachment {
    const path = try alloc.dupe(u8, attachment.path);
    errdefer alloc.free(path);

    const media_type = try alloc.dupe(u8, attachment.media_type);
    errdefer alloc.free(media_type);

    const snapshot_path = if (attachment.snapshot_path) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (snapshot_path) |value| alloc.free(value);

    const snapshot_sha256 = if (attachment.snapshot_sha256) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (snapshot_sha256) |value| alloc.free(value);

    const inline_data = if (attachment.inline_data) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (inline_data) |value| alloc.free(value);
    const source_ref = if (attachment.source_ref) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (source_ref) |value| alloc.free(value);
    const blob_path = if (attachment.blob_path) |value|
        try alloc.dupe(u8, value)
    else
        null;
    return .{
        .id = attachment.id,
        .path = path,
        .media_type = media_type,
        .snapshot_path = snapshot_path,
        .snapshot_sha256 = snapshot_sha256,
        .inline_data = inline_data,
        .source_ref = source_ref,
        .blob_path = blob_path,
    };
}

pub fn freeImageAttachment(alloc: std.mem.Allocator, attachment: ImageAttachment) void {
    alloc.free(attachment.path);
    alloc.free(attachment.media_type);
    if (attachment.snapshot_path) |path| alloc.free(path);
    if (attachment.snapshot_sha256) |sha256| alloc.free(sha256);
    if (attachment.inline_data) |data| alloc.free(data);
    if (attachment.source_ref) |source_ref| alloc.free(source_ref);
    if (attachment.blob_path) |path| alloc.free(path);
}

pub fn freeImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []ImageAttachment) void {
    if (attachments.len == 0) return;
    for (attachments) |attachment| freeImageAttachment(alloc, attachment);
    alloc.free(attachments);
}

pub fn dupePermissionGrantSlice(alloc: std.mem.Allocator, grants: []const PermissionGrant) ![]PermissionGrant {
    const copy = try alloc.alloc(PermissionGrant, grants.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            alloc.free(copy[i].tool_name);
            alloc.free(copy[i].target_path);
        }
    }

    for (grants, 0..) |grant, i| {
        const tool_name = try alloc.dupe(u8, grant.tool_name);
        errdefer alloc.free(tool_name);

        const target_path = try alloc.dupe(u8, grant.target_path);
        copy[i] = .{
            .tool_name = tool_name,
            .target_path = target_path,
            .shell_epoch = grant.shell_epoch,
        };
        copied += 1;
    }

    return copy;
}

pub fn freePermissionGrantSlice(alloc: std.mem.Allocator, grants: []PermissionGrant) void {
    for (grants) |grant| {
        alloc.free(grant.tool_name);
        alloc.free(grant.target_path);
    }
    alloc.free(grants);
}

pub fn dupePermissionRuleSlice(alloc: std.mem.Allocator, rules: []const PermissionRule) ![]PermissionRule {
    if (rules.len == 0) return &.{};

    const copy = try alloc.alloc(PermissionRule, rules.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            alloc.free(copy[i].permission);
            alloc.free(copy[i].pattern);
        }
    }

    for (rules, 0..) |rule, i| {
        const permission = try alloc.dupe(u8, rule.permission);
        errdefer alloc.free(permission);

        const pattern = try alloc.dupe(u8, rule.pattern);
        copy[i] = .{
            .permission = permission,
            .pattern = pattern,
            .action = rule.action,
        };
        copied += 1;
    }

    return copy;
}

pub fn freePermissionRuleSlice(alloc: std.mem.Allocator, rules: []PermissionRule) void {
    if (rules.len == 0) return;
    for (rules) |rule| {
        alloc.free(rule.permission);
        alloc.free(rule.pattern);
    }
    alloc.free(rules);
}

pub fn dupePermissionRuleSet(alloc: std.mem.Allocator, rules: PermissionRuleSet) !PermissionRuleSet {
    return .{
        .rules = try dupePermissionRuleSlice(alloc, rules.rules),
    };
}
