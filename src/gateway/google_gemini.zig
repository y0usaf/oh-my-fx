const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../core/shared/debug_trace.zig");
const secret = @import("../core/auth/secret.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const io_mod = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("client.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");
const gemini_errors = @import("gemini_errors.zig");
const gemini_interactions_protocol = @import("gemini_interactions_protocol.zig");
const google_gemini_models = @import("google_gemini_models.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");

const Allocator = std.mem.Allocator;

const default_base_url = "https://generativelanguage.googleapis.com";
const api_key_path = "/v1beta/interactions";
const plan_path = "/v1beta/interactions:createPerUserQuota";
const models_path = "/v1beta/models";
const models_page_size: u32 = 1000;
pub const base_url_env = "FX_TEST_GEMINI_BASE_URL";

pub const max_error_body_bytes: usize = 256 * 1024;
const connect_timeout_ms: i64 = 30_000;
const stream_stall_timeout_seconds: i64 = 3_600;
const stream_stall_timeout_ms: i64 = stream_stall_timeout_seconds * std.time.ms_per_s;

const send_buffer_bytes: usize = 8 * 1024;
const error_transfer_buffer_bytes: usize = 16 * 1024;
const stream_transfer_buffer_bytes: usize = 256 * 1024;
const max_refusal_detail_bytes: usize = 256;
const max_refusal_parse_bytes: usize = 8 * 1024;
const refused_api_key_cli_message = "Google refused this Gemini API key. Paste a valid key: fx login google --api-key.";
const refused_api_key_tui_message = "Google refused this Gemini API key. Paste a valid key: /provider google api-key";

pub const bundle_capabilities: provider_set.Bundle.Capabilities = .{ .sends_output_limit = false };

pub const agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamCompletion,
    .build_request_fn = buildRequestForProvider,
    .project_replay_fn = gemini_interactions_protocol.project_replay,
    .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
    .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
};

pub fn validApiKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

pub fn resolveThinkingLevel(
    model_id: []const u8,
    reasoning: ?types.ReasoningEffort,
) error{UnsupportedGoogleThinkingLevel}!?gemini_interactions_protocol.ThinkingLevel {
    const effort = reasoning orelse return null;
    if (effort == .auto) return null;
    return google_gemini_models.thinkingLevel(model_id, effort) orelse error.UnsupportedGoogleThinkingLevel;
}

fn unsupportedThinkingLevelMessage(
    alloc: Allocator,
    model_id: []const u8,
    effort: types.ReasoningEffort,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeUnsupportedThinkingLevelMessage(&out.writer, model_id, effort) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeUnsupportedThinkingLevelMessage(
    writer: *std.Io.Writer,
    model_id: []const u8,
    effort: types.ReasoningEffort,
) std.Io.Writer.Error!void {
    try writer.print("{s} does not support reasoning effort \"{s}\"", .{ model_id, effort.label() });
    var count: usize = 0;
    for (std.meta.tags(gemini_interactions_protocol.ThinkingLevel)) |level| {
        const parsed = types.ReasoningEffort.parse(@tagName(level)) orelse continue;
        if (google_gemini_models.thinkingLevel(model_id, parsed) == null) continue;
        try writer.writeAll(if (count == 0) "; supported levels: " else ", ");
        try writer.writeAll(@tagName(level));
        count += 1;
    }
    if (count == 0) {
        try writer.writeAll("; model has no known thinking levels");
    }
}

fn traceUnsupportedThinkingLevel(alloc: Allocator, model_id: []const u8, effort: types.ReasoningEffort) void {
    if (!debug_trace.isScopeEnabled("gateway")) return;
    const detail = unsupportedThinkingLevelMessage(alloc, model_id, effort) catch return;
    defer alloc.free(detail);
    debug_trace.logf("gateway", "google_gemini_preflight_rejected detail={s}", .{detail});
}

fn resolveThinkingLevelOrTrace(
    alloc: Allocator,
    model_id: []const u8,
    reasoning: ?types.ReasoningEffort,
) error{UnsupportedGoogleThinkingLevel}!?gemini_interactions_protocol.ThinkingLevel {
    return resolveThinkingLevel(model_id, reasoning) catch |err| {
        if (reasoning) |effort| traceUnsupportedThinkingLevel(alloc, model_id, effort);
        return err;
    };
}

pub fn buildRequest(
    alloc: Allocator,
    request: stream_provider.RequestData,
) ![]u8 {
    const thinking_level = try resolveThinkingLevelOrTrace(alloc, request.model, request.provider_options.reasoning);
    var outbound = request;
    if (thinking_level == null) outbound.provider_options.reasoning = null;
    if (outbound.max_output_tokens) |limit| {
        if (limit != 0) outbound.max_output_tokens = null;
    }
    return gemini_interactions_protocol.build_request(alloc, outbound, .{
        .provider = .google,
        .thinking_level = thinking_level,
    });
}

fn buildRequestForProvider(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.RequestData,
) anyerror![]u8 {
    return buildRequest(alloc, request);
}

fn selectBaseUrl(override_url: ?[]const u8) ![]const u8 {
    const base = if (override_url) |override| blk: {
        if (!gateway_client.isLoopbackHttpUrl(override)) return error.InvalidE2EGeminiBaseUrl;
        const uri = std.Uri.parse(override) catch return error.InvalidE2EGeminiBaseUrl;
        if (uri.query != null or uri.fragment != null) return error.InvalidE2EGeminiBaseUrl;
        break :blk override;
    } else default_base_url;
    return std.mem.trimEnd(u8, base, "/");
}

fn selectEndpointForRoute(alloc: Allocator, route: Route, override_url: ?[]const u8) ![]u8 {
    const path = switch (route) {
        .api_key => api_key_path,
        .plan => plan_path,
    };
    return std.mem.concat(alloc, u8, &.{ try selectBaseUrl(override_url), path });
}

fn selectModelsUrl(alloc: Allocator, override_url: ?[]const u8, page_token: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.print("{s}{s}?pageSize={d}", .{ try selectBaseUrl(override_url), models_path, models_page_size }) catch return error.OutOfMemory;
    if (page_token) |token| {
        out.writer.writeAll("&pageToken=") catch return error.OutOfMemory;
        for (token) |byte| {
            const unreserved = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~';
            if (unreserved) {
                out.writer.writeByte(byte) catch return error.OutOfMemory;
            } else {
                out.writer.print("%{X:0>2}", .{byte}) catch return error.OutOfMemory;
            }
        }
    }
    return out.toOwnedSlice();
}

pub fn modelsUrl(alloc: Allocator, page_token: ?[]const u8) ![]u8 {
    return selectModelsUrl(alloc, io_mod.getenv(base_url_env), page_token);
}

fn endpointForRoute(alloc: Allocator, route: Route) ![]u8 {
    return selectEndpointForRoute(alloc, route, io_mod.getenv(base_url_env));
}

pub fn interactionsEndpoint(alloc: Allocator) ![]u8 {
    return endpointForRoute(alloc, .api_key);
}

pub const max_extra_headers = 2;

pub fn extraHeaders(buf: *[max_extra_headers]std.http.Header, api_key: ?[]const u8) []std.http.Header {
    var count: usize = 0;
    buf[count] = .{ .name = "accept", .value = "text/event-stream" };
    count += 1;
    if (api_key) |key| {
        buf[count] = .{ .name = "x-goog-api-key", .value = key };
        count += 1;
    }
    return buf[0..count];
}

fn bodyStallTimeoutMs(deadline: ?std.Io.Clock.Timestamp) i64 {
    if (deadline != null) return std.math.maxInt(i64);
    if (comptime builtin.is_test) {
        if (gateway_client.test_body_stall_timeout_ms) |ms| return ms;
    }
    return stream_stall_timeout_ms;
}

pub const Route = enum {
    api_key,
    plan,
};

pub fn routeForCredential(source: ?types.CredentialSource) ?Route {
    const kind = source orelse return null;
    return switch (kind) {
        .gemini_api_key, .host_managed => .api_key,
        .google_subscription => .plan,
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .fx_login,
        .stored_key,
        .chatgpt_subscription,
        .grok_subscription,
        .configured,
        => null,
    };
}

fn validatedRoute(lease: stream_provider.CredentialLease) !Route {
    const route = routeForCredential(lease.credentialSource()) orelse return error.GeminiCredentialRequired;
    switch (route) {
        .api_key => {
            if (lease.credentialSource() == .host_managed) return .api_key;
            const key = lease.secret() orelse return error.GeminiCredentialRequired;
            if (!validApiKey(key)) return error.InvalidGeminiApiKey;
        },
        .plan => {
            const key = switch (lease) {
                .direct => |direct| direct.secret_bytes,
                .host_managed => return error.GeminiCredentialRequired,
            };
            if (!validApiKey(key)) return error.GeminiCredentialRequired;
        },
    }
    return route;
}

fn formatResetDuration(alloc: Allocator, seconds: u64) Allocator.Error![]u8 {
    if (seconds < 60) return alloc.dupe(u8, "under a minute");
    const hours = seconds / 3_600;
    const minutes = (seconds % 3_600) / 60;
    if (hours > 0 and minutes > 0) {
        return alloc.print("{d} h {d} min", .{ hours, minutes });
    }
    if (hours > 0) {
        return alloc.print("{d} h", .{hours});
    }
    return alloc.print("{d} min", .{minutes});
}

pub const HttpFailurePlan = struct {
    kind: stream_provider.FailureKind,
    daily_limit: bool = false,
    needs_account_change: bool = false,
    message: []u8,
    interactive_message: ?[]u8 = null,
    retry_after_seconds: ?u64,
};

pub fn classifyHttpFailure(
    alloc: Allocator,
    route: Route,
    status: std.http.Status,
    body: []const u8,
    retry_after_header: ?[]const u8,
    credential_secret: ?[]const u8,
) Allocator.Error!HttpFailurePlan {
    const status_code = @backingInt(status);
    const parsed_retry_after = if (retry_after_header) |raw|
        std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10) catch null
    else
        null;
    const classification = gemini_errors.classify(status_code, body, retry_after_header);
    return switch (classification) {
        .rate_limited => |limited| .{
            .kind = .rate_limited,
            .message = try alloc.print("Rate limited by Gemini; retry in {d} s.", .{limited.retry_after_s}),
            .retry_after_seconds = parsed_retry_after orelse @as(u64, limited.retry_after_s),
        },
        .daily_limit => |daily| blk: {
            const reset_s: ?u64 = if (daily.reset_after_s) |secs| @as(u64, secs) else parsed_retry_after;
            const message = try formatDailyLimitMessage(alloc, route, daily.model, reset_s, false);
            errdefer alloc.free(message);
            const interactive_message: ?[]u8 = if (route == .plan)
                try formatDailyLimitMessage(alloc, route, daily.model, reset_s, true)
            else
                null;
            break :blk .{
                .kind = .quota_exhausted,
                .daily_limit = true,
                .message = message,
                .interactive_message = interactive_message,
                .retry_after_seconds = parsed_retry_after orelse if (daily.reset_after_s) |secs| @as(u64, secs) else null,
            };
        },
        .model_unavailable => |unavail| .{
            .kind = .invalid_request,
            .message = if (unavail.model) |model|
                try alloc.print("Gemini model {s} is unavailable on this route. Switch to a supported Gemini model.", .{model})
            else
                try alloc.dupe(u8, "This Gemini model is unavailable on this route. Switch to a supported Gemini model."),
            .retry_after_seconds = parsed_retry_after,
        },
        .not_entitled => |plan| blk: {
            if (route == .api_key) {
                break :blk .{
                    .kind = .forbidden,
                    .message = try formatRefusedApiKeyMessage(alloc, status_code, body, credential_secret),
                    .retry_after_seconds = parsed_retry_after,
                };
            }
            break :blk try planRouteNotEntitledFailure(alloc, plan.upgrade_url, parsed_retry_after);
        },
        .api_key_invalid => blk: {
            if (route == .api_key) break :blk try refusedApiKeyFailure(alloc, parsed_retry_after);
            break :blk try planRouteNotEntitledFailure(alloc, gemini_errors.google_ai_plans_url, parsed_retry_after);
        },
        .server_error => .{
            .kind = stream_provider.FailureKind.fromHttpStatus(status),
            .message = try alloc.print("Gemini service error (HTTP {d}); please retry.", .{status_code}),
            .retry_after_seconds = parsed_retry_after,
        },
        .other => |other| blk: {
            const kind = stream_provider.FailureKind.fromHttpStatus(status);
            const message = if (kind == .invalid_request and
                stream_provider.isContextOverflow(.{ .kind = .invalid_request, .detail = @constCast(body) }))
                try alloc.dupe(u8, "Gemini request exceeds the context window.")
            else
                try alloc.print("Gemini request failed (HTTP {d}).", .{other.status});
            break :blk .{
                .kind = kind,
                .message = message,
                .retry_after_seconds = parsed_retry_after,
            };
        },
        .scope_missing,
        .unauthenticated,
        .client_not_authorized,
        .plan_setup_pending,
        .service_disabled,
        .project_not_allowlisted,
        .unsupported_location,
        .stateless_required,
        => try simpleFailurePlan(
            alloc,
            std.meta.activeTag(classification),
            route,
            status_code,
            body,
            parsed_retry_after,
            credential_secret,
        ),
    };
}

fn simpleFailurePlan(
    alloc: Allocator,
    tag: std.meta.Tag(gemini_errors.Classification),
    route: Route,
    status_code: u16,
    body: []const u8,
    retry_after_seconds: ?u64,
    credential_secret: ?[]const u8,
) Allocator.Error!HttpFailurePlan {
    const spec: struct {
        kind: stream_provider.FailureKind,
        message: []const u8,
        refused_on_api_key: bool = false,
    } = switch (tag) {
        .scope_missing => .{ .kind = .forbidden, .message = "Sign in with Google again.", .refused_on_api_key = true },
        .unauthenticated => .{ .kind = .unauthorized, .message = "Google authentication failed. Sign in with Google again.", .refused_on_api_key = true },
        .client_not_authorized => .{ .kind = .forbidden, .message = "Google has turned off sign-in for fx. Use a Gemini API key, or update fx." },
        .plan_setup_pending => .{ .kind = .forbidden, .message = "Google is still setting up your plan for fx. Try again in a few minutes.", .refused_on_api_key = true },
        .service_disabled => .{ .kind = .forbidden, .message = "Generative Language API is disabled for this Google project." },
        .project_not_allowlisted => .{ .kind = .provider_error, .message = "Gemini endpoint or project is not allowlisted (HTTP 404)." },
        .unsupported_location => .{ .kind = .invalid_request, .message = "Gemini API is not available in your current location." },
        .stateless_required => .{ .kind = .invalid_request, .message = "Gemini rejected stored interaction state; stateless mode is required." },
        else => unreachable,
    };
    return .{
        .kind = spec.kind,
        .message = if (spec.refused_on_api_key and route == .api_key)
            try formatRefusedApiKeyMessage(alloc, status_code, body, credential_secret)
        else
            try alloc.dupe(u8, spec.message),
        .retry_after_seconds = retry_after_seconds,
    };
}

fn planRouteNotEntitledFailure(
    alloc: Allocator,
    upgrade_url: []const u8,
    retry_after_seconds: ?u64,
) Allocator.Error!HttpFailurePlan {
    const message = try alloc.print(
        "Your Google account needs an active Google AI Ultra subscription to use your plan in fx. Upgrade to Google AI Ultra: {s}. Or use a Gemini API key: fx login google --api-key.",
        .{upgrade_url},
    );
    errdefer alloc.free(message);
    const interactive_message = try alloc.print(
        "Your Google account needs an active Google AI Ultra subscription to use your plan in fx. Upgrade to Google AI Ultra: {s} \u{00b7} Use a Gemini API key: /provider google api-key",
        .{upgrade_url},
    );
    return .{
        .kind = .forbidden,
        .needs_account_change = true,
        .message = message,
        .interactive_message = interactive_message,
        .retry_after_seconds = retry_after_seconds,
    };
}

fn refusedApiKeyFailure(alloc: Allocator, retry_after_seconds: ?u64) Allocator.Error!HttpFailurePlan {
    const message = try alloc.dupe(u8, refused_api_key_cli_message);
    errdefer alloc.free(message);
    const interactive_message = try alloc.dupe(u8, refused_api_key_tui_message);
    return .{
        .kind = .forbidden,
        .needs_account_change = true,
        .message = message,
        .interactive_message = interactive_message,
        .retry_after_seconds = retry_after_seconds,
    };
}

fn formatRefusedApiKeyMessage(
    alloc: Allocator,
    status_code: u16,
    body: []const u8,
    credential_secret: ?[]const u8,
) Allocator.Error![]u8 {
    const detail = try extractRedactedRefusalDetail(alloc, body, credential_secret);
    defer if (detail) |text| alloc.free(text);
    if (detail) |text| {
        return alloc.print("Google refused this Gemini API key (HTTP {d}). {s}", .{ status_code, text });
    }
    return alloc.print("Google refused this Gemini API key (HTTP {d}).", .{status_code});
}

fn extractRedactedRefusalDetail(
    alloc: Allocator,
    body: []const u8,
    credential_secret: ?[]const u8,
) Allocator.Error!?[]u8 {
    const bounded = body[0..@min(body.len, max_refusal_parse_bytes)];
    const extracted = try extractErrorMessage(alloc, bounded);
    defer if (extracted) |text| alloc.free(text);
    const candidate = extracted orelse std.mem.trim(u8, bounded, " \t\r\n");
    if (candidate.len == 0) return null;
    const prefix = text_utils.utf8PrefixByBytes(candidate, max_refusal_detail_bytes);
    if (prefix.len == 0) return null;
    const owned = try alloc.dupe(u8, prefix);
    const redacted = try chat_completions_protocol.redactOwnedErrorBody(alloc, owned, credential_secret);
    if (redacted.len == 0) {
        alloc.free(redacted);
        return null;
    }
    return redacted;
}

fn extractErrorMessage(alloc: Allocator, body: []const u8) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const err_val = parsed.value.object.get("error") orelse return null;
    if (err_val != .object) return null;
    const msg_val = err_val.object.get("message") orelse return null;
    if (msg_val != .string) return null;
    const trimmed = std.mem.trim(u8, msg_val.string, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try alloc.dupe(u8, trimmed);
}

fn formatDailyLimitMessage(
    alloc: Allocator,
    route: Route,
    model: ?[]const u8,
    reset_after_s: ?u64,
    interactive: bool,
) Allocator.Error![]u8 {
    const reset_duration: ?[]u8 = if (reset_after_s) |secs| try formatResetDuration(alloc, secs) else null;
    defer if (reset_duration) |text| alloc.free(text);
    const reset_prefix = if (reset_duration != null) "; resets in " else "";
    const reset_text = reset_duration orelse "";
    const suffix = if (route == .plan and interactive)
        ". Switch models: /model \u{00b7} Use a Gemini API key: /provider google api-key"
    else if (route == .plan)
        ". Switch models or try again after reset. Or use a Gemini API key: fx login google --api-key."
    else
        ". Switch models or try again after reset.";
    return alloc.print("Daily limit reached for {s}{s}{s}{s}", .{
        model orelse "Gemini",
        reset_prefix,
        reset_text,
        suffix,
    });
}

fn streamCompletion(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.ModelRequest,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    _ = validatedRoute(request.credential) catch |err| return stream_provider.failResult(err);
    _ = resolveThinkingLevelOrTrace(alloc, request.model, request.provider_options.reasoning) catch |err| {
        return stream_provider.failResult(err);
    };
    const payload = request.prepared_request_body orelse
        try buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);

    var result = streamPrepared(alloc, request, payload) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
        if (requestDeadlineExpired(request)) return stream_provider.failResult(error.Timeout);
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        return err;
    };
    if (requestDeadlineExpired(request)) {
        result.deinit(alloc);
        return stream_provider.failResult(error.Timeout);
    }
    return result;
}

fn requestDeadlineExpired(request: stream_provider.ModelRequest) bool {
    const deadline = request.deadline orelse return false;
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    return !std.Io.Clock.Timestamp.compare(now, .lt, deadline);
}

pub fn streamPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    const route = validatedRoute(request.credential) catch |err| return stream_provider.failResult(err);
    const request_endpoint = endpointForRoute(alloc, route) catch |err| return stream_provider.failResult(err);
    defer alloc.free(request_endpoint);
    const uri = try std.Uri.parse(request_endpoint);

    const authorization: ?[]u8 = if (route == .plan)
        try alloc.print("Bearer {s}", .{request.credential.direct.secret_bytes})
    else
        null;
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);

    var extra_headers_buf: [max_extra_headers]std.http.Header = undefined;
    const api_key: ?[]const u8 = if (route == .api_key) request.credential.secret() else null;
    const extra_headers = extraHeaders(&extra_headers_buf, api_key);

    var connect_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(connect_timeout_ms),
    });
    if (request.deadline) |deadline| {
        if (std.Io.Clock.Timestamp.compare(deadline, .lt, connect_deadline)) {
            connect_deadline = deadline;
        }
    }
    try request.admission.admit();
    var opened = try gateway_client.openBoundedPost(request.cancel_flag, connect_deadline, .{
        .uri = uri,
        .authorization = authorization,
        .extra_headers = extra_headers,
    });
    defer opened.deinit();
    const http_request = &opened.request;
    var watch: gateway_client.ConnectionWatch = .init(.{
        .patient = true,
        .stall_timeout_ms = bodyStallTimeoutMs(request.deadline),
    });
    defer watch.stop();
    if (http_request.connection) |connection| {
        try watch.start(request.cancel_flag, request.deadline, connection.stream_writer.stream);
    }
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [send_buffer_bytes]u8 = undefined;
    request.delivery.markPossiblySent();
    var body_writer = try http_request.sendBodyUnflushed(&send_buffer);
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    if (http_request.connection) |connection| try connection.flush();
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    if (watch.armHead()) |err| return err;
    var response = http_request.receiveHead(&.{}) catch |err| return watch.failure(err);
    if (watch.commitHead()) |err| return err;

    if (response.head.status != .ok) {
        const retry_after = gateway_client.retryAfterSeconds(response.head);
        var retry_after_buf: [32]u8 = undefined;
        const retry_after_str: ?[]const u8 = if (retry_after) |secs|
            std.mem.print(&retry_after_buf, "{d}", .{secs}) catch null
        else
            null;
        var transfer: [error_transfer_buffer_bytes]u8 = undefined;
        const reader = response.reader(&transfer);
        const body: ?[]u8 = reader.allocRemaining(alloc, .limited(max_error_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => null,
            else => return watch.failure(err),
        };
        defer if (body) |bytes| alloc.free(bytes);
        const plan = try classifyHttpFailure(
            alloc,
            route,
            response.head.status,
            body orelse "",
            retry_after_str,
            request.credential.secret(),
        );
        var pending_interactive = plan.interactive_message;
        errdefer if (pending_interactive) |msg| alloc.free(msg);
        const detail = try chat_completions_protocol.redactOwnedErrorBody(
            alloc,
            plan.message,
            request.credential.secret(),
        );
        errdefer alloc.free(detail);
        const interactive_detail: ?[]u8 = if (pending_interactive) |msg| blk: {
            pending_interactive = null;
            break :blk try chat_completions_protocol.redactOwnedErrorBody(
                alloc,
                msg,
                request.credential.secret(),
            );
        } else null;
        return .{
            .failed = .{
                .kind = plan.kind,
                .daily_limit = plan.daily_limit,
                .needs_account_change = plan.needs_account_change,
                .http_status = response.head.status,
                .detail = detail,
                .interactive_detail = interactive_detail,
                .retry_after_seconds = plan.retry_after_seconds,
                .ownership = .owned,
            },
        };
    }

    var transfer_buffer: [stream_transfer_buffer_bytes]u8 = undefined;
    var result = gemini_interactions_protocol.consume_stream(
        alloc,
        response.reader(&transfer_buffer),
        request.data(),
        .{},
        request.events,
        request.cancel_flag,
        watch.progress(),
    ) catch |err| return watch.failure(err);
    if (watch.finish()) |err| {
        result.deinit(alloc);
        return err;
    }
    if (result == .failed) {
        if (result.failed.detail) |detail| {
            result.failed.detail = null;
            result.failed.detail = chat_completions_protocol.redactOwnedErrorBody(
                alloc,
                detail,
                request.credential.secret(),
            ) catch |err| {
                result.deinit(alloc);
                return err;
            };
        }
    }
    return result;
}

const CapturedRequest = struct {
    method: []u8 = &.{},
    target: []u8 = &.{},
    headers_raw: []u8 = &.{},
    body: []u8 = &.{},

    fn deinit(self: *CapturedRequest, alloc: Allocator) void {
        alloc.free(self.method);
        alloc.free(self.target);
        alloc.free(self.headers_raw);
        alloc.free(self.body);
        self.* = .{};
    }

    fn headerValue(self: *const CapturedRequest, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.headers_raw, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }
};
