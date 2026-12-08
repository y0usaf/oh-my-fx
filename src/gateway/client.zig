const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const testing_listener = @import("../core/shared/testing_listener.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const secret = @import("../core/auth/secret.zig");
const oauth_transport = @import("../core/auth/oauth_transport.zig");
const agent_stream_provider = @import("../core/agent/stream_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const local_address = @import("../core/shared/local_address.zig");
const http_pool = @import("../core/shared/http_pool.zig");
const http_decompress = @import("../core/shared/http_decompress.zig");
const tls_roots = @import("../core/shared/tls_roots.zig");
const net_proxy = @import("../core/shared/net_proxy.zig");
const input_loop_guard = @import("../core/shared/input_loop_guard.zig");
const io_mod = @import("../core/shared/io.zig");
const select_watch = @import("../core/shared/select_watch.zig");
const mem_utils = @import("../core/shared/mem_utils.zig");
const types = @import("../core/shared/types.zig");
const atomic_value = @import("../core/mcp/atomic_value.zig");
const json_comparison = @import("../core/shared/json_comparison.zig");
const sse = @import("sse.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const request_deadlines = @import("request_deadlines.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const host_stream_provider = @import("host_stream_provider.zig");
const open_job = @import("../core/shared/open_job.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const durable_model = @import("../core/shared/durable_model.zig");
const gateway_base_url = @import("../core/shared/gateway_base_url.zig");

pub fn isRetryableGatewayError(err: anyerror) bool {
    return err == error.HttpConnectionClosing or
        err == error.ConnectionResetByPeer or
        err == error.SocketUnconnected or
        err == error.ConnectionTimedOut or
        err == error.LocalAddressGone;
}

pub fn networkFailureEvidence(
    err: anyerror,
    delivery: DeliveryCertainty.State,
) ?agent_stream_provider.NetworkFailureEvidence {
    const cause = networkFailureCause(err) orelse return null;
    return .{ .cause = cause, .delivery = delivery };
}

pub fn networkFailureCause(err: anyerror) ?agent_stream_provider.NetworkFailureCause {
    return if (err == error.StreamStalled)
        .stream_stalled
    else if (isConnectivityFailure(err))
        .connectivity_lost
    else if (isUnreadableReply(err))
        .unreadable_reply
    else if (err == error.Unexpected)
        .unnamed_os_error
    else if (isRetryableAgentNetworkError(err))
        .transport_interrupted
    else
        null;
}

pub fn isConnectivityFailure(err: anyerror) bool {
    return err == error.UnknownHostName or
        err == error.NameServerFailure or
        err == error.NoAddressReturned or
        err == error.DetectingNetworkConfigurationFailed or
        err == error.AddressUnavailable or
        err == error.ConnectionRefused or
        err == error.ConnectionTimedOut or
        err == error.ConnectionSetupTimedOut or
        err == error.HostUnreachable or
        err == error.NetworkUnreachable or
        err == error.NetworkDown;
}

fn isRetryableAgentNetworkError(err: anyerror) bool {
    return err == error.TlsInitializationFailed or
        err == error.ProxyConnectFailed or
        err == error.ConnectionSetupTimedOut or
        err == error.UnknownHostName or
        err == error.NameServerFailure or
        err == error.NoAddressReturned or
        err == error.DetectingNetworkConfigurationFailed or
        err == error.AddressUnavailable or
        err == error.ConnectionRefused or
        err == error.HostUnreachable or
        err == error.NetworkUnreachable or
        err == error.NetworkDown or
        err == error.Timeout or
        err == error.WouldBlock or
        err == error.WriteFailed or
        err == error.ReadFailed or
        isRetryableGatewayError(err);
}

fn isUnreadableReply(err: anyerror) bool {
    return err == error.MalformedGatewaySseEvent or
        err == error.MalformedOpenAICodexSseEvent or
        err == error.MalformedXaiGrokSseEvent or
        err == error.MalformedChatCompletionsChunk or
        err == error.MalformedResponsesEvent or
        err == error.MalformedMessagesEvent;
}

fn connectedIoFailure(
    cancelled: bool,
    transport_error: anyerror,
) anyerror {
    if (cancelled) return error.Cancelled;
    return transport_error;
}

fn connectedIoFailureWithWatch(
    watch: ?*ConnectedRequestWatch,
    cancelled: bool,
    transport_error: anyerror,
) anyerror {
    const mapped = connectedIoFailure(cancelled, transport_error);
    return if (watch) |state| state.finish_error(mapped) else mapped;
}

const HttpResult = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *HttpResult, alloc: std.mem.Allocator) void {
        alloc.free(self.body);
        self.* = undefined;
    }
};

pub const PostResult = HttpResult;
pub const GetResult = HttpResult;

pub const GatewayJsonResult = union(enum) {
    success: []u8,
    http_status: std.http.Status,

    fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        switch (self.*) {
            .success => |body| alloc.free(body),
            .http_status => {},
        }
        self.* = undefined;
    }
};

pub const StreamCallback = agent_stream_provider.StreamCallback;
pub const ToolStartCallback = agent_stream_provider.ToolStartCallback;
pub const ToolInputProgressCallback = agent_stream_provider.ToolInputProgressCallback;

const gateway_retry_base_delay_ns: u64 = 150 * std.time.ns_per_ms;
const pool_drain_budget_ms: i64 = 2_000;
const gateway_connection_setup_timeout_ms: i64 = 30_000;
const gateway_retry_after_max_ns: u64 = 5 * std.time.ns_per_s;
const gateway_transfer_buffer_bytes: usize = 256 * 1024;
const provider_failure_detail_max_bytes: usize = 600;
const max_sse_event_line_bytes: usize = 32 * 1024 * 1024;
const e2e_gateway_chat_url_env = "FX_TEST_GATEWAY_CHAT_URL";
const e2e_gateway_models_url_env = "FX_TEST_GATEWAY_MODELS_URL";
const e2e_gateway_credits_url_env = "FX_TEST_GATEWAY_CREDITS_URL";
const default_gateway_base_url = "https://ai-gateway.vercel.sh";
pub const vercel_ai_gateway_team_header = "x-vercel-ai-gateway-team";
pub const vercel_gateway_extended_time_header = "x-vercel-gateway-extended-time";
pub const vercel_gateway_extended_time_value = "true";
pub const user_agent = "fx/" ++ build_options.app_version;
var resolved_model_trace_emitted = std.atomic.Value(bool).init(false);
var test_cancel_watcher_spawn_error: ?anyerror = null;
var test_cancel_watcher_poll_ms: ?i64 = null;
var test_cancel_watcher_waiting: ?*std.Io.Event = null;
var test_open_poll_ms: ?i64 = null;
var test_open_waits_while_running: std.atomic.Value(u32) = .init(0);
const test_open_wait_limit_ms: i64 = 3_000;

pub const StreamResult = struct {
    status: std.http.Status,
    completion: types.ModelCompletion = .{},
    err_body: ?[]u8 = null,
    retry_after_seconds: ?u64 = null,

    pub fn deinit(self: *StreamResult, alloc: std.mem.Allocator) void {
        if (self.err_body) |body| alloc.free(body);
        deinitGatewayCompletion(alloc, &self.completion);
        const status = self.status;
        self.* = .{ .status = status };
    }
};

pub const ProviderAttemptOwner = enum {
    transport,
    agent,
};

const usage_response_max_bytes: usize = 1024 * 1024;
const usage_request_timeout_ms: i64 = 15_000;

pub const UsageAccount = union(enum) {
    none,
    chatgpt: []const u8,
    grok: []const u8,
};

pub fn fetchUsageGet(
    alloc: std.mem.Allocator,
    bearer: []const u8,
    gateway_team: ?[]const u8,
    account: UsageAccount,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
) !GetResult {
    var operation = UsageGetOperation{
        .alloc = alloc,
        .bearer = bearer,
        .gateway_team = gateway_team,
        .account = account,
        .url = url,
    };
    return runBoundedHttpOperation(
        GetResult,
        alloc,
        cancel_flag,
        std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(usage_request_timeout_ms),
        }),
        &operation,
    );
}

pub fn fetchUsageGetThroughHost(
    alloc: std.mem.Allocator,
    transport: host_stream_provider.Transport,
    bearer: []const u8,
    gateway_team: ?[]const u8,
    account: UsageAccount,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    cooperative_pulse: ?agent_stream_provider.CooperativePulse,
) !GetResult {
    const authorization = try secret.allocPrint(alloc, "Bearer {s}", .{bearer});
    defer secret.zeroAndFree(alloc, authorization);
    var headers_buf: [5]std.http.Header = undefined;
    headers_buf[0] = .{ .name = "authorization", .value = authorization };
    const extra = usageExtraHeaders(headers_buf[1..5], gateway_team, account);
    const response = host_stream_provider.getBounded(
        alloc,
        transport,
        url,
        headers_buf[0 .. 1 + extra.len],
        usage_response_max_bytes,
        cancel_flag,
        std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(usage_request_timeout_ms),
        }),
        cooperative_pulse,
    ) catch |err| switch (err) {
        error.ResponseTooLarge => return error.UsageResponseTooLarge,
        else => return err,
    };
    return .{ .status = response.status, .body = response.body };
}

fn usageExtraHeaders(buf: *[4]std.http.Header, gateway_team: ?[]const u8, account: UsageAccount) []const std.http.Header {
    var count = gatewayModelCatalogExtraHeaders(buf, gateway_team).len;
    switch (account) {
        .none => {},
        .chatgpt => |id| {
            buf[count] = .{ .name = "chatgpt-account-id", .value = id };
            buf[count + 1] = .{ .name = "originator", .value = "fx" };
            count += 2;
        },
        .grok => |id| {
            buf[count] = .{ .name = "X-XAI-Token-Auth", .value = "xai-grok-cli" };
            buf[count + 1] = .{ .name = "x-userid", .value = id };
            buf[count + 2] = .{ .name = "x-grok-client-identifier", .value = "fx" };
            count += 3;
        },
    }
    return buf[0..count];
}

const UsageGetOperation = struct {
    alloc: std.mem.Allocator,
    bearer: []const u8,
    gateway_team: ?[]const u8,
    account: UsageAccount,
    url: []const u8,

    fn run(self: *@This()) !GetResult {
        const uri = try std.Uri.parse(self.url);
        const auth_header = try secret.allocPrint(self.alloc, "Bearer {s}", .{self.bearer});
        defer secret.zeroAndFree(self.alloc, auth_header);
        var extra_headers_buf: [4]std.http.Header = undefined;
        var opened = try openRequestOnJob(.GET, uri, .{
            .headers = .{
                .accept_encoding = .omit,
                .user_agent = .{ .override = user_agent },
                .authorization = .{ .override = auth_header },
            },
            .extra_headers = usageExtraHeaders(&extra_headers_buf, self.gateway_team, self.account),
            .redirect_behavior = .unhandled,
        });
        defer opened.deinit();
        const req = &opened.request;
        try req.sendBodiless();
        if (req.connection) |conn| try conn.flush();

        var response = try req.receiveHead(&.{});
        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        const body = reader.allocRemaining(
            self.alloc,
            .limited(usage_response_max_bytes),
        ) catch |err| switch (err) {
            error.StreamTooLong => return error.UsageResponseTooLarge,
            error.ReadFailed => return bodyReadError(&response),
            else => return err,
        };
        if (plainBodyCutOff(&response, body.len)) {
            self.alloc.free(body);
            return error.HttpBodyCutOff;
        }
        return .{ .status = response.head.status, .body = body };
    }
};

pub fn fetchGatewayGetResult(alloc: std.mem.Allocator, api_key: ?[]const u8, path: []const u8) !GetResult {
    var wiping: secret.Wiping = .init(alloc);
    var client = net_proxy.newClient(wiping.allocator());
    defer client.deinit();
    return fetchGatewayGet(alloc, api_key, path, &client);
}

fn fetchGatewayGet(alloc: std.mem.Allocator, api_key: ?[]const u8, path: []const u8, client: ?*std.http.Client) !GetResult {
    const default_url = try alloc.print("{s}{s}", .{ gatewayBaseUrl(), path });
    defer alloc.free(default_url);
    const url = try resolveE2eGatewayUrl(e2e_gateway_credits_url_env, default_url);

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |value| secret.zeroAndFree(alloc, value);

    var headers: std.http.Client.Request.Headers = .{};
    headers.user_agent = .{ .override = user_agent };
    if (api_key) |key| {
        auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{key});
        headers.authorization = .{ .override = auth_header.? };
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    const options: std.http.Client.FetchOptions = .{
        .location = .{ .url = url },
        .method = .GET,
        .headers = headers,
        .response_writer = &out.writer,
        .redirect_behavior = .unhandled,
    };
    const result = if (client) |own|
        try fetchWithClient(own, options)
    else
        try fetchWholeBodyOnOpenJob(options);

    return .{
        .status = result.status,
        .body = try out.toOwnedSlice(),
    };
}

pub fn fetchGatewayGetResultCancellable(
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    path: []const u8,
    cancel_flag: *std.atomic.Value(bool),
) !GetResult {
    var operation = GatewayGetOperation{ .alloc = alloc, .api_key = api_key, .path = path };
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(gateway_json_fetch_timeout_ms),
    });
    return runBoundedHttpOperation(GetResult, alloc, cancel_flag, deadline, &operation);
}

const GatewayGetOperation = struct {
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    path: []const u8,

    fn run(self: *@This()) !GetResult {
        return fetchGatewayGet(self.alloc, self.api_key, self.path, null);
    }
};

pub fn fetchGatewayJsonCancellable(
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    connected: ?*std.atomic.Value(bool),
) !GatewayJsonResult {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    const request_url = try resolveE2eGatewayUrl(e2e_gateway_models_url_env, url);
    return fetchGatewayJsonAtUrlCancellable(alloc, api_key, gateway_team, request_url, cancel_flag, gateway_json_fetch_timeout_ms, connected);
}

const gateway_json_fetch_timeout_ms: i64 = 30_000;

fn fetchGatewayJsonAtUrlCancellable(
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    timeout_ms: i64,
    connected: ?*std.atomic.Value(bool),
) !GatewayJsonResult {
    var operation = GatewayJsonFetchOperation{
        .alloc = alloc,
        .api_key = api_key,
        .gateway_team = gateway_team,
        .url = url,
        .cancel_flag = cancel_flag,
        .connected = connected,
    };
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(timeout_ms),
    });
    return runBoundedHttpOperation(GatewayJsonResult, alloc, cancel_flag, deadline, &operation);
}

const GatewayJsonFetchOperation = struct {
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    connected: ?*std.atomic.Value(bool),

    fn run(self: *@This()) !GatewayJsonResult {
        return fetchGatewayJsonAtUrlCore(
            self.alloc,
            self.api_key,
            self.gateway_team,
            self.url,
            self.cancel_flag,
            self.connected,
        );
    }
};

fn fetchGatewayJsonAtUrlCore(
    alloc: std.mem.Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    url: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    connected: ?*std.atomic.Value(bool),
) !GatewayJsonResult {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    const uri = try std.Uri.parse(url);

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |value| secret.zeroAndFree(alloc, value);

    var headers: std.http.Client.Request.Headers = .{};
    headers.user_agent = .{ .override = user_agent };
    if (api_key) |key| {
        auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{key});
        headers.authorization = .{ .override = auth_header.? };
    }
    var extra_headers_buf: [1]std.http.Header = undefined;
    const extra_headers = gatewayModelCatalogExtraHeaders(&extra_headers_buf, gateway_team);

    var opened = openRequestOnJob(.GET, uri, .{
        .headers = headers,
        .extra_headers = extra_headers,
        .redirect_behavior = .unhandled,
    }) catch |err| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        return err;
    };
    defer opened.deinit();
    const req = &opened.request;
    if (connected) |flag| flag.store(true, .release);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    var cancel_watch_done: std.Io.Event = .unset;
    const cancel_watcher = if (req.connection) |conn|
        try spawn_gateway_cancel_watcher(&cancel_watch_done, cancel_flag, null, null, conn.stream_writer.stream)
    else
        null;
    defer {
        cancel_watch_done.set(io_mod.getIo());
        if (cancel_watcher) |thread| thread.join();
    }
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    req.sendBodiless() catch |err| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        return err;
    };
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (req.connection) |conn| {
        conn.flush() catch |err| {
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            return err;
        };
    }
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    var response = req.receiveHead(&.{}) catch |err| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        return err;
    };
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (failedGatewayJsonStatus(response.head.status)) |status| return .{ .http_status = status };

    var transfer_buffer: [64 * 1024]u8 = undefined;
    const raw_reader = response.reader(&transfer_buffer);
    const body = decodeGatewayJsonBody(alloc, response.head.content_encoding, raw_reader, max_gateway_json_bytes) catch |err| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        return if (err == error.ReadFailed) bodyReadError(&response) else err;
    };
    if (cancel_flag.load(.seq_cst)) {
        alloc.free(body);
        return error.Cancelled;
    }
    if (plainBodyCutOff(&response, body.len)) {
        alloc.free(body);
        return error.HttpBodyCutOff;
    }
    return .{ .success = body };
}

const max_gateway_json_bytes: usize = 16 * 1024 * 1024;

const zstd_decompress_buffer_bytes: usize = http_decompress.zstd_decompress_buffer_bytes;

const zstd_transfer_buffer_bytes: usize = 64 * 1024;

fn decodeGatewayJsonBody(
    alloc: std.mem.Allocator,
    encoding: std.http.ContentEncoding,
    raw_reader: *std.Io.Reader,
    max_bytes: usize,
) ![]u8 {
    if (encoding == .identity) return readGatewayJsonBody(alloc, raw_reader, max_bytes);
    const decompress_buffer: []u8 = switch (encoding) {
        .identity => unreachable,
        .zstd => try alloc.alloc(u8, zstd_decompress_buffer_bytes),
        .deflate, .gzip => try alloc.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer alloc.free(decompress_buffer);

    var decompress: http_decompress.Decompress = undefined;
    const reader = http_decompress.Decompress.init(&decompress, raw_reader, decompress_buffer, encoding);
    return readGatewayJsonBody(alloc, reader, max_bytes) catch |err| {
        if (err == error.ReadFailed) {
            if (decompressError(encoding, &decompress)) |decoded| return decoded;
        }
        return err;
    };
}

fn readGatewayJsonBody(alloc: std.mem.Allocator, reader: *std.Io.Reader, max_bytes: usize) ![]u8 {
    return reader.allocRemaining(alloc, .limited(max_bytes)) catch |err| switch (err) {
        error.StreamTooLong => error.GatewayJsonResponseTooLarge,
        else => |e| e,
    };
}

fn failedGatewayJsonStatus(status: std.http.Status) ?std.http.Status {
    return if (status == .ok) null else status;
}

pub fn gatewayBaseUrl() []const u8 {
    return switch (gateway_base_url.decide(io_mod.getenv(gateway_base_url.env_name))) {
        .accepted => |url| url,
        .unset => default_gateway_base_url,
        .refused => |refusal| {
            debug_trace.logf("stream", "ignoring {s}: {s}", .{ gateway_base_url.env_name, @tagName(refusal) });
            return default_gateway_base_url;
        },
    };
}

pub fn generationBaseUrl() []const u8 {
    return std.mem.trimEnd(u8, gatewayBaseUrl(), "/");
}

pub fn isTrustedGenerationOrigin(origin: []const u8) bool {
    return std.mem.eql(u8, origin, default_gateway_base_url) or
        isLoopbackHttpUrl(origin);
}

pub fn postGatewayCompletion(
    alloc: std.mem.Allocator,
    api_key: []const u8,
    model: []const u8,
    retry_count: usize,
    chat_url: []const u8,
    payload: []const u8,
) !PostResult {
    const request_url = try resolveE2eGatewayUrl(e2e_gateway_chat_url_env, chat_url);
    var attempt: usize = 0;
    while (attempt < retry_count) : (attempt += 1) {
        debug_trace.logf("stream", "open attempt={d}/{d} url={s} payload_bytes={d}", .{ attempt + 1, retry_count, request_url, payload.len });
        var wiping: secret.Wiping = .init(alloc);
        var client = net_proxy.newClient(wiping.allocator());
        defer client.deinit();

        const auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{api_key});
        defer secret.zeroAndFree(alloc, auth_header);

        const extra_headers = [_]std.http.Header{
            .{ .name = "HTTP-Referer", .value = "https://github.com/vercel-labs/fx" },
            .{ .name = "X-Title", .value = "fx" },
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = vercel_gateway_extended_time_header, .value = vercel_gateway_extended_time_value },
            .{ .name = "ai-gateway-protocol-version", .value = "0.0.1" },
            .{ .name = "ai-language-model-specification-version", .value = "4" },
            .{ .name = "ai-language-model-id", .value = model },
            .{ .name = "ai-language-model-streaming", .value = "false" },
        };

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        const result = fetchWithClient(&client, .{
            .location = .{ .url = request_url },
            .method = .POST,
            .payload = payload,
            .redirect_behavior = .unhandled,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = .{ .override = auth_header },
                .accept_encoding = .omit,
                .user_agent = .{ .override = user_agent },
            },
            .extra_headers = &extra_headers,
            .response_writer = &out.writer,
        }) catch |err| {
            if (isRetryableGatewayError(err) and attempt + 1 < retry_count) {
                io_mod.sleep((attempt + 1) * 150 * std.time.ns_per_ms);
                continue;
            }
            return err;
        };

        if (isRetryableGatewayStatus(result.status) and attempt + 1 < retry_count) {
            const delay_ns = retryBackoffDelayNs(attempt);
            debug_trace.logf("stream", "retrying status={d} attempt={d} delay_ms={d}", .{ @backingInt(result.status), attempt + 1, delay_ns / std.time.ns_per_ms });
            io_mod.sleep(delay_ns);
            continue;
        }

        return .{
            .status = result.status,
            .body = try out.toOwnedSlice(),
        };
    }

    return error.HttpConnectionClosing;
}

pub const DeliveryCertainty = agent_stream_provider.DeliveryCertainty;

const ConnectionSetupOutcome = union(enum) {
    request_succeeded,
    request_failed: anyerror,
};

const ConnectionSetupAction = union(enum) {
    succeed,
    retry,
    fail: anyerror,
    cancelled,
};

const ConnectionSetupSnapshot = struct {
    attempt: usize,
    attempt_limit: usize,
    now: std.Io.Clock.Timestamp,
    deadline: std.Io.Clock.Timestamp,
    cancelled: bool,
    delivery: DeliveryCertainty.State,
    outcome: ConnectionSetupOutcome,
};

const ConnectionSetupDecision = struct {
    action: ConnectionSetupAction,
};

fn decideConnectionSetup(snapshot: ConnectionSetupSnapshot) ConnectionSetupDecision {
    if (snapshot.cancelled) return .{ .action = .cancelled };
    if (!std.Io.Clock.Timestamp.compare(snapshot.now, .lt, snapshot.deadline)) {
        return .{ .action = .{ .fail = error.ConnectionSetupTimedOut } };
    }

    return switch (snapshot.outcome) {
        .request_succeeded => .{ .action = .succeed },
        .request_failed => |err| if (isRetryableConnectionSetupError(err) and
            snapshot.delivery == .definitely_unsent and
            snapshot.attempt < snapshot.attempt_limit)
            .{ .action = .retry }
        else
            .{ .action = .{ .fail = err } },
    };
}

fn isRetryableConnectionSetupError(err: anyerror) bool {
    return err == error.TlsInitializationFailed or isRetryableGatewayError(err);
}

fn markPooledConnectionClosing(req: *std.http.Client.Request, request: StreamRequest) void {
    if (request.shared_pool == null) return;
    if (req.connection) |conn| conn.closing = true;
}

fn sendGatewayRequestBody(req: *std.http.Client.Request, payload: []const u8, send_buf: []u8) std.Io.Writer.Error!void {
    var body_writer = try req.sendBodyUnflushed(send_buf);
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    try req.connection.?.flush();
}

fn prepareFreshConnectionRetry(
    request: StreamRequest,
    request_url: []const u8,
    trace_ctx: debug_trace.TraceContext,
    attempt: usize,
    evidence: StaleConnectionEvidence,
) void {
    const closed = if (request.shared_pool) |pool| pool.closeIdleConnections(request_url) else 0;
    traceReusedConnectionFailure("stale_connection_retry", trace_ctx, attempt, evidence, closed);
}

fn traceReusedConnectionFailure(
    event: []const u8,
    trace_ctx: debug_trace.TraceContext,
    attempt: usize,
    evidence: StaleConnectionEvidence,
    idle_closed: usize,
) void {
    const socket_err = if (evidence.socket_error) |cause| @errorName(cause) else "none";
    switch (evidence.stage) {
        .send => debug_trace.eventfDynamic("gateway", event, trace_ctx, "attempt={d} stage=send err={s} socket_err={s} idle_closed={d}", .{
            attempt + 1,
            @errorName(evidence.transport_error),
            socket_err,
            idle_closed,
        }),
        .head => debug_trace.eventfDynamic("gateway", event, trace_ctx, "attempt={d} stage=head err={s} socket_err={s} received_bytes={d} elapsed_ms={d} idle_closed={d}", .{
            attempt + 1,
            @errorName(evidence.transport_error),
            socket_err,
            evidence.received_bytes,
            evidence.elapsed_ms,
            idle_closed,
        }),
    }
}

const StaleConnectionStage = enum { send, head };

const stale_connection_head_window_ms: i64 = 5_000;

const StaleConnectionEvidence = struct {
    stage: StaleConnectionStage,
    reused: bool,
    transport_error: anyerror,
    reported_error: anyerror,
    socket_error: ?anyerror = null,
    received_bytes: usize = 0,
    elapsed_ms: i64 = 0,
};

fn isStaleConnectionFailure(evidence: StaleConnectionEvidence) bool {
    if (!evidence.reused or evidence.reported_error != evidence.transport_error) return false;
    const peer_closed = if (evidence.socket_error) |cause| isPeerClosedError(cause) else false;
    return switch (evidence.stage) {
        .send => peer_closed,
        .head => evidence.received_bytes == 0 and
            evidence.elapsed_ms <= stale_connection_head_window_ms and
            ((evidence.transport_error == error.ReadFailed and peer_closed) or
                (evidence.transport_error == error.HttpConnectionClosing and evidence.socket_error == null)),
    };
}

fn isPeerClosedError(err: anyerror) bool {
    return err == error.ConnectionResetByPeer or err == error.SocketUnconnected;
}

const ConnectionSetupTiming = struct {
    timeout_ms: i64 = gateway_connection_setup_timeout_ms,
};

const ResponseHeadTiming = struct {
    timeout_ms: i64 = 120_000,
    patient: bool = false,
    stall_timeout_ms: i64 = 60_000,
};

const ConnectionSetupEpoch = struct {
    deadline: std.Io.Clock.Timestamp,

    fn init(timing: ConnectionSetupTiming) ConnectionSetupEpoch {
        const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        return .{
            .deadline = .{
                .clock = .awake,
                .raw = started.raw.addDuration(.fromMilliseconds(timing.timeout_ms)),
            },
        };
    }
};

const RequestOpenOverride = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        client: *std.http.Client,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
    ) anyerror!std.http.Client.Request,
};

const StreamCoreOptions = struct {
    setup_timing: ConnectionSetupTiming = .{},
    response_head_timing: ResponseHeadTiming = .{},
    request_open_override: ?RequestOpenOverride = null,
};

const ConnectedRequestWatch = struct {
    const Phase = enum(u8) {
        sending,
        awaiting_head,
        streaming,
        completed,
        timed_out,
        cancelled,
        stalled,
        address_gone,
    };

    phase: std.atomic.Value(Phase) = .init(.sending),
    response_head_deadline: std.Io.Clock.Timestamp = undefined,
    last_progress_ms: atomic_value.Value(i64) = .init(0),
    timing: ResponseHeadTiming,

    fn init(timing: ResponseHeadTiming) ConnectedRequestWatch {
        return .{ .timing = timing };
    }

    fn arm_response_head(self: *ConnectedRequestWatch) ?anyerror {
        self.response_head_deadline = std.Io.Clock.Timestamp.fromNow(
            io_mod.getIo(),
            .{
                .clock = .awake,
                .raw = .fromMilliseconds(self.timing.timeout_ms),
            },
        );
        if (self.phase.cmpxchgStrong(
            .sending,
            .awaiting_head,
            .seq_cst,
            .seq_cst,
        )) |winner| return phase_error(winner);
        return null;
    }

    fn commit_response_head(self: *ConnectedRequestWatch) ?anyerror {
        if (self.phase.cmpxchgStrong(
            .awaiting_head,
            .streaming,
            .seq_cst,
            .seq_cst,
        )) |winner| return phase_error(winner);
        self.markStreamProgress();
        return null;
    }

    fn finish(self: *ConnectedRequestWatch) ?anyerror {
        var current = self.phase.load(.seq_cst);
        while (is_active(current)) {
            if (self.phase.cmpxchgWeak(
                current,
                .completed,
                .seq_cst,
                .seq_cst,
            )) |observed| {
                current = observed;
                continue;
            }
            return null;
        }
        return phase_error(current);
    }

    fn finish_error(
        self: *ConnectedRequestWatch,
        transport_error: anyerror,
    ) anyerror {
        return self.finish() orelse transport_error;
    }

    fn win(self: *ConnectedRequestWatch, winner: Phase) bool {
        std.debug.assert(!is_active(winner));
        std.debug.assert(winner != .completed);
        var current = self.phase.load(.seq_cst);
        while (is_active(current)) {
            if (self.phase.cmpxchgWeak(
                current,
                winner,
                .seq_cst,
                .seq_cst,
            )) |observed| {
                current = observed;
                continue;
            }
            return true;
        }
        return false;
    }

    fn win_response_head_timeout(self: *ConnectedRequestWatch) bool {
        return self.phase.cmpxchgStrong(
            .awaiting_head,
            .timed_out,
            .seq_cst,
            .seq_cst,
        ) == null;
    }

    fn markStreamProgress(self: *ConnectedRequestWatch) void {
        const now_ns = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).raw.toNanoseconds();
        self.last_progress_ms.store(@intCast(@divFloor(now_ns, std.time.ns_per_ms)), .seq_cst);
    }

    fn stream_stall_expired(
        self: *const ConnectedRequestWatch,
        now: std.Io.Clock.Timestamp,
    ) bool {
        if (self.phase.load(.seq_cst) != .streaming) return false;
        const last = self.last_progress_ms.load(.seq_cst);
        if (last == 0) return false;
        const since: u64 = @intCast(@max(last, 0));
        const deadlines: request_deadlines.Deadlines = .{
            .bounds = .{ .stall_ms = boundMs(self.timing.stall_timeout_ms) },
            .wait = .streaming,
            .wait_started_ms = since,
            .last_bytes_ms = since,
        };
        return deadlines.expired(awakeMs(now)) != null;
    }

    fn boundMs(timeout_ms: i64) u64 {
        if (timeout_ms == std.math.maxInt(i64)) return request_deadlines.never;
        return @intCast(@max(timeout_ms, 0));
    }

    fn awakeMs(now: std.Io.Clock.Timestamp) u64 {
        return @intCast(@max(@divFloor(now.raw.toNanoseconds(), std.time.ns_per_ms), 0));
    }

    fn win_stall_timeout(self: *ConnectedRequestWatch) bool {
        return self.phase.cmpxchgStrong(
            .streaming,
            .stalled,
            .seq_cst,
            .seq_cst,
        ) == null;
    }

    fn response_head_expired(
        self: *ConnectedRequestWatch,
        now: std.Io.Clock.Timestamp,
    ) bool {
        if (self.timing.patient) {
            if (self.phase.load(.seq_cst) != .awaiting_head) return false;
            if (std.Io.Clock.Timestamp.compare(now, .lt, self.response_head_deadline)) return false;
            return false;
        }
        if (self.phase.load(.seq_cst) != .awaiting_head) return false;
        const bound_ms = boundMs(self.timing.timeout_ms);
        const armed_ms = awakeMs(self.response_head_deadline) -| bound_ms;
        const deadlines: request_deadlines.Deadlines = .{
            .bounds = .{ .first_response_ms = bound_ms },
            .wait = .awaiting_head,
            .wait_started_ms = armed_ms,
            .last_bytes_ms = armed_ms,
        };
        return deadlines.expired(awakeMs(now)) != null;
    }

    fn is_active(phase: Phase) bool {
        return switch (phase) {
            .sending, .awaiting_head, .streaming => true,
            .completed, .timed_out, .cancelled, .stalled, .address_gone => false,
        };
    }

    fn phase_error(phase: Phase) ?anyerror {
        return switch (phase) {
            .timed_out => error.Timeout,
            .cancelled => error.Cancelled,
            .stalled => error.StreamStalled,
            .address_gone => error.LocalAddressGone,
            .sending, .awaiting_head, .streaming, .completed => null,
        };
    }
};

const RequestOpenOperation = struct {
    client: *std.http.Client,
    pool: ?*http_pool.HttpPool,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    request_open_override: ?RequestOpenOverride,
    reused: bool = false,

    fn run(self: *@This()) anyerror!std.http.Client.Request {
        if (self.request_open_override) |request_open| {
            return request_open.run(
                request_open.ctx,
                self.client,
                self.method,
                self.uri,
                self.options,
            );
        }
        if (self.pool) |pool| {
            const opened = try pool.openRequest(self.method, self.uri, self.options);
            self.reused = opened.reused;
            return opened.request;
        }
        try tls_roots.prepareClient(self.client, self.uri);
        return net_proxy.open(self.client, self.method, self.uri, self.options);
    }
};

const OpenJob = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    pool: ?*http_pool.HttpPool,
    operation: RequestOpenOperation,
    handoff: open_job.Handoff = .{},
    finished: std.Io.Event = .unset,
    result: anyerror!std.http.Client.Request = error.ConnectionSetupTimedOut,

    fn start(
        pool: ?*http_pool.HttpPool,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
        request_open_override: ?RequestOpenOverride,
    ) !*OpenJob {
        const gpa = if (pool) |shared| shared.client.allocator else own_client_gpa;
        const job = try gpa.create(OpenJob);
        job.* = .{ .gpa = gpa, .arena = .init(gpa), .pool = pool, .operation = undefined };
        errdefer job.destroy();
        const client = if (pool) |shared| &shared.client else try createOwnClient();
        errdefer if (pool == null) destroyOwnClient(client);
        var job_options = options;
        job_options.headers = .{};
        job_options.extra_headers = &.{};
        job_options.privileged_headers = &.{};
        job.operation = .{
            .client = client,
            .pool = pool,
            .method = method,
            .uri = try dupeUri(job.arena.allocator(), uri),
            .options = job_options,
            .request_open_override = request_open_override,
        };
        beginOpenJob(pool);
        errdefer endOpenJob(pool);
        const thread = try std.Thread.spawn(.{}, run, .{job});
        thread.detach();
        return job;
    }

    fn run(self: *OpenJob) void {
        const pool = self.pool;
        self.result = self.openUnlessAbandoned();
        self.finished.set(io_mod.getIo());
        switch (self.handoff.publish()) {
            .hand_over => {},
            .close_late => {
                if (self.result) |request| {
                    var late = request;
                    late.deinit();
                    debug_trace.logf("gateway", "open_job late connection {s}", .{if (pool == null) "closed" else "released"});
                } else |err| {
                    debug_trace.logf("gateway", "open_job late open failed err={s}", .{@errorName(err)});
                }
                if (pool == null) destroyOwnClient(self.operation.client);
                self.destroy();
            },
        }
        endOpenJob(pool);
    }

    fn openUnlessAbandoned(self: *OpenJob) anyerror!std.http.Client.Request {
        const Event = union(enum) {
            request: anyerror!std.http.Client.Request,
            watch: std.Io.Cancelable!select_watch.Outcome,
        };
        const Cancel = struct {
            fn open(select: *std.Io.Select(Event), watch: *RequestGoneWatch) anyerror!std.http.Client.Request {
                watch.stop(select.io);
                var result: anyerror!std.http.Client.Request = error.Canceled;
                while (select.cancel()) |item| switch (item) {
                    .request => |late| result = late,
                    .watch => {},
                };
                return result;
            }
        };
        var watch: RequestGoneWatch = .{};
        var buffer: [2]Event = undefined;
        var select: std.Io.Select(Event) = .init(io_mod.getIo(), &buffer);
        select.concurrent(.watch, RequestGoneWatch.run, .{ &watch, select.io, RequestGone{ .handoff = &self.handoff } }) catch
            return self.operation.run();
        select.concurrent(.request, RequestOpenOperation.run, .{&self.operation}) catch {
            watch.finish(&select);
            return self.operation.run();
        };
        const event = select.await() catch return Cancel.open(&select, &watch);
        switch (event) {
            .request => |result| {
                watch.finish(&select);
                return result;
            },
            .watch => {
                debug_trace.logf("gateway", "open_job stopping its open after the request walked away", .{});
                return Cancel.open(&select, &watch);
            },
        }
    }

    fn waitForOpen(
        self: *OpenJob,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
        deadline: std.Io.Clock.Timestamp,
        cancel_flag: *std.atomic.Value(bool),
        reused: *bool,
    ) anyerror!OpenedRequest {
        const zio = io_mod.getIo();
        var task_cancelled = false;
        while (true) {
            const now = std.Io.Clock.Timestamp.now(zio, .awake);
            const stop_reason: ?anyerror = if (task_cancelled)
                error.Canceled
            else if (cancel_flag.load(.seq_cst))
                error.Cancelled
            else if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline))
                error.ConnectionSetupTimedOut
            else
                null;
            const stopped = stop_reason orelse switch (self.handoff.poll()) {
                .wait => {
                    if (builtin.is_test and !self.finished.isSet()) _ = test_open_waits_while_running.fetchAdd(1, .monotonic);
                    self.finished.waitTimeout(zio, .{ .duration = .{ .raw = .fromMilliseconds(openPollMs()), .clock = .awake } }) catch |err| switch (err) {
                        error.Timeout => {},
                        error.Canceled => task_cancelled = true,
                    };
                    continue;
                },
                .take => return self.take(uri, options, reused),
            };
            switch (self.handoff.stop()) {
                .walk_away => debug_trace.logf("gateway", "open_job walked away err={s}", .{@errorName(stopped)}),
                .close_handed => {
                    if (self.take(uri, options, reused)) |handed| {
                        var closing = handed;
                        closing.deinit();
                        debug_trace.logf("gateway", "open_job closed a handed connection err={s}", .{@errorName(stopped)});
                    } else |err| {
                        debug_trace.logf("gateway", "open_job handed open failed err={s} stopped={s}", .{ @errorName(err), @errorName(stopped) });
                    }
                },
            }
            return stopped;
        }
    }

    fn take(
        self: *OpenJob,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
        reused: *bool,
    ) anyerror!OpenedRequest {
        const own_client: ?*std.http.Client = if (self.pool == null) self.operation.client else null;
        defer self.destroy();
        var request = self.result catch |err| {
            if (own_client) |client| destroyOwnClient(client);
            return err;
        };
        request.uri = uri;
        request.headers = options.headers;
        request.extra_headers = options.extra_headers;
        request.privileged_headers = options.privileged_headers;
        reused.* = self.operation.reused;
        return .{ .request = request, .own_client = own_client };
    }

    fn destroy(self: *OpenJob) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn beginOpenJob(pool: ?*http_pool.HttpPool) void {
        if (pool) |shared| return shared.beginOpenJob();
        _ = own_client_open_jobs.fetchAdd(1, .acq_rel);
    }

    fn endOpenJob(pool: ?*http_pool.HttpPool) void {
        if (pool) |shared| return shared.endOpenJob();
        _ = own_client_open_jobs.fetchSub(1, .acq_rel);
    }
};

const open_poll_ms = 2;

fn openPollMs() i64 {
    if (builtin.is_test) {
        if (test_open_poll_ms) |ms| return ms;
    }
    return open_poll_ms;
}

const RequestGone = struct {
    handoff: *const open_job.Handoff,

    pub fn cancelled(condition: RequestGone) bool {
        return condition.handoff.abandoned();
    }

    pub fn expired(_: RequestGone, _: std.Io) bool {
        return false;
    }
};

const RequestGoneWatch = select_watch.Watch(RequestGone);

var own_client_wiping: secret.Wiping = .init(if (builtin.is_test) std.testing.allocator else std.heap.c_allocator);
const own_client_gpa = own_client_wiping.allocator();

var own_client_open_jobs: std.atomic.Value(u32) = .init(0);

fn createOwnClient() !*std.http.Client {
    const client = try own_client_gpa.create(std.http.Client);
    client.* = net_proxy.newClient(own_client_gpa);
    return client;
}

fn destroyOwnClient(client: *std.http.Client) void {
    client.deinit();
    own_client_gpa.destroy(client);
}

pub const OpenedRequest = struct {
    request: std.http.Client.Request,
    own_client: ?*std.http.Client = null,

    pub fn deinit(self: *OpenedRequest) void {
        self.request.deinit();
        if (self.own_client) |client| destroyOwnClient(client);
        self.* = undefined;
    }
};

fn dupeUri(arena: std.mem.Allocator, uri: std.Uri) !std.Uri {
    const Dupe = struct {
        fn component(alloc: std.mem.Allocator, value: std.Uri.Component) !std.Uri.Component {
            return switch (value) {
                .raw => |text| .{ .raw = try alloc.dupe(u8, text) },
                .percent_encoded => |text| .{ .percent_encoded = try alloc.dupe(u8, text) },
            };
        }
    };
    var copy = uri;
    copy.scheme = try arena.dupe(u8, uri.scheme);
    copy.path = try Dupe.component(arena, uri.path);
    inline for (.{ "user", "password", "host", "query", "fragment" }) |field| {
        if (@field(uri, field)) |value| @field(copy, field) = try Dupe.component(arena, value);
    }
    return copy;
}

fn openGatewayRequestBounded(
    pool: ?*http_pool.HttpPool,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    request_open_override: ?RequestOpenOverride,
    epoch: *ConnectionSetupEpoch,
    cancel_flag: *std.atomic.Value(bool),
    reused: *bool,
) anyerror!OpenedRequest {
    reused.* = false;
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    if (!std.Io.Clock.Timestamp.compare(now, .lt, epoch.deadline)) {
        return error.ConnectionSetupTimedOut;
    }

    if (comptime !builtin.single_threaded) {
        const job = try OpenJob.start(pool, .POST, uri, options, request_open_override);
        var opened = try job.waitForOpen(uri, options, epoch.deadline, cancel_flag, reused);
        if (cancel_flag.load(.seq_cst)) {
            opened.deinit();
            return error.Cancelled;
        }
        const result_now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        if (!std.Io.Clock.Timestamp.compare(result_now, .lt, epoch.deadline)) {
            opened.deinit();
            return error.ConnectionSetupTimedOut;
        }
        return opened;
    }
    return error.ConcurrencyUnavailable;
}

fn sleepGatewaySetupRetry(
    delay_ns: u64,
    epoch: *ConnectionSetupEpoch,
    cancel_flag: *std.atomic.Value(bool),
) anyerror!void {
    const retry_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromNanoseconds(@intCast(delay_ns)),
    });

    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        if (!std.Io.Clock.Timestamp.compare(now, .lt, epoch.deadline)) {
            return error.ConnectionSetupTimedOut;
        }
        if (!std.Io.Clock.Timestamp.compare(now, .lt, retry_deadline)) return;

        var sleep_ns: i96 = 10 * std.time.ns_per_ms;
        sleep_ns = @min(sleep_ns, now.raw.durationTo(retry_deadline.raw).toNanoseconds());
        sleep_ns = @min(sleep_ns, now.raw.durationTo(epoch.deadline.raw).toNanoseconds());
        if (sleep_ns <= 0) continue;
        try io_mod.getIo().sleep(.fromNanoseconds(sleep_ns), .awake);
    }
}

pub const StreamRequest = struct {
    api_key: ?[]const u8,
    model: []const u8,
    retry_count: usize,
    chat_url: []const u8,
    payload: []const u8,
    team: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    agent_trace: ?agent_stream_provider.AgentTrace = null,
    trace_ctx: debug_trace.TraceContext = .{},
    content_capture_limit: ?usize = null,
    delivery: ?*DeliveryCertainty = null,
    admission: ?agent_stream_provider.Admission = null,
    on_reasoning_chunk: ?StreamCallback = null,
    on_tool_input_chunk: ?StreamCallback = null,
    on_tool_input_progress: ?ToolInputProgressCallback = null,
    provider_attempt_owner: ProviderAttemptOwner = .transport,
    conversation: tool_call_ids.Conversation = .{},
    shared_pool: ?*http_pool.HttpPool = null,
};

pub fn streamGatewayCompletion(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    input_loop_guard.noteNetworkRequest("gateway_stream");
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const expected_provider_tool_name = try expectedProviderToolName(alloc, request.payload);
    return streamGatewayCompletionCore(
        alloc,
        request,
        callback_ctx,
        on_content_chunk,
        on_tool_start,
        cancel_flag,
        expected_provider_tool_name,
        true,
    );
}

pub fn streamGatewayCompletionBounded(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    input_loop_guard.noteNetworkRequest("gateway_stream");
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const expected_provider_tool_name = try expectedProviderToolName(alloc, request.payload);
    var operation = BoundedStreamingGatewayOperation{
        .alloc = alloc,
        .request = request,
        .callback_ctx = callback_ctx,
        .on_content_chunk = on_content_chunk,
        .on_tool_start = on_tool_start,
        .expected_provider_tool_name = expected_provider_tool_name,
        .cancel_flag = cancel_flag,
    };
    return runBoundedStreamOperation(alloc, cancel_flag, deadline, &operation);
}

fn expectedProviderToolName(alloc: std.mem.Allocator, payload: []const u8) !?[]const u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const tools = parsed.value.object.get("tools") orelse return null;
    if (tools != .array) return null;

    for (tools.array.items) |tool| {
        if (tool != .object) continue;
        const tool_type = tool.object.get("type") orelse continue;
        const id = tool.object.get("id") orelse continue;
        const name = tool.object.get("name") orelse continue;
        if (tool_type != .string or id != .string or name != .string) continue;
        if (std.mem.eql(u8, tool_type.string, "provider") and
            std.mem.eql(u8, id.string, "gateway.exa_search") and
            std.mem.eql(u8, name.string, "exa_search"))
        {
            return "exa_search";
        }
        if (std.mem.eql(u8, tool_type.string, "provider") and
            std.mem.eql(u8, id.string, "gateway.perplexity_search") and
            std.mem.eql(u8, name.string, "perplexity_search"))
        {
            return "perplexity_search";
        }
        if (std.mem.eql(u8, tool_type.string, "provider") and
            std.mem.eql(u8, id.string, "gateway.parallel_search") and
            std.mem.eql(u8, name.string, "parallel_search"))
        {
            return "parallel_search";
        }
    }
    return null;
}

pub fn streamGatewayRequiredToolCompletionBounded(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    return runBoundedCompletion(alloc, request, null, deadline, cancel_flag);
}

pub fn streamGatewayProviderToolCompletionBounded(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    expected_provider_tool_name: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    return runBoundedCompletion(alloc, request, expected_provider_tool_name, deadline, cancel_flag);
}

fn runBoundedCompletion(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    expected_provider_tool_name: ?[]const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) !StreamResult {
    var operation = BoundedGatewayOperation{
        .alloc = alloc,
        .request = request,
        .expected_provider_tool_name = expected_provider_tool_name,
        .cancel_flag = cancel_flag,
    };
    return runBoundedStreamOperation(alloc, cancel_flag, deadline, &operation);
}

const BoundedGatewayOperation = struct {
    alloc: std.mem.Allocator,
    request: StreamRequest,
    expected_provider_tool_name: ?[]const u8,
    cancel_flag: *std.atomic.Value(bool),

    fn run(self: *@This()) !StreamResult {
        return streamGatewayCompletionCore(
            self.alloc,
            self.request,
            @ptrCast(&bounded_stream_discard_ctx),
            discardBoundedContent,
            null,
            self.cancel_flag,
            self.expected_provider_tool_name,
            false,
        );
    }
};

const BoundedStreamingGatewayOperation = struct {
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    expected_provider_tool_name: ?[]const u8,
    cancel_flag: *std.atomic.Value(bool),

    fn run(self: *@This()) !StreamResult {
        return streamGatewayCompletionCore(
            self.alloc,
            self.request,
            self.callback_ctx,
            self.on_content_chunk,
            self.on_tool_start,
            self.cancel_flag,
            self.expected_provider_tool_name,
            true,
        );
    }
};

var bounded_stream_discard_ctx: u8 = 0;

fn discardBoundedContent(_: *anyopaque, _: []const u8) void {}

fn streamGatewayCompletionCore(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    cancel_flag: *std.atomic.Value(bool),
    expected_provider_tool_name: ?[]const u8,
    watch_connected_socket: bool,
) !StreamResult {
    return streamGatewayCompletionCoreWithOptions(
        alloc,
        request,
        callback_ctx,
        on_content_chunk,
        on_tool_start,
        cancel_flag,
        expected_provider_tool_name,
        watch_connected_socket,
        .{
            .response_head_timing = .{
                .patient = true,
                .stall_timeout_ms = agent_stream_stall_timeout_ms,
            },
        },
    );
}

const agent_stream_stall_timeout_ms: i64 = 600_000;

fn streamGatewayCompletionCoreWithOptions(
    alloc: std.mem.Allocator,
    request: StreamRequest,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    cancel_flag: *std.atomic.Value(bool),
    expected_provider_tool_name: ?[]const u8,
    watch_connected_socket: bool,
    core_options: StreamCoreOptions,
) !StreamResult {
    const model = request.model;
    const payload = request.payload;
    const retry_count = switch (request.provider_attempt_owner) {
        .agent => 1,
        .transport => request.retry_count,
    };
    const trace_ctx = request.trace_ctx;
    const request_url = try resolveE2eGatewayUrl(e2e_gateway_chat_url_env, request.chat_url);
    const uri = try std.Uri.parse(request_url);

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |value| secret.zeroAndFree(alloc, value);
    var request_headers: std.http.Client.Request.Headers = .{
        .content_type = .{ .override = "application/json" },
        .accept_encoding = .omit,
        .user_agent = .{ .override = user_agent },
    };
    if (request.api_key) |api_key| {
        auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{api_key});
        request_headers.authorization = .{ .override = auth_header.? };
    }

    var extra_headers_buf: [gateway_extra_headers_max]std.http.Header = undefined;
    const extra_headers = gatewayExtraHeaders(
        &extra_headers_buf,
        model,
        request.team,
        request.session_id,
        request.agent_trace,
    );

    if (request.admission) |admission| try admission.admit();
    var attempt: usize = 0;
    var attempt_limit = retry_count;
    var stale_retry_used = false;
    var delivery_ambiguous = false;
    var request_body_possibly_sent = false;
    var setup_epoch: ?ConnectionSetupEpoch = null;
    while (attempt < attempt_limit) : (attempt += 1) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (request.shared_pool) |pool| {
            _ = pool.clientFor(request_url);
            debug_trace.eventf("gateway", "pool_borrow", trace_ctx, "attempt={d} free_connections={d}", .{ attempt + 1, pool.freeConnectionCount() });
        }

        if (setup_epoch == null) {
            setup_epoch = ConnectionSetupEpoch.init(core_options.setup_timing);
        }
        const epoch = &setup_epoch.?;
        const setup_delivery: DeliveryCertainty.State = if (request_body_possibly_sent)
            .possibly_sent
        else if (request.delivery) |delivery|
            delivery.load()
        else
            .definitely_unsent;

        debug_trace.eventf("gateway", "before_http_open_connect", trace_ctx, "attempt={d} attempt_limit={d} retries_used={d}", .{ attempt + 1, attempt_limit, attempt });
        debug_trace.eventf("gateway", "before_request_open", trace_ctx, "attempt={d} attempt_limit={d} retries_used={d} payload_bytes={d}", .{ attempt + 1, attempt_limit, attempt, payload.len });
        var reused_connection = false;
        var opened = openGatewayRequestBounded(request.shared_pool, uri, .{
            .headers = request_headers,
            .extra_headers = extra_headers,
            .keep_alive = request.shared_pool != null,
            .redirect_behavior = .unhandled,
        }, core_options.request_open_override, epoch, cancel_flag, &reused_connection) catch |err| {
            debug_trace.eventf("gateway", "http_open_connect_error", trace_ctx, "attempt={d} err={s}", .{ attempt + 1, @errorName(err) });
            const decision = decideConnectionSetup(.{
                .attempt = attempt + 1,
                .attempt_limit = attempt_limit,
                .now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
                .deadline = epoch.deadline,
                .cancelled = cancel_flag.load(.seq_cst),
                .delivery = setup_delivery,
                .outcome = .{ .request_failed = err },
            });
            switch (decision.action) {
                .retry => {
                    sleepGatewaySetupRetry(
                        (attempt + 1) * gateway_retry_base_delay_ns,
                        epoch,
                        cancel_flag,
                    ) catch |sleep_err| return @as(anyerror!StreamResult, sleep_err);
                    continue;
                },
                .fail => |terminal_err| return @as(anyerror!StreamResult, terminal_err),
                .cancelled => return error.Cancelled,
                .succeed => unreachable,
            }
        };
        const setup_success = decideConnectionSetup(.{
            .attempt = attempt + 1,
            .attempt_limit = attempt_limit,
            .now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake),
            .deadline = epoch.deadline,
            .cancelled = cancel_flag.load(.seq_cst),
            .delivery = setup_delivery,
            .outcome = .request_succeeded,
        });
        switch (setup_success.action) {
            .succeed => {},
            .fail => |terminal_err| {
                opened.deinit();
                return @as(anyerror!StreamResult, terminal_err);
            },
            .cancelled => {
                opened.deinit();
                return error.Cancelled;
            },
            .retry => unreachable,
        }
        setup_epoch = null;
        defer opened.deinit();
        const req = &opened.request;
        debug_trace.eventf("gateway", "after_http_open_connect", trace_ctx, "attempt={d}", .{attempt + 1});
        debug_trace.eventf("gateway", "after_request_open", trace_ctx, "attempt={d}", .{attempt + 1});

        var cancel_watch_done: std.Io.Event = .unset;
        var connected_watch = ConnectedRequestWatch.init(core_options.response_head_timing);
        const cancel_watcher = if (watch_connected_socket)
            if (req.connection) |conn|
                spawn_gateway_cancel_watcher(&cancel_watch_done, cancel_flag, null, &connected_watch, conn.stream_writer.stream) catch |err| {
                    debug_trace.eventf("gateway", "cancel_watcher_spawn_error", trace_ctx, "attempt={d} err={s}", .{ attempt + 1, @errorName(err) });
                    return @as(anyerror!StreamResult, err);
                }
            else
                null
        else
            null;
        const active_connected_watch: ?*ConnectedRequestWatch = if (cancel_watcher != null)
            &connected_watch
        else
            null;
        defer {
            cancel_watch_done.set(io_mod.getIo());
            if (cancel_watcher) |thread| thread.join();
        }
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        req.transfer_encoding = .{ .content_length = payload.len };
        var send_buf: [8192]u8 = undefined;
        debug_trace.eventf("gateway", "before_request_send", trace_ctx, "attempt={d} payload_bytes={d}", .{ attempt + 1, payload.len });
        request_body_possibly_sent = true;
        if (request.delivery) |delivery| delivery.markPossiblySent();
        sendGatewayRequestBody(req, payload, &send_buf) catch |err| {
            debug_trace.eventf("gateway", "request_send_error", trace_ctx, "attempt={d} err={s}", .{ attempt + 1, @errorName(err) });
            markPooledConnectionClosing(req, request);
            const reported = connectedIoFailureWithWatch(
                active_connected_watch,
                cancel_flag.load(.seq_cst),
                err,
            );
            const evidence: StaleConnectionEvidence = .{
                .stage = .send,
                .reused = reused_connection,
                .transport_error = err,
                .reported_error = reported,
                .socket_error = req.connection.?.stream_writer.err,
            };
            if (!stale_retry_used and isStaleConnectionFailure(evidence)) {
                stale_retry_used = true;
                attempt_limit += 1;
                delivery_ambiguous = true;
                prepareFreshConnectionRetry(request, request_url, trace_ctx, attempt, evidence);
                continue;
            }
            if (reused_connection) traceReusedConnectionFailure("reused_connection_failure", trace_ctx, attempt, evidence, 0);
            return @as(anyerror!StreamResult, reported);
        };
        debug_trace.eventf("gateway", "after_request_send", trace_ctx, "attempt={d} payload_bytes={d}", .{ attempt + 1, payload.len });
        debug_trace.eventf("gateway", "after_send", trace_ctx, "attempt={d} payload_bytes={d}", .{ attempt + 1, payload.len });
        const sent_at = std.Io.Clock.Timestamp.now(io_mod.getIo(), .boot);

        if (active_connected_watch) |watch| {
            if (watch.arm_response_head()) |err| {
                markPooledConnectionClosing(req, request);
                return @as(anyerror!StreamResult, err);
            }
        }
        debug_trace.eventf("gateway", "before_receive_head", trace_ctx, "attempt={d}", .{attempt + 1});
        var response = req.receiveHead(&.{}) catch |err| {
            debug_trace.eventf("gateway", "receive_head_error", trace_ctx, "attempt={d} err={s}", .{ attempt + 1, @errorName(err) });
            const mapped = connectedIoFailureWithWatch(
                active_connected_watch,
                cancel_flag.load(.seq_cst),
                err,
            );
            if (mapped == error.Cancelled) {
                return @as(anyerror!StreamResult, mapped);
            }
            const conn = req.connection.?;
            const evidence: StaleConnectionEvidence = .{
                .stage = .head,
                .reused = reused_connection,
                .transport_error = err,
                .reported_error = mapped,
                .socket_error = conn.stream_reader.err,
                .received_bytes = req.reader.in.buffered().len +
                    if (conn.protocol == .tls) conn.stream_reader.interface.buffered().len else 0,
                .elapsed_ms = sent_at.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .boot)).raw.toMilliseconds(),
            };
            if (!stale_retry_used and isStaleConnectionFailure(evidence)) {
                stale_retry_used = true;
                attempt_limit += 1;
                delivery_ambiguous = true;
                prepareFreshConnectionRetry(request, request_url, trace_ctx, attempt, evidence);
                continue;
            }
            if (reused_connection) traceReusedConnectionFailure("reused_connection_failure", trace_ctx, attempt, evidence, 0);
            if (request.provider_attempt_owner == .transport and
                isRetryableGatewayError(mapped) and attempt + 1 < attempt_limit)
            {
                delivery_ambiguous = true;
                try sleepGatewayRetry((attempt + 1) * 150 * std.time.ns_per_ms, cancel_flag);
                continue;
            }
            return @as(anyerror!StreamResult, mapped);
        };
        if (active_connected_watch) |watch| {
            if (watch.commit_response_head()) |err| return @as(anyerror!StreamResult, err);
        }
        debug_trace.eventf("gateway", "after_receive_head", trace_ctx, "attempt={d} status={d}", .{ attempt + 1, @backingInt(response.head.status) });
        const resolved_model_seen_in_head = traceResolvedModelHeader(response.head, model, trace_ctx);

        if (response.head.status != .ok) {
            const status = response.head.status;
            if (@backingInt(status) >= 500) delivery_ambiguous = true;
            const retry_after_seconds = retryAfterSeconds(response.head);
            const retry_delay_ns = if (request.provider_attempt_owner == .transport and
                isRetryableGatewayStatus(status) and attempt + 1 < attempt_limit)
                retryDelayNsForResponse(response.head, attempt)
            else
                null;
            debug_trace.logf("stream", "http status={d} attempt={d}", .{ @backingInt(status), attempt + 1 });
            var err_out: std.Io.Writer.Allocating = .init(alloc);
            defer err_out.deinit();
            var err_buf: [4096]u8 = undefined;
            const err_reader = response.reader(&err_buf);
            _ = err_reader.streamRemaining(&err_out.writer) catch {};
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            if (retry_delay_ns) |delay_ns| {
                debug_trace.eventf("gateway", "http_status_retry", trace_ctx, "attempt={d} status={d} delay_ms={d}", .{
                    attempt + 1,
                    @backingInt(status),
                    delay_ns / std.time.ns_per_ms,
                });
                try sleepGatewayRetry(delay_ns, cancel_flag);
                continue;
            }
            return .{
                .status = status,
                .err_body = err_out.toOwnedSlice() catch null,
                .retry_after_seconds = retry_after_seconds,
                .completion = .{
                    .delivery_ambiguous = delivery_ambiguous,
                },
            };
        }

        var transfer_buf: [gateway_transfer_buffer_bytes]u8 = undefined;
        const body_reader = response.reader(&transfer_buf);
        debug_trace.eventf("gateway", "before_sse_consume", trace_ctx, "attempt={d}", .{attempt + 1});
        var completion = consumeSseStreamTraced(
            alloc,
            body_reader,
            callback_ctx,
            on_content_chunk,
            on_tool_start,
            request.on_reasoning_chunk,
            request.on_tool_input_chunk,
            request.on_tool_input_progress,
            cancel_flag,
            .{ .requested_model = model, .ctx = trace_ctx },
            expected_provider_tool_name,
            request.content_capture_limit,
            active_connected_watch,
            request.conversation,
        ) catch |err| {
            debug_trace.eventf("gateway", "sse_consume_error", trace_ctx, "attempt={d} err={s}", .{ attempt + 1, @errorName(err) });
            return @as(anyerror!StreamResult, connectedIoFailureWithWatch(
                active_connected_watch,
                cancel_flag.load(.seq_cst),
                err,
            ));
        };
        if (request.shared_pool != null) {
            const drain_started = io_mod.milliTimestamp();
            var drain_watch_done: std.Io.Event = .unset;
            const drain_deadline = std.Io.Clock.Timestamp{
                .clock = .awake,
                .raw = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).raw.addDuration(.fromMilliseconds(pool_drain_budget_ms)),
            };
            const drain_thread = if (req.connection) |conn|
                spawn_gateway_cancel_watcher(&drain_watch_done, cancel_flag, drain_deadline, null, conn.stream_writer.stream) catch null
            else
                null;
            const drain_ok = if (body_reader.discardRemaining()) |drained_bytes| blk: {
                debug_trace.eventf("gateway", "pool_body_drain", trace_ctx, "attempt={d} result=ok bytes={d} elapsed_ms={d}", .{ attempt + 1, drained_bytes, io_mod.milliTimestamp() - drain_started });
                break :blk true;
            } else |err| blk: {
                debug_trace.eventf("gateway", "pool_body_drain", trace_ctx, "attempt={d} result=error err={s}", .{ attempt + 1, @errorName(err) });
                break :blk false;
            };
            drain_watch_done.set(io_mod.getIo());
            if (drain_thread) |thread| thread.join();
            if (drain_ok) request.shared_pool.?.noteActivity();
        }
        if (active_connected_watch) |watch| {
            if (watch.finish()) |err| {
                deinitGatewayCompletion(alloc, &completion);
                return @as(anyerror!StreamResult, err);
            }
        }
        if (cancel_flag.load(.seq_cst)) {
            deinitGatewayCompletion(alloc, &completion);
            return error.Cancelled;
        }
        completion.delivery_ambiguous = delivery_ambiguous;
        if (!resolved_model_seen_in_head) traceResolvedModelMissingOnce(model, trace_ctx);
        debug_trace.eventf("gateway", "after_sse_consume", trace_ctx, "attempt={d} finish_reason={s} content_bytes={d} tool_call_count={d}", .{
            attempt + 1,
            finish_reason_label(completion.finish_reason),
            if (completion.content) |content| content.len else 0,
            completion.tool_calls.len,
        });
        debug_trace.logf(
            "stream",
            "completed attempt={d} finish_reason={s} content_bytes={d} tool_calls={d}",
            .{
                attempt + 1,
                finish_reason_label(completion.finish_reason),
                if (completion.content) |content| content.len else 0,
                completion.tool_calls.len,
            },
        );
        debug_trace.eventf(
            "gateway",
            "stream_complete",
            trace_ctx,
            "attempt={d} finish_reason={s} content_bytes={d} tool_call_count={d} tool_calls={d}",
            .{
                attempt + 1,
                finish_reason_label(completion.finish_reason),
                if (completion.content) |content| content.len else 0,
                completion.tool_calls.len,
                completion.tool_calls.len,
            },
        );

        return .{
            .status = .ok,
            .completion = completion,
        };
    }

    return error.HttpConnectionClosing;
}

const gateway_extra_headers_max = 13;
const gateway_trace_id_max_bytes = 128;

fn isGatewayTraceId(id: []const u8) bool {
    if (id.len == 0 or id.len > gateway_trace_id_max_bytes) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != ':' and byte != '-') return false;
    }
    return true;
}

fn gatewayExtraHeaders(
    buf: []std.http.Header,
    model: []const u8,
    team: ?[]const u8,
    session_id: ?[]const u8,
    agent_trace: ?agent_stream_provider.AgentTrace,
) []const std.http.Header {
    std.debug.assert(buf.len >= gateway_extra_headers_max);
    var len: usize = 0;
    buf[len] = .{ .name = "HTTP-Referer", .value = "https://github.com/vercel-labs/fx" };
    len += 1;
    buf[len] = .{ .name = "X-Title", .value = "fx" };
    len += 1;
    buf[len] = .{ .name = vercel_gateway_extended_time_header, .value = vercel_gateway_extended_time_value };
    len += 1;
    buf[len] = .{ .name = "ai-gateway-protocol-version", .value = "0.0.1" };
    len += 1;
    buf[len] = .{ .name = "ai-language-model-specification-version", .value = "4" };
    len += 1;
    buf[len] = .{ .name = "ai-language-model-id", .value = model };
    len += 1;
    buf[len] = .{ .name = "ai-language-model-streaming", .value = "true" };
    len += 1;
    if (team) |gateway_team| {
        if (gateway_team.len > 0) {
            buf[len] = .{ .name = vercel_ai_gateway_team_header, .value = gateway_team };
            len += 1;
        }
    }
    if (session_id) |id| {
        if (id.len > 0) {
            buf[len] = .{ .name = "x-session-id", .value = id };
            len += 1;
            buf[len] = .{ .name = "x-session-affinity", .value = id };
            len += 1;
        }
    }
    len += agentTraceHeaders(buf[len..][0..agent_trace_headers_max], session_id, agent_trace).len;
    return buf[0..len];
}

pub const agent_trace_headers_max = 3;

pub fn agentTraceHeaders(
    buf: *[agent_trace_headers_max]std.http.Header,
    session_id: ?[]const u8,
    agent_trace: ?agent_stream_provider.AgentTrace,
) []const std.http.Header {
    var len: usize = 0;
    if (session_id) |id| {
        if (isGatewayTraceId(id)) {
            buf[len] = .{ .name = "x-ai-trace-id", .value = id };
            len += 1;
        }
    }
    if (agent_trace) |trace| {
        buf[len] = .{ .name = "x-ai-trace-kind", .value = @tagName(trace.kind) };
        len += 1;
        if (trace.parent_session_id) |parent_id| {
            if (trace.kind == .subagent and isGatewayTraceId(parent_id)) {
                buf[len] = .{ .name = "x-ai-parent-trace-id", .value = parent_id };
                len += 1;
            }
        }
    }
    return buf[0..len];
}

fn gatewayModelCatalogExtraHeaders(buf: []std.http.Header, team: ?[]const u8) []const std.http.Header {
    std.debug.assert(buf.len >= 1);
    var len: usize = 0;
    if (team) |gateway_team| {
        if (gateway_team.len > 0) {
            buf[len] = .{ .name = vercel_ai_gateway_team_header, .value = gateway_team };
            len += 1;
        }
    }
    return buf[0..len];
}

pub fn sleepGatewayRetry(delay_ns: u64, cancel_flag: *std.atomic.Value(bool)) (std.Io.Cancelable || error{Cancelled})!void {
    var remaining_ns = delay_ns;
    while (remaining_ns > 0) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        const sleep_ns = @min(remaining_ns, 10 * std.time.ns_per_ms);
        try io_mod.getIo().sleep(.fromNanoseconds(@intCast(sleep_ns)), .awake);
        remaining_ns -= sleep_ns;
    }
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
}

fn runBoundedStreamOperation(
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
) !StreamResult {
    return runBoundedHttpOperation(
        StreamResult,
        alloc,
        cancel_flag,
        deadline,
        operation,
    );
}

pub fn runBoundedHttpOperation(
    comptime Result: type,
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
) !Result {
    return runBoundedCancelable(Result, alloc, .{ .flag = cancel_flag }, deadline, operation);
}

pub fn runBoundedSendGatedOperation(
    comptime Result: type,
    alloc: std.mem.Allocator,
    gate: *oauth_transport.SendGate,
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
) !Result {
    return runBoundedCancelable(Result, alloc, .{ .gate = gate }, deadline, operation);
}

const BoundedCancel = union(enum) {
    flag: *std.atomic.Value(bool),
    gate: *oauth_transport.SendGate,

    fn ends(self: BoundedCancel) bool {
        return switch (self) {
            .flag => |flag| flag.load(.seq_cst),
            .gate => |gate| gate.cancelBeforeSend(),
        };
    }

    fn ended(self: BoundedCancel) bool {
        return switch (self) {
            .flag => |flag| flag.load(.seq_cst),
            .gate => |gate| gate.cancelled(),
        };
    }
};

const ErasedBoundedEvent = union(enum) {
    request: anyerror!void,
    watch: anyerror!select_watch.Outcome,
};

const ErasedBoundedRunner = struct {
    ctx: *anyopaque,
    run_fn: *const fn (*anyopaque) anyerror!void,

    fn run(self: ErasedBoundedRunner) anyerror!void {
        return self.run_fn(self.ctx);
    }
};

noinline fn runBoundedCancelableErased(
    alloc: std.mem.Allocator,
    cancel: BoundedCancel,
    deadline: std.Io.Clock.Timestamp,
    ctx: *anyopaque,
    run_fn: *const fn (*anyopaque) anyerror!void,
    deinit_fn: *const fn (*anyopaque, std.mem.Allocator) void,
) !void {
    input_loop_guard.noteNetworkRequest("bounded_http");
    if (cancel.ends()) {
        debug_trace.logf("stream", "bounded termination cause=cancellation phase=admission", .{});
        return error.Cancelled;
    }
    std.debug.assert(deadline.clock == .awake);

    const zio = io_mod.getIo();
    const now = std.Io.Clock.Timestamp.now(zio, .awake);
    if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) {
        debug_trace.logf("stream", "bounded termination cause=deadline phase=admission", .{});
        return error.Timeout;
    }

    const Cleanup = struct {
        fn drain(
            result_alloc: std.mem.Allocator,
            select: *std.Io.Select(ErasedBoundedEvent),
            watch: *BoundedRequestWatch,
            state_ctx: *anyopaque,
            state_deinit: *const fn (*anyopaque, std.mem.Allocator) void,
        ) void {
            watch.stop(select.io);
            while (select.cancel()) |item| switch (item) {
                .request => |request_result| {
                    request_result catch continue;
                    state_deinit(state_ctx, result_alloc);
                },
                .watch => {},
            };
        }
    };

    var watch: BoundedRequestWatch = .{};
    var select_buffer: [2]ErasedBoundedEvent = undefined;
    var select: std.Io.Select(ErasedBoundedEvent) = .init(zio, &select_buffer);
    select.concurrent(.watch, BoundedRequestWatch.run, .{ &watch, select.io, RequestCondition{ .cancel = cancel, .deadline = deadline } }) catch |err| {
        return err;
    };
    select.concurrent(.request, ErasedBoundedRunner.run, .{ErasedBoundedRunner{ .ctx = ctx, .run_fn = run_fn }}) catch |err| {
        watch.finish(&select);
        return err;
    };

    const event = select.await() catch |err| {
        Cleanup.drain(alloc, &select, &watch, ctx, deinit_fn);
        return err;
    };
    switch (event) {
        .request => |request_result| {
            watch.finish(&select);
            if (cancel.ended()) {
                debug_trace.logf("stream", "bounded termination cause=cancellation phase=request_result", .{});
                request_result catch return error.Cancelled;
                deinit_fn(ctx, alloc);
                return error.Cancelled;
            }
            return request_result;
        },
        .watch => |watch_result| {
            Cleanup.drain(alloc, &select, &watch, ctx, deinit_fn);
            const outcome = try watch_result;
            if (outcome == .cancelled) {
                debug_trace.logf("stream", "bounded termination cause=cancellation phase=control", .{});
                return error.Cancelled;
            }
            if (cancel.ended()) {
                debug_trace.logf("stream", "bounded termination cause=cancellation phase=deadline_cleanup", .{});
                return error.Cancelled;
            }
            debug_trace.logf("stream", "bounded termination cause=deadline phase=control", .{});
            return error.Timeout;
        },
    }
}

fn runBoundedCancelable(
    comptime Result: type,
    alloc: std.mem.Allocator,
    cancel: BoundedCancel,
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
) !Result {
    const Operation = @TypeOf(operation);
    const State = struct {
        op: Operation,
        result: Result = undefined,

        fn run(raw: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.result = try self.op.run();
        }

        fn deinitResult(raw: *anyopaque, result_alloc: std.mem.Allocator) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.result.deinit(result_alloc);
        }
    };
    var state: State = .{ .op = operation };
    try runBoundedCancelableErased(alloc, cancel, deadline, @ptrCast(&state), State.run, State.deinitResult);
    return state.result;
}

const RequestCondition = struct {
    cancel: BoundedCancel,
    deadline: std.Io.Clock.Timestamp,

    pub fn cancelled(condition: RequestCondition) bool {
        return condition.cancel.ends();
    }

    pub fn expired(condition: RequestCondition, io: std.Io) bool {
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        return !std.Io.Clock.Timestamp.compare(now, .lt, condition.deadline);
    }
};

const BoundedRequestWatch = select_watch.Watch(RequestCondition);

const LocalAddressWatch = struct {
    address: ?local_address.Address,
    next_check: std.Io.Clock.Timestamp,

    const interval_ms = 1_000;

    fn init(handle: anytype, now: std.Io.Clock.Timestamp) LocalAddressWatch {
        return .{ .address = local_address.of(handle), .next_check = later(now) };
    }

    fn gone(self: *LocalAddressWatch, now: std.Io.Clock.Timestamp) bool {
        const address = self.address orelse return false;
        if (std.Io.Clock.Timestamp.compare(now, .lt, self.next_check)) return false;
        self.next_check = later(now);
        return local_address.missing(address);
    }

    fn later(now: std.Io.Clock.Timestamp) std.Io.Clock.Timestamp {
        return .{ .clock = now.clock, .raw = now.raw.addDuration(.fromMilliseconds(interval_ms)) };
    }
};

const cancel_watcher_poll_ms: i64 = 10;

const GatewayCancelWatcher = struct {
    fn run(
        done: *std.Io.Event,
        cancel_flag: *std.atomic.Value(bool),
        deadline: ?std.Io.Clock.Timestamp,
        connected_watch: ?*ConnectedRequestWatch,
        stream: std.Io.net.Stream,
    ) void {
        var poll_ms: i64 = cancel_watcher_poll_ms;
        if (builtin.is_test) {
            if (test_cancel_watcher_poll_ms) |ms| poll_ms = ms;
        }
        var address_watch = LocalAddressWatch.init(stream.socket.handle, std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake));
        while (!done.isSet()) {
            if (cancel_flag.load(.seq_cst)) {
                if (connected_watch == null or connected_watch.?.win(.cancelled)) {
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                }
                return;
            }
            if (address_watch.gone(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake))) {
                if (connected_watch == null or connected_watch.?.win(.address_gone)) {
                    debug_trace.logf("gateway", "event=local_address_gone dropped=connection reason=the network changed under it", .{});
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                }
                return;
            }
            if (deadline) |limit| {
                const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
                if (!std.Io.Clock.Timestamp.compare(now, .lt, limit)) {
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                    return;
                }
            }
            if (connected_watch) |watch| {
                const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
                if (watch.response_head_expired(now) and watch.win_response_head_timeout()) {
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                    return;
                }
                if (watch.stream_stall_expired(now) and watch.win_stall_timeout()) {
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                    return;
                }
                if (watch.phase.load(.seq_cst) == .completed) return;
            }
            if (builtin.is_test) {
                if (test_cancel_watcher_waiting) |waiting| waiting.set(io_mod.getIo());
            }
            done.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .raw = .fromMilliseconds(poll_ms),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {},
            };
        }
    }
};

pub const PostTarget = struct {
    uri: std.Uri,
    authorization: ?[]const u8,
    extra_headers: []const std.http.Header = &.{},
};

pub fn openBoundedPost(
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    target: PostTarget,
) !OpenedRequest {
    return openBoundedPostWith(cancel_flag, deadline, target, null);
}

fn openBoundedPostWith(
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    target: PostTarget,
    request_open_override: ?RequestOpenOverride,
) !OpenedRequest {
    input_loop_guard.noteNetworkRequest("bounded_http");
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    std.debug.assert(deadline.clock == .awake);
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) return error.Timeout;

    var headers: std.http.Client.Request.Headers = .{
        .content_type = .{ .override = "application/json" },
        .accept_encoding = .omit,
        .user_agent = .{ .override = user_agent },
    };
    if (target.authorization) |value| headers.authorization = .{ .override = value };
    const options: std.http.Client.RequestOptions = .{
        .headers = headers,
        .extra_headers = target.extra_headers,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
    };
    if (comptime builtin.single_threaded) return error.ConcurrencyUnavailable;
    const job = try OpenJob.start(null, .POST, target.uri, options, request_open_override);
    var reused = false;
    var opened = job.waitForOpen(target.uri, options, deadline, cancel_flag, &reused) catch |err| return switch (err) {
        error.ConnectionSetupTimedOut => error.Timeout,
        else => err,
    };
    if (cancel_flag.load(.seq_cst)) {
        opened.deinit();
        return error.Cancelled;
    }
    return opened;
}

pub fn openRequestOnJob(
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
) !OpenedRequest {
    if (comptime builtin.single_threaded) return error.ConcurrencyUnavailable;
    const job = try OpenJob.start(null, method, uri, options, null);
    var never_cancelled = std.atomic.Value(bool).init(false);
    const no_deadline: std.Io.Clock.Timestamp = .{ .clock = .awake, .raw = .fromNanoseconds(std.math.maxInt(i96)) };
    var reused = false;
    return job.waitForOpen(uri, options, no_deadline, &never_cancelled, &reused);
}

fn bodyReadError(response: *const std.http.Client.Response) anyerror {
    if (response.bodyErr()) |err| return err;
    if (response.request.connection) |connection| {
        if (connection.stream_reader.err) |err| return err;
    }
    return error.ReadFailed;
}

pub const OAuthFetchResult = struct {
    status: std.http.Status,
    dpop_nonce: ?[]u8 = null,
    date_header: ?[]u8 = null,

    pub fn deinit(self: *OAuthFetchResult, alloc: std.mem.Allocator) void {
        if (self.dpop_nonce) |nonce| secret.zeroAndFree(alloc, nonce);
        if (self.date_header) |date| alloc.free(date);
        self.* = .{ .status = .internal_server_error };
    }
};

pub fn fetchWholeBodyOnOpenJob(options: std.http.Client.FetchOptions) !std.http.Client.FetchResult {
    std.debug.assert(options.redirect_behavior == .unhandled);
    var opened = try openRequestOnJob(fetchMethod(options), try fetchUri(options), fetchRequestOptions(options));
    defer opened.deinit();
    return fetchOnRequest(&opened.request, options, true);
}

pub fn fetchOnOpenJobWithResponseHeaders(
    alloc: std.mem.Allocator,
    send_gate: ?*oauth_transport.SendGate,
    options: std.http.Client.FetchOptions,
) !OAuthFetchResult {
    std.debug.assert(options.redirect_behavior == .unhandled);
    var opened = try openRequestOnJob(fetchMethod(options), try fetchUri(options), fetchRequestOptions(options));
    defer opened.deinit();

    const req = &opened.request;
    if (send_gate) |gate| try gate.beginSend();
    try sendFetchRequest(req, options);
    var response = try req.receiveHead(&.{});

    var dpop_nonce: ?[]u8 = null;
    errdefer if (dpop_nonce) |nonce| secret.zeroAndFree(alloc, nonce);
    var date_header: ?[]u8 = null;
    errdefer if (date_header) |date| alloc.free(date);

    var header_it = response.head.iterateHeaders();
    while (header_it.next()) |header| {
        const trimmed = std.mem.trim(u8, header.value, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(header.name, "dpop-nonce")) {
            if (dpop_nonce) |prev| secret.zeroAndFree(alloc, prev);
            dpop_nonce = try alloc.dupe(u8, trimmed);
        } else if (std.ascii.eqlIgnoreCase(header.name, "date")) {
            if (date_header) |prev| alloc.free(prev);
            date_header = try alloc.dupe(u8, trimmed);
        }
    }

    try readFetchResponseBody(&response, req.client.allocator, options, false);
    return .{
        .status = response.head.status,
        .dpop_nonce = dpop_nonce,
        .date_header = date_header,
    };
}

pub fn fetchWithClient(client: *std.http.Client, options: std.http.Client.FetchOptions) !std.http.Client.FetchResult {
    std.debug.assert(options.redirect_behavior == .unhandled);
    const uri = try fetchUri(options);
    try tls_roots.prepareClient(client, uri);
    var req = try net_proxy.open(client, fetchMethod(options), uri, fetchRequestOptions(options));
    defer req.deinit();
    return fetchOnRequest(&req, options, false);
}

fn fetchMethod(options: std.http.Client.FetchOptions) std.http.Method {
    return options.method orelse if (options.payload != null) .POST else .GET;
}

fn fetchUri(options: std.http.Client.FetchOptions) !std.Uri {
    return switch (options.location) {
        .url => |url| try std.Uri.parse(url),
        .uri => |uri| uri,
    };
}

fn fetchRequestOptions(options: std.http.Client.FetchOptions) std.http.Client.RequestOptions {
    return .{
        .redirect_behavior = .unhandled,
        .headers = options.headers,
        .extra_headers = options.extra_headers,
        .privileged_headers = options.privileged_headers,
        .keep_alive = options.keep_alive,
    };
}

fn sendFetchRequest(req: *std.http.Client.Request, options: std.http.Client.FetchOptions) !void {
    if (options.payload) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }
}

fn fetchOnRequest(req: *std.http.Client.Request, options: std.http.Client.FetchOptions, require_whole_body: bool) !std.http.Client.FetchResult {
    try sendFetchRequest(req, options);
    var response = try req.receiveHead(&.{});
    try readFetchResponseBody(&response, req.client.allocator, options, require_whole_body);
    return .{ .status = response.head.status };
}

fn readFetchResponseBody(
    response: *std.http.Client.Response,
    client_alloc: std.mem.Allocator,
    options: std.http.Client.FetchOptions,
    require_whole_body: bool,
) !void {
    const response_writer = options.response_writer orelse {
        _ = response.reader(&.{}).discardRemaining() catch |err| switch (err) {
            error.ReadFailed => return bodyReadError(response),
        };
        return;
    };

    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => options.decompress_buffer orelse try client_alloc.alloc(u8, zstd_decompress_buffer_bytes),
        .deflate, .gzip => options.decompress_buffer orelse try client_alloc.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (options.decompress_buffer == null) client_alloc.free(decompress_buffer);

    var small_transfer_buffer: [64]u8 = undefined;
    const zstd_transfer_buffer: ?[]u8 = if (response.head.content_encoding == .zstd) try client_alloc.alloc(u8, zstd_transfer_buffer_bytes) else null;
    defer if (zstd_transfer_buffer) |buffer| client_alloc.free(buffer);
    const transfer_buffer: []u8 = zstd_transfer_buffer orelse &small_transfer_buffer;
    var decompress: http_decompress.Decompress = undefined;
    const encoding = response.head.content_encoding;
    const raw_reader = response.reader(transfer_buffer);
    const reader = http_decompress.Decompress.init(&decompress, raw_reader, decompress_buffer, encoding);
    const body_len = reader.streamRemaining(response_writer) catch |err| switch (err) {
        error.ReadFailed => {
            if (decompressError(encoding, &decompress)) |decoded| return decoded;
            return bodyReadError(response);
        },
        else => |e| return e,
    };
    if (require_whole_body and plainBodyCutOff(response, body_len)) return error.HttpBodyCutOff;
}

fn plainBodyCutOff(response: *const std.http.Client.Response, body_len: usize) bool {
    const head = &response.head;
    if (head.status != .ok or head.transfer_encoding != .none or head.content_encoding != .identity) return false;
    const expected = head.content_length orelse return false;
    return body_len < expected;
}

fn decompressError(content_encoding: std.http.ContentEncoding, decompress: *const http_decompress.Decompress) ?anyerror {
    if (content_encoding == .identity) return null;
    const err = decompress.decoderErr();
    if (err) |decoder_error| {
        if (decoder_error == error.ReadFailed) return null;
    }
    return err;
}

pub const ConnectionWatch = struct {
    done: std.Io.Event = .unset,
    thread: ?std.Thread = null,
    state: ConnectedRequestWatch,

    pub fn init(timing: ResponseHeadTiming) ConnectionWatch {
        return .{ .state = .init(timing) };
    }

    pub fn bodyStallTimeoutMs(deadline: ?std.Io.Clock.Timestamp) i64 {
        if (deadline != null) return std.math.maxInt(i64);
        if (builtin.is_test) {
            if (test_body_stall_timeout_ms) |ms| return ms;
        }
        return agent_stream_stall_timeout_ms;
    }

    pub fn start(self: *ConnectionWatch, cancel: *std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp, connection: std.Io.net.Stream) !void {
        self.done.reset();
        self.thread = try spawn_gateway_cancel_watcher(&self.done, cancel, deadline, &self.state, connection);
    }

    pub fn armHead(self: *ConnectionWatch) ?anyerror {
        return self.state.arm_response_head();
    }

    pub fn commitHead(self: *ConnectionWatch) ?anyerror {
        return self.state.commit_response_head();
    }

    pub fn progress(self: *ConnectionWatch) sse.Progress {
        return .{ .context = &self.state, .mark_fn = markProgress };
    }

    fn markProgress(context: *anyopaque) void {
        const state: *ConnectedRequestWatch = @ptrCast(@alignCast(context));
        state.markStreamProgress();
    }

    pub fn failure(self: *ConnectionWatch, err: anyerror) anyerror {
        return self.state.finish_error(err);
    }

    pub fn finish(self: *ConnectionWatch) ?anyerror {
        return self.state.finish();
    }

    pub fn stop(self: *ConnectionWatch) void {
        self.done.set(io_mod.getIo());
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

pub var test_body_stall_timeout_ms: ?i64 = null;

const SilentBodyServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    events: usize,
    gap_ms: u64,
    close: bool,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),

    fn start(self: *SilentBodyServer) !void {
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn stop(self: *SilentBodyServer) void {
        self.stopping.store(true, .seq_cst);
        if (self.thread) |thread| thread.join();
        self.server.deinit(self.io_backend.io());
    }

    fn sleepMs(ms: u64) void {
        var sleep_io: std.Io.Threaded = .init_single_threaded;
        sleep_io.io().sleep(.fromMilliseconds(@intCast(ms)), .real) catch {};
    }

    fn run(self: *SilentBodyServer) void {
        const zio = self.io_backend.io();
        var stream = (testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping) catch return) orelse return;
        defer stream.close(zio);
        var buffer: [64]u8 = undefined;
        var writer = stream.writer(zio, &buffer);
        for (0..self.events) |index| {
            if (index > 0) sleepMs(self.gap_ms);
            if (self.stopping.load(.seq_cst)) return;
            writer.interface.writeAll("data: x\n\n") catch return;
            writer.interface.flush() catch return;
        }
        if (self.close) return;
        while (!self.stopping.load(.seq_cst)) sleepMs(5);
    }
};

const dead_peer_probe = struct {
    const idle_s: c_int = 15;
    const interval_s: c_int = 5;
    const count: c_int = 6;
    const unacked_s: c_int = idle_s + interval_s * count;
};

const SocketOption = struct { level: i32, name: u32, value: c_int };

const dead_peer_probe_options: []const SocketOption = switch (builtin.target.os.tag) {
    .macos => &.{
        .{ .level = std.posix.SOL.SOCKET, .name = std.posix.SO.KEEPALIVE, .value = 1 },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPALIVE, .value = dead_peer_probe.idle_s },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPINTVL, .value = dead_peer_probe.interval_s },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPCNT, .value = dead_peer_probe.count },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.RXT_CONNDROPTIME, .value = dead_peer_probe.unacked_s },
    },
    .linux => &.{
        .{ .level = std.posix.SOL.SOCKET, .name = std.posix.SO.KEEPALIVE, .value = 1 },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPIDLE, .value = dead_peer_probe.idle_s },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPINTVL, .value = dead_peer_probe.interval_s },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.KEEPCNT, .value = dead_peer_probe.count },
        .{ .level = std.posix.IPPROTO.TCP, .name = std.posix.TCP.USER_TIMEOUT, .value = dead_peer_probe.unacked_s * std.time.ms_per_s },
    },
    else => &.{},
};

const DeadPeerProbeRefusal = struct { name: u32, errno: std.posix.E };

fn enableDeadPeerProbes(handle: std.posix.socket_t) ?DeadPeerProbeRefusal {
    inline for (dead_peer_probe_options) |option| {
        const value: c_int = option.value;
        const bytes = std.mem.asBytes(&value);
        while (true) switch (std.posix.errno(std.posix.system.setsockopt(
            handle,
            option.level,
            option.name,
            bytes.ptr,
            @intCast(bytes.len),
        ))) {
            .SUCCESS => break,
            .INTR => continue,
            else => |errno| return .{ .name = option.name, .errno = errno },
        };
    }
    return null;
}

fn spawn_gateway_cancel_watcher(
    done: *std.Io.Event,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    connected_watch: ?*ConnectedRequestWatch,
    stream: std.Io.net.Stream,
) !std.Thread {
    if (builtin.is_test) {
        if (test_cancel_watcher_spawn_error) |err| return err;
    }
    if (enableDeadPeerProbes(stream.socket.handle)) |refusal| {
        debug_trace.logf("gateway", "event=dead_peer_probe_unavailable option={d} errno={d}", .{ refusal.name, @backingInt(refusal.errno) });
    }
    return std.Thread.spawn(.{}, GatewayCancelWatcher.run, .{
        done,
        cancel_flag,
        deadline,
        connected_watch,
        stream,
    });
}

fn resolveE2eGatewayUrl(env_name: []const u8, default_url: []const u8) ![]const u8 {
    return selectE2eGatewayUrl(io_mod.getenv(env_name), default_url);
}

pub fn resolveChatUrlForWarmup(default_url: []const u8) []const u8 {
    return resolveE2eGatewayUrl(e2e_gateway_chat_url_env, default_url) catch default_url;
}

fn selectE2eGatewayUrl(override_url: ?[]const u8, default_url: []const u8) ![]const u8 {
    const override = override_url orelse return default_url;
    if (!isLoopbackHttpUrl(override)) return error.InvalidE2EGatewayUrl;
    return override;
}

pub fn isLoopbackHttpUrl(url: []const u8) bool {
    return switch (gateway_base_url.decide(url)) {
        .accepted => true,
        .unset, .refused => false,
    };
}

const HeaderMatch = struct {
    name: []const u8,
    value: []const u8,
};

fn isRetryableGatewayStatus(status: std.http.Status) bool {
    return status == .too_many_requests or types.isRetryableServerStatus(@backingInt(status));
}

fn retryDelayNsForResponse(head: std.http.Client.Response.Head, attempt: usize) u64 {
    if (retryAfterDelayNs(head)) |delay_ns| return delay_ns;
    return retryBackoffDelayNs(attempt);
}

fn retryBackoffDelayNs(attempt: usize) u64 {
    const multiplier: u64 = @intCast(attempt + 1);
    return multiplier * gateway_retry_base_delay_ns;
}

fn retryAfterDelayNs(head: std.http.Client.Response.Head) ?u64 {
    const seconds = retryAfterSeconds(head) orelse return null;
    const delay = std.math.mul(u64, seconds, std.time.ns_per_s) catch gateway_retry_after_max_ns;
    return @min(delay, gateway_retry_after_max_ns);
}

pub fn retryAfterSeconds(head: std.http.Client.Response.Head) ?u64 {
    const raw = findHeaderValue(head, "retry-after") orelse return null;
    return parseRetryAfterSeconds(raw);
}

fn parseRetryAfterSeconds(raw: []const u8) ?u64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(u64, trimmed, 10) catch std.math.maxInt(u64);
}

fn findHeaderValue(head: std.http.Client.Response.Head, name: []const u8) ?[]const u8 {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn traceResolvedModelHeader(head: std.http.Client.Response.Head, requested_model: []const u8, trace_ctx: debug_trace.TraceContext) bool {
    if (findResolvedModelHeader(head)) |header| {
        traceResolvedModelOnce(requested_model, header.name, header.value, trace_ctx);
        return true;
    }
    return false;
}

fn traceResolvedModelOnce(requested_model: []const u8, source: []const u8, resolved_model: []const u8, trace_ctx: debug_trace.TraceContext) void {
    if (resolved_model_trace_emitted.swap(true, .acq_rel)) return;

    debug_trace.eventf(
        "gateway",
        "resolved_model",
        trace_ctx,
        "requested_model={s} source={s} resolved_model={s}",
        .{ requested_model, source, resolved_model },
    );
}

fn traceResolvedModelMissingOnce(requested_model: []const u8, trace_ctx: debug_trace.TraceContext) void {
    if (resolved_model_trace_emitted.swap(true, .acq_rel)) return;

    debug_trace.eventf(
        "gateway",
        "resolved_model_missing",
        trace_ctx,
        "requested_model={s}",
        .{requested_model},
    );
}

fn findResolvedModelHeader(head: std.http.Client.Response.Head) ?HeaderMatch {
    var it = head.iterateHeaders();
    while (it.next()) |header| {
        if (isResolvedModelHeaderName(header.name)) {
            return .{
                .name = header.name,
                .value = std.mem.trim(u8, header.value, " \t\r\n"),
            };
        }
    }
    return null;
}

fn isResolvedModelHeaderName(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "x-vercel-ai-gateway-model") or
        std.ascii.eqlIgnoreCase(name, "x-vercel-ai-gateway-model-id") or
        std.ascii.eqlIgnoreCase(name, "x-ai-gateway-model") or
        std.ascii.eqlIgnoreCase(name, "ai-gateway-model") or
        std.ascii.eqlIgnoreCase(name, "ai-language-model-id");
}

const StreamedToolInputState = enum {
    open,
    ended,
    finalized,
};

const GatewayReplayBuilder = struct {
    const max_bytes = types.ProviderReplay.max_bytes;
    const Kind = enum { text, reasoning, tool_call, custom };
    const replayed_custom_kinds = [_][]const u8{types.ProviderReplay.openai_compaction_kind};
    const Part = struct {
        kind: Kind,
        id: []u8,
        text: std.ArrayList(u8) = .empty,
        offset: usize = 0,
        length: usize = 0,
        metadata: ?[]u8 = null,
        has_provider_metadata: bool = false,
        ended: bool = false,

        fn deinit(self: *Part, alloc: std.mem.Allocator) void {
            alloc.free(self.id);
            self.text.deinit(alloc);
            if (self.metadata) |value| alloc.free(value);
        }
    };

    alloc: std.mem.Allocator,
    parts: std.ArrayList(Part) = .empty,
    retained_bytes: usize = 0,
    needed: bool = false,

    fn deinit(self: *GatewayReplayBuilder) void {
        for (self.parts.items) |*part| part.deinit(self.alloc);
        self.parts.deinit(self.alloc);
    }

    fn reserve(self: *GatewayReplayBuilder, bytes: usize) !void {
        if (bytes > max_bytes - self.retained_bytes) return error.ProviderStateTooLarge;
        self.retained_bytes += bytes;
    }

    fn findPart(parts: []const Part, kind: Kind, id: []const u8, starts_segment: bool) ?usize {
        for (0..parts.len) |offset| {
            const index = if (kind == .tool_call) offset else parts.len - 1 - offset;
            const part = parts[index];
            if (part.kind != kind or !std.mem.eql(u8, part.id, id)) continue;
            if (kind != .tool_call and starts_segment and part.ended) return null;
            return index;
        }
        return null;
    }

    fn observe(self: *GatewayReplayBuilder, root: std.json.Value, content_offset: usize, separated: bool) !void {
        const event = root.object.get("type").?.string;
        if (std.mem.eql(u8, event, "custom")) return self.observeCustom(root);
        const kind: Kind = if (std.mem.startsWith(u8, event, "reasoning-"))
            .reasoning
        else if (std.mem.startsWith(u8, event, "text-"))
            .text
        else if (std.mem.startsWith(u8, event, "tool-input-") or std.mem.eql(u8, event, "tool-call"))
            .tool_call
        else
            return;
        if (kind == .reasoning and !std.mem.eql(u8, event, "reasoning-start") and
            !std.mem.eql(u8, event, "reasoning-delta") and !std.mem.eql(u8, event, "reasoning-end")) return;
        const id_value = root.object.get(if (std.mem.eql(u8, event, "tool-call")) "toolCallId" else "id");
        const id: []const u8 = if (id_value) |value| if (value == .string) value.string else "" else "";
        if (kind == .tool_call and types.ConversationIdentity.invalidReason(id) != null) return;
        if (id.len > types.ConversationIdentity.max_bytes) return error.ProviderStateTooLarge;
        var index = findPart(self.parts.items, kind, id, std.mem.eql(u8, event, "text-start") or
            std.mem.eql(u8, event, "reasoning-start"));
        if (index == null) {
            try self.reserve(@sizeOf(Part) + id.len);
            const owned_id = try self.alloc.dupe(u8, id);
            errdefer self.alloc.free(owned_id);
            try self.parts.append(self.alloc, .{ .kind = kind, .id = owned_id, .offset = content_offset });
            index = self.parts.items.len - 1;
        }
        const part = &self.parts.items[index.?];
        if (kind == .reasoning) self.needed = true;
        if (std.mem.endsWith(u8, event, "-delta") and kind != .tool_call) {
            const delta = root.object.get("delta") orelse return;
            if (delta != .string) return error.InvalidProviderState;
            if (part.ended) return error.InvalidProviderState;
            if (kind == .reasoning) {
                try self.reserve(delta.string.len);
                try part.text.appendSlice(self.alloc, delta.string);
            } else {
                const end = std.math.add(usize, part.offset, part.length) catch return error.ProviderStateTooLarge;
                const separator_len = types.ProviderReplay.message_separator.len;
                if (separated and part.length == 0 and content_offset >= separator_len and content_offset - separator_len == end) {
                    part.offset = content_offset;
                } else if (content_offset != end) return error.InvalidProviderState;
                part.length = std.math.add(usize, part.length, delta.string.len) catch return error.ProviderStateTooLarge;
            }
        }
        if (std.mem.endsWith(u8, event, "-end") or std.mem.eql(u8, event, "tool-call")) part.ended = true;
        if (root.object.get("providerMetadata")) |metadata| {
            if (metadata != .object) return error.InvalidProviderState;
            for (metadata.object.values()) |options| if (options != .object) return error.InvalidProviderState;
            for (metadata.object.keys()) |key| {
                if (!std.mem.eql(u8, key, "gateway")) {
                    self.needed = true;
                    part.has_provider_metadata = true;
                }
            }
            if (part.has_provider_metadata and id.len == 0) return error.InvalidProviderState;
            const merged = try mergeReplayMetadata(self.alloc, part.metadata, metadata);
            errdefer self.alloc.free(merged);
            const previous_len = if (part.metadata) |previous| previous.len else 0;
            if (merged.len > previous_len) try self.reserve(merged.len - previous_len);
            if (merged.len < previous_len) self.retained_bytes -= previous_len - merged.len;
            if (part.metadata) |previous| self.alloc.free(previous);
            part.metadata = merged;
        }
    }

    fn observeCustom(self: *GatewayReplayBuilder, root: std.json.Value) !void {
        const kind_value = root.object.get("kind") orelse return;
        if (kind_value != .string) return;
        const replayed = for (replayed_custom_kinds) |candidate| {
            if (std.mem.eql(u8, kind_value.string, candidate)) break true;
        } else false;
        if (!replayed) return;
        const metadata = root.object.get("providerMetadata") orelse return error.InvalidProviderState;
        if (metadata != .object) return error.InvalidProviderState;
        for (metadata.object.values()) |options| if (options != .object) return error.InvalidProviderState;
        const merged = try mergeReplayMetadata(self.alloc, null, metadata);
        errdefer self.alloc.free(merged);
        try self.reserve(@sizeOf(Part) + kind_value.string.len + merged.len);
        const owned_kind = try self.alloc.dupe(u8, kind_value.string);
        errdefer self.alloc.free(owned_kind);
        try self.parts.append(self.alloc, .{ .kind = .custom, .id = owned_kind, .metadata = merged, .has_provider_metadata = true, .ended = true });
        self.needed = true;
    }

    fn finish(self: *GatewayReplayBuilder, content: []const u8, calls: []const types.ToolCall) !?[]u8 {
        if (!self.needed) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer out.deinit();
        try out.writer.writeByte('[');
        var emitted = false;
        parts: for (self.parts.items, 0..) |part, index| {
            var metadata: ?[]const u8 = part.metadata;
            var merged_metadata: ?[]u8 = null;
            defer if (merged_metadata) |owned| self.alloc.free(owned);
            var canonical_call: ?types.ToolCall = null;
            if (part.kind == .tool_call) {
                for (calls) |call| {
                    if (partMatchesCall(part, call)) {
                        canonical_call = call;
                        break;
                    }
                }
                const call = canonical_call orelse {
                    if (part.has_provider_metadata) return error.InvalidProviderState;
                    continue;
                };
                for (self.parts.items[0..index]) |prior| {
                    if (partMatchesCall(prior, call)) continue :parts;
                }
                for (self.parts.items[index + 1 ..]) |later| {
                    if (!partMatchesCall(later, call)) continue;
                    const next = later.metadata orelse continue;
                    const parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, next, .{});
                    defer parsed.deinit();
                    const merged = try mergeReplayMetadata(self.alloc, metadata, parsed.value);
                    if (merged_metadata) |owned| self.alloc.free(owned);
                    merged_metadata = merged;
                    metadata = merged;
                }
            }
            if (emitted) try out.writer.writeByte(',');
            switch (part.kind) {
                .reasoning => {
                    if (!part.ended and part.metadata != null) return error.InvalidProviderState;
                    try out.writer.writeAll("{\"type\":\"reasoning\",\"text\":");
                    try text_utils.writeJsonCompact(part.text.items, &out.writer);
                },
                .text => {
                    if (part.offset > content.len or part.length > content.len - part.offset) return error.InvalidProviderState;
                    try out.writer.print("{{\"type\":\"text\",\"offset\":{d},\"length\":{d}", .{ part.offset, part.length });
                },
                .tool_call => {
                    try out.writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":");
                    try text_utils.writeJsonCompact(canonical_call.?.id, &out.writer);
                },
                .custom => {
                    try out.writer.writeAll("{\"type\":\"custom\",\"kind\":");
                    try text_utils.writeJsonCompact(part.id, &out.writer);
                },
            }
            if (metadata) |value| {
                try out.writer.writeAll(",\"providerOptions\":");
                try out.writer.writeAll(value);
            }
            try out.writer.writeByte('}');
            emitted = true;
            if (out.written().len > max_bytes) return error.ProviderStateTooLarge;
        }
        try out.writer.writeByte(']');
        if (out.written().len > max_bytes) return error.ProviderStateTooLarge;
        return try out.toOwnedSlice();
    }

    fn partMatchesCall(part: Part, call: types.ToolCall) bool {
        return part.kind == .tool_call and (std.mem.eql(u8, part.id, call.id) or
            if (call.provisional_id) |id| std.mem.eql(u8, part.id, id) else false);
    }
};

const TextMessageBoundary = struct {
    open_is_message: bool = false,
    open_has_text: bool = false,
    last_text_was_message: bool = false,

    fn observe(self: *TextMessageBoundary, event_type: []const u8, root: std.json.Value) bool {
        if (std.mem.eql(u8, event_type, "text-start")) {
            self.open_is_message = isProviderMessageItem(root);
            self.open_has_text = false;
            return false;
        }
        if (!std.mem.eql(u8, event_type, "text-delta") or self.open_has_text) return false;
        const delta = root.object.get("delta") orelse return false;
        if (delta != .string or delta.string.len == 0) return false;
        const separated = self.open_is_message and self.last_text_was_message;
        self.open_has_text = true;
        self.last_text_was_message = self.open_is_message;
        return separated;
    }

    fn isProviderMessageItem(root: std.json.Value) bool {
        const metadata = root.object.get("providerMetadata") orelse return false;
        if (metadata != .object) return false;
        var providers = metadata.object.iterator();
        while (providers.next()) |provider| {
            if (std.mem.eql(u8, provider.key_ptr.*, "gateway")) continue;
            const options = provider.value_ptr.*;
            if (options != .object) continue;
            for ([_][]const u8{ "itemId", "phase" }) |key| {
                const value = options.object.get(key) orelse continue;
                if (value == .string and value.string.len > 0) return true;
            }
        }
        return false;
    }
};

fn capturedText(text: []const u8, limit: ?usize, captured: usize) []const u8 {
    const remaining = if (limit) |bytes| bytes -| captured else return text;
    return text[0..@min(text.len, remaining)];
}

fn mergeReplayMetadata(alloc: std.mem.Allocator, previous: ?[]const u8, next: std.json.Value) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var merged = if (previous) |bytes|
        try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{})
    else
        std.json.Value{ .object = .empty };
    try mergeReplayObject(arena, &merged, next);
    return stringifyJsonValueOwned(alloc, merged);
}

fn mergeReplayObject(alloc: std.mem.Allocator, target: *std.json.Value, next: std.json.Value) !void {
    const Merge = struct { target: *std.json.Value, source: std.json.Value };
    var pending: std.ArrayList(Merge) = .empty;
    defer pending.deinit(alloc);
    try pending.append(alloc, .{ .target = target, .source = next });
    while (pending.pop()) |entry| {
        if (entry.target.* != .object or entry.source != .object) {
            entry.target.* = entry.source;
            continue;
        }
        const capacity = std.math.add(usize, entry.target.object.count(), entry.source.object.count()) catch return error.ProviderStateTooLarge;
        try entry.target.object.ensureTotalCapacity(alloc, capacity);
        var fields = entry.source.object.iterator();
        while (fields.next()) |field| {
            const slot = entry.target.object.getOrPutAssumeCapacity(field.key_ptr.*);
            if (slot.found_existing) {
                try pending.append(alloc, .{ .target = slot.value_ptr, .source = field.value_ptr.* });
            } else {
                slot.value_ptr.* = field.value_ptr.*;
            }
        }
    }
}

const SseStreamedToolInput = struct {
    id: std.ArrayList(u8),
    name: std.ArrayList(u8),
    arguments: std.ArrayList(u8),
    state: StreamedToolInputState = .open,
    label_sent: bool = false,

    fn deinit(self: *SseStreamedToolInput, alloc: std.mem.Allocator) void {
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
        self.* = undefined;
    }
};

const SseCallIds = struct {
    const Stream = struct {
        source: []u8,
        id: []const u8,
        called: bool = false,
    };

    reply: tool_call_ids.ReplyIds,
    streams: std.ArrayList(Stream) = .empty,
    renamed: collections.StringArrayMap([]u8) = .empty,

    fn init(alloc: std.mem.Allocator, conversation: tool_call_ids.Conversation) !SseCallIds {
        return .{ .reply = try tool_call_ids.ReplyIds.init(alloc, conversation) };
    }

    fn deinit(self: *SseCallIds, alloc: std.mem.Allocator) void {
        for (self.streams.items) |stream| alloc.free(stream.source);
        self.streams.deinit(alloc);
        var sources = self.renamed.valueIterator();
        while (sources.next()) |source| alloc.free(source.*);
        self.renamed.deinit(alloc);
        self.reply.deinit();
    }

    fn restoreCallsSentAgain(self: *SseCallIds, alloc: std.mem.Allocator, calls: []SseToolCallAccumulator) !void {
        for (calls) |*call| {
            if (call.provenance != .fx_local or call.final_identity != .valid) continue;
            if (call.provisional_id.items.len != 0) continue;
            const source = self.renamed.get(call.id.items) orelse continue;
            if (!try self.reply.sameCallAgain(source, call.name.items, call.arguments.items)) continue;
            try call.provisional_id.appendSlice(alloc, call.id.items);
            call.id.clearRetainingCapacity();
            try call.id.appendSlice(alloc, source);
        }
    }

    fn rememberRename(self: *SseCallIds, alloc: std.mem.Allocator, id: []const u8, source: []const u8) !void {
        const entry = try self.renamed.getOrPut(alloc, id);
        if (entry.found_existing) return;
        entry.value_ptr.* = alloc.dupe(u8, source) catch |err| {
            self.renamed.swapRemoveAt(entry.index);
            return err;
        };
    }

    fn rewrite(
        self: *SseCallIds,
        alloc: std.mem.Allocator,
        event_alloc: std.mem.Allocator,
        root: *std.json.Value,
        event_type: []const u8,
        expected_provider_tool_name: ?[]const u8,
    ) !void {
        const is_call = std.mem.eql(u8, event_type, "tool-call");
        const is_start = std.mem.eql(u8, event_type, "tool-input-start");
        const is_input = std.mem.eql(u8, event_type, "tool-input-delta") or
            std.mem.eql(u8, event_type, "tool-input-end");
        if (!is_call and !is_start and !is_input) return;
        const key = if (is_call) "toolCallId" else "id";
        const field = root.object.get(key);
        if (field) |value| if (value != .string) return;
        const source = if (field) |value| value.string else "";
        const provider_runs = providerRunsCall(root.*, expected_provider_tool_name);
        const id = if (is_call)
            try self.callId(alloc, source, provider_runs)
        else if (is_start)
            try self.startId(alloc, source, provider_runs)
        else
            self.inputId(source) orelse return;
        if (std.mem.eql(u8, id, source)) return;
        try root.object.put(event_alloc, key, .{ .string = id });
    }

    fn startId(self: *SseCallIds, alloc: std.mem.Allocator, source: []const u8, provider_runs: bool) ![]const u8 {
        if (self.openStream(source)) |stream| return stream.id;
        const owned_source = try alloc.dupe(u8, source);
        errdefer alloc.free(owned_source);
        const id = if (provider_runs) owned_source else try self.reply.assign(source);
        if (provider_runs) try self.reply.keep(source);
        try self.streams.append(alloc, .{ .source = owned_source, .id = id });
        return id;
    }

    fn callId(self: *SseCallIds, alloc: std.mem.Allocator, source: []const u8, provider_runs: bool) ![]const u8 {
        const stream = self.openStream(source);
        if (stream) |open| open.called = true;
        if (provider_runs) {
            try self.reply.keep(source);
            return source;
        }
        const id = if (stream) |open| open.id else try self.reply.assign(source);
        if (!std.mem.eql(u8, id, source)) try self.rememberRename(alloc, id, source);
        return id;
    }

    fn inputId(self: *SseCallIds, source: []const u8) ?[]const u8 {
        if (self.openStream(source)) |stream| return stream.id;
        var index = self.streams.items.len;
        while (index > 0) {
            index -= 1;
            const stream = self.streams.items[index];
            if (std.mem.eql(u8, stream.source, source)) return stream.id;
        }
        return null;
    }

    fn openStream(self: *SseCallIds, source: []const u8) ?*Stream {
        var index = self.streams.items.len;
        while (index > 0) {
            index -= 1;
            const stream = &self.streams.items[index];
            if (!stream.called and std.mem.eql(u8, stream.source, source)) return stream;
        }
        return null;
    }
};

fn providerRunsCall(root: std.json.Value, expected_provider_tool_name: ?[]const u8) bool {
    if (root.object.get("providerExecuted")) |value| return value == .bool and value.bool;
    const expected = expected_provider_tool_name orelse return false;
    const name = root.object.get("toolName") orelse return false;
    return name == .string and std.mem.eql(u8, name.string, expected);
}

const ProviderResultState = enum {
    none,
    preliminary,
    final,
};

const SseToolCallAccumulator = struct {
    id: std.ArrayList(u8),
    name: std.ArrayList(u8),
    arguments: std.ArrayList(u8),
    provisional_id: std.ArrayList(u8) = .empty,
    argument_integrity: types.ToolArgumentIntegrity = .valid,
    argument_diagnostic: ?types.ToolArgumentDiagnostic = null,
    provider_result: ?[]u8 = null,
    provider_result_state: ProviderResultState = .none,
    final_identity: types.FinalToolIdentity = .valid,
    provenance: types.ToolExecutionProvenance = .fx_local,

    fn deinit(self: *SseToolCallAccumulator, alloc: std.mem.Allocator) void {
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
        self.provisional_id.deinit(alloc);
        if (self.provider_result) |result| alloc.free(result);
        self.* = undefined;
    }
};

const ResolvedModelTrace = struct {
    requested_model: []const u8,
    ctx: debug_trace.TraceContext,
};

const StreamStateAnomaly = enum {
    invalid_start,
    conflicting_start,
    late_start,
    unmatched_or_late_delta,
    unmatched_or_duplicate_end,
};

var test_force_sse_preview_failure = false;

fn traceStreamStateAnomaly(reason: StreamStateAnomaly) void {
    debug_trace.logf("sse", "event=stream_state_anomaly reason={s}", .{@tagName(reason)});
}

fn canonicalSseEventType(event_type: []const u8) []const u8 {
    inline for (.{
        "response-metadata",
        "text-start",
        "text-delta",
        "text-end",
        "reasoning-start",
        "reasoning-delta",
        "reasoning-end",
        "tool-input-start",
        "tool-input-delta",
        "tool-input-end",
        "tool-call",
        "tool-result",
        "source",
        "file",
        "raw",
        "error",
        "start",
        "start-step",
        "finish-step",
        "finish",
    }) |known| {
        if (std.mem.eql(u8, event_type, known)) return known;
    }
    return "unknown";
}

fn traceParsedSseEvent(alloc: std.mem.Allocator, root: std.json.Value, json_bytes: usize) void {
    if (!debug_trace.isScopeEnabled("sse")) return;

    const event_type = if (root == .object)
        if (root.object.get("type")) |type_value|
            if (type_value == .string)
                canonicalSseEventType(type_value.string)
            else
                "invalid"
        else
            "invalid"
    else
        "invalid";

    if (builtin.is_test and test_force_sse_preview_failure) {
        debug_trace.logf("sse", "event type={s} bytes={d} preview=<preview-error>", .{
            event_type,
            json_bytes,
        });
        return;
    }

    const preview_text = debug_trace.keylessJsonValuePreview(alloc, root) catch {
        debug_trace.logf("sse", "event type={s} bytes={d} preview=<preview-error>", .{
            event_type,
            json_bytes,
        });
        return;
    };
    defer alloc.free(preview_text);
    debug_trace.logf("sse", "event type={s} bytes={d} preview={s}", .{
        event_type,
        json_bytes,
        preview_text,
    });
}

fn traceMalformedSseEvent(json_bytes: usize) void {
    debug_trace.logf("sse", "event type=invalid bytes={d} preview=<invalid-json>", .{json_bytes});
}

fn setProviderResultFailure(
    failure: *?types.ProviderResultIdentityFailure,
    value: types.ProviderResultIdentityFailure,
) void {
    if (failure.* == null) failure.* = value;
}

fn findStreamedToolInput(records: []const SseStreamedToolInput, id: []const u8) ?usize {
    for (records, 0..) |record, i| {
        if (std.mem.eql(u8, record.id.items, id)) return i;
    }
    return null;
}

fn findEquivalentEndedStreamedToolInput(
    alloc: std.mem.Allocator,
    records: []const SseStreamedToolInput,
    final_name: []const u8,
    final_arguments: []const u8,
) std.mem.Allocator.Error!?usize {
    if (final_name.len == 0) return null;

    for (records, 0..) |record, i| {
        if (record.state != .ended) continue;
        if (!std.mem.eql(u8, record.name.items, final_name)) continue;
        if (try json_comparison.serializedEqual(alloc, record.arguments.items, final_arguments)) return i;
    }
    return null;
}

fn initStreamedToolInput(
    alloc: std.mem.Allocator,
    id: []const u8,
    name: []const u8,
) !SseStreamedToolInput {
    var record: SseStreamedToolInput = .{
        .id = .empty,
        .name = .empty,
        .arguments = .empty,
    };
    errdefer record.deinit(alloc);
    try record.id.appendSlice(alloc, id);
    try record.name.appendSlice(alloc, name);
    return record;
}

fn streamedToolInputId(
    root: std.json.Value,
    anomaly: StreamStateAnomaly,
) ?[]const u8 {
    const id_value = root.object.get("id") orelse {
        traceStreamStateAnomaly(anomaly);
        return null;
    };
    if (id_value != .string or id_value.string.len == 0) {
        traceStreamStateAnomaly(anomaly);
        return null;
    }
    return id_value.string;
}

const ToolArgumentSource = enum {
    final_string,
    streamed_fallback,
};

const FinalToolInputState = enum {
    absent,
    valid,
    malformed,
};

const ClassifiedToolArguments = struct {
    integrity: types.ToolArgumentIntegrity,
    diagnostic: ?types.ToolArgumentDiagnostic = null,
};

fn appendSerializedToolArguments(
    alloc: std.mem.Allocator,
    destination: *std.ArrayList(u8),
    serialized: []const u8,
    call_id: []const u8,
    tool_name: []const u8,
    source: ToolArgumentSource,
) !ClassifiedToolArguments {
    const integrity = try types.ToolArgumentIntegrity.classifySerialized(alloc, serialized);
    if (integrity == .valid) {
        try destination.appendSlice(alloc, serialized);
        return .{ .integrity = .valid };
    }

    const diagnostic = try types.ToolArgumentDiagnostic.diagnose(alloc, serialized);
    try destination.appendSlice(alloc, "{}");
    debug_trace.logf(
        "sse",
        "event=tool_argument_integrity call_id={s} tool_name={s} source={s} bytes={d} failure=malformed_json diagnosis={s} error_offset={?d}",
        .{ call_id, tool_name, @tagName(source), serialized.len, @tagName(diagnostic.failure), diagnostic.error_offset },
    );
    return .{ .integrity = .malformed_json, .diagnostic = diagnostic };
}

fn appendSupportedFinalInput(
    alloc: std.mem.Allocator,
    destination: *std.ArrayList(u8),
    input: std.json.Value,
    call_id: []const u8,
    tool_name: []const u8,
) !ClassifiedToolArguments {
    switch (input) {
        .string => |value| {
            return try appendSerializedToolArguments(
                alloc,
                destination,
                value,
                call_id,
                tool_name,
                .final_string,
            );
        },
        .object, .array => {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            text_utils.writeJsonCompact(input, &out.writer) catch return error.OutOfMemory;
            try destination.appendSlice(alloc, out.written());
            return .{ .integrity = .valid };
        },
        else => {
            try destination.appendSlice(alloc, "{}");
            debug_trace.logf(
                "sse",
                "event=tool_argument_integrity call_id={s} tool_name={s} source=final_value input_kind={s} failure=malformed_json",
                .{ call_id, tool_name, @tagName(input) },
            );
            return .{ .integrity = .malformed_json };
        },
    }
}

fn stringifyJsonValueOwned(alloc: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn deinitGatewayCompletion(alloc: std.mem.Allocator, completion: *types.ModelCompletion) void {
    if (completion.content) |content| alloc.free(content);
    if (completion.generation_id) |id| alloc.free(id);
    if (completion.resolved_provider) |provider| alloc.free(@constCast(provider));
    for (completion.tool_calls) |call| {
        alloc.free(call.id);
        alloc.free(call.name);
        alloc.free(call.arguments_json);
        if (call.provisional_id) |provisional_id| alloc.free(provisional_id);
        if (call.provider_result) |provider_result| alloc.free(provider_result);
    }
    if (completion.tool_calls.len > 0) alloc.free(completion.tool_calls);
    if (completion.provider_failure_detail) |detail| alloc.free(@constCast(detail));
    if (completion.provider_state_json) |state| alloc.free(state);
    completion.* = .{};
}

fn clippedDupe(alloc: std.mem.Allocator, text: []const u8, max_bytes: usize) ![]u8 {
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    const clipped = trimmed[0..@min(trimmed.len, max_bytes)];
    return try alloc.dupe(u8, clipped);
}

fn replaceProviderFailureDetail(alloc: std.mem.Allocator, current: *?[]u8, text: []const u8) !void {
    if (text.len == 0) return;
    const owned = try clippedDupe(alloc, text, provider_failure_detail_max_bytes);
    if (owned.len == 0) {
        alloc.free(owned);
        return;
    }
    if (current.*) |old| alloc.free(old);
    current.* = owned;
}

fn replaceProviderFailureMessage(
    alloc: std.mem.Allocator,
    current: *?[]u8,
    text: []const u8,
) !void {
    const combined = try alloc.print("provider_error: {s}", .{text});
    defer alloc.free(combined);
    try replaceProviderFailureDetail(alloc, current, combined);
}

fn jsonValueString(value: std.json.Value) ?[]const u8 {
    return if (value == .string and value.string.len > 0) value.string else null;
}

fn isGatewayStreamTimeoutCode(value: std.json.Value) bool {
    const text = jsonValueString(value) orelse return false;
    return std.mem.eql(u8, text, "gateway_stream_timeout");
}

fn objectHasGatewayStreamTimeout(object: std.json.ObjectMap) bool {
    if (object.get("code")) |value| {
        if (isGatewayStreamTimeoutCode(value)) return true;
    }
    if (object.get("type")) |value| {
        if (isGatewayStreamTimeoutCode(value)) return true;
    }
    return false;
}

fn providerFailureCause(root: std.json.Value) ?types.ProviderFailureCause {
    if (root != .object) return null;
    const object = root.object;
    if (objectHasGatewayStreamTimeout(object)) return .gateway_stream_timeout;

    inline for (.{ "error", "providerError" }) |key| {
        if (object.get(key)) |value| {
            if (value == .object and objectHasGatewayStreamTimeout(value.object)) {
                return .gateway_stream_timeout;
            }
        }
    }
    if (object.get("finishReason")) |value| {
        if (value == .object) {
            if (value.object.get("raw")) |raw| {
                if (isGatewayStreamTimeoutCode(raw)) return .gateway_stream_timeout;
            }
        }
    }
    return null;
}

const transient_provider_error_codes = [_][]const u8{
    "server_error",
    "internal_server_error",
    "api_error",
    "provider_error",
    "provider_down",
    "provider_unavailable",
    "no_available_providers",
    "service_unavailable",
    "bad_gateway",
    "overloaded",
    "overloaded_error",
    "timeout_error",
    "gateway_timeout",
    "gateway_stream_terminated",
};

const rate_limit_error_codes = [_][]const u8{
    "rate_limit_exceeded",
    "rate_limit_error",
    "rate_limited",
    "too_many_requests",
};

const non_retryable_error_codes = [_][]const u8{
    "invalid_request_error",
    "invalid_prompt",
    "context_length_exceeded",
    "authentication_error",
    "permission_error",
    "model_not_found",
    "api_key_required",
    "credit_card_required",
    "RestrictedProvidersError",
    "no_providers_available",
};

const quota_error_codes = [_][]const u8{
    "insufficient_quota",
};

const error_type_names = [_][]const u8{
    "error",
    "AI_APICallError",
};

const ErrorEventClass = enum {
    uncoded,
    transient,
    stream_timeout,
    rate_limited,
    non_retryable,
    content_filter,

    fn decides(current: ?ErrorEventClass, next: ErrorEventClass) bool {
        const held = current orelse return true;
        return next.rank() > held.rank();
    }

    fn rank(self: ErrorEventClass) u2 {
        return switch (self) {
            .uncoded => 0,
            .transient => 1,
            .stream_timeout => 2,
            .rate_limited, .non_retryable, .content_filter => 3,
        };
    }
};

fn errorEventClass(root: std.json.Value) ErrorEventClass {
    if (isContentFilterBlock(root)) return .content_filter;
    const status_class = if (providerErrorEventStatus(root)) |status| httpStatusClass(status) else null;
    const code = providerErrorEventCode(root) orelse return status_class orelse .uncoded;
    return recognizedCodeClass(code) orelse status_class orelse .non_retryable;
}

const content_filter_block_code = "invalid_request_error";
const content_filter_block_phrase = "Output blocked by content filtering policy";

fn isContentFilterBlock(root: std.json.Value) bool {
    const source = providerErrorEventSource(root) orelse return false;
    if (!std.mem.eql(u8, source.code, content_filter_block_code)) return false;
    const message_value = source.object.get("message") orelse return false;
    const message = jsonValueString(message_value) orelse return false;
    if (std.mem.find(u8, message, content_filter_block_phrase) == null) return false;
    return statusesAllowContentFilterBlock(root, source.object);
}

fn statusesAllowContentFilterBlock(root: std.json.Value, source: std.json.ObjectMap) bool {
    const bad_request_status = 400;
    if (root != .object) return false;
    if (!statusCodeFieldIsAbsentOr(root.object, bad_request_status)) return false;
    if (!statusCodeFieldIsAbsentOr(source, bad_request_status)) return false;
    if (source.get("param")) |param| {
        if (param == .object and !statusCodeFieldIsAbsentOr(param.object, bad_request_status)) return false;
    }
    inline for (.{ "error", "providerError" }) |key| {
        if (root.object.get(key)) |err| {
            if (err == .object) {
                if (!statusCodeFieldIsAbsentOr(err.object, bad_request_status)) return false;
                if (err.object.get("param")) |param| {
                    if (param == .object and !statusCodeFieldIsAbsentOr(param.object, bad_request_status)) return false;
                }
            }
        }
    }
    return true;
}

fn statusCodeFieldIsAbsentOr(object: std.json.ObjectMap, status: i64) bool {
    const value = object.get("statusCode") orelse return true;
    return value == .integer and value.integer == status;
}

fn recognizedCodeClass(code: []const u8) ?ErrorEventClass {
    if (std.mem.eql(u8, code, "gateway_stream_timeout")) return .stream_timeout;
    for (transient_provider_error_codes) |transient| {
        if (std.mem.eql(u8, code, transient)) return .transient;
    }
    for (rate_limit_error_codes) |rate_limit| {
        if (std.mem.eql(u8, code, rate_limit)) return .rate_limited;
    }
    for (non_retryable_error_codes ++ quota_error_codes) |non_retryable| {
        if (std.mem.eql(u8, code, non_retryable)) return .non_retryable;
    }
    return null;
}

pub fn httpFailureKind(
    alloc: std.mem.Allocator,
    kind: agent_stream_provider.FailureKind,
    body: ?[]const u8,
) agent_stream_provider.FailureKind {
    if (kind != .rate_limited) return kind;
    const text = body orelse return kind;
    return if (errorBodyNamesQuota(alloc, text)) .quota_exhausted else kind;
}

fn errorBodyNamesQuota(alloc: std.mem.Allocator, body: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return false;
    defer parsed.deinit();
    const code = providerErrorEventCode(parsed.value) orelse return false;
    for (quota_error_codes) |quota| {
        if (std.mem.eql(u8, code, quota)) return true;
    }
    return false;
}

fn httpStatusClass(status: u16) ?ErrorEventClass {
    if (status == 429) return .rate_limited;
    if (types.isRetryableServerStatus(status)) return .transient;
    if (status >= 400 and status <= 599) return .non_retryable;
    return null;
}

fn streamFailureCause(
    class: ?ErrorEventClass,
    finish: ?types.ProviderFinishReason,
    finish_timeout: bool,
) ?types.ProviderFailureCause {
    if (finish == .content_filter) return null;
    const error_or_missing = finish == null or finish == .provider_error;
    if (!error_or_missing) {
        return if (finish_timeout or class == .stream_timeout) .gateway_stream_timeout else null;
    }
    const error_finish = finish != null;
    const event = class orelse {
        if (finish_timeout) return .gateway_stream_timeout;
        return if (error_finish) .unexplained_error_finish else null;
    };
    return switch (event) {
        .content_filter => null,
        .non_retryable => .non_retryable,
        .rate_limited => .rate_limited,
        .stream_timeout => .gateway_stream_timeout,
        .transient => if (finish_timeout) .gateway_stream_timeout else null,
        .uncoded => if (finish_timeout)
            .gateway_stream_timeout
        else if (error_finish)
            .uncoded_error
        else
            null,
    };
}

fn finishFromErrorEvents(
    class: ErrorEventClass,
    finish: ?types.ProviderFinishReason,
) ?types.ProviderFinishReason {
    const error_or_missing = finish == null or finish == .provider_error;
    if (class == .content_filter and error_or_missing) return .content_filter;
    if (finish != null) return finish;
    return switch (class) {
        .transient, .rate_limited, .non_retryable => .provider_error,
        .uncoded, .stream_timeout, .content_filter => null,
    };
}

fn providerErrorEventStatus(root: std.json.Value) ?u16 {
    if (root != .object) return null;
    if (statusCodeField(root.object)) |status| return status;
    const err = root.object.get("error") orelse return null;
    if (err != .object) return null;
    if (statusCodeField(err.object)) |status| return status;
    const param = err.object.get("param") orelse return null;
    if (param != .object) return null;
    return statusCodeField(param.object);
}

fn statusCodeField(object: std.json.ObjectMap) ?u16 {
    const value = object.get("statusCode") orelse return null;
    if (value != .integer or value.integer < 100 or value.integer > 599) return null;
    return @intCast(value.integer);
}

const ErrorEventSource = struct {
    code: []const u8,
    object: std.json.ObjectMap,
};

fn providerErrorEventCode(root: std.json.Value) ?[]const u8 {
    const source = providerErrorEventSource(root) orelse return null;
    return source.code;
}

fn providerErrorEventSource(root: std.json.Value) ?ErrorEventSource {
    if (root != .object) return null;
    if (root.object.get("code")) |value| {
        if (jsonValueString(value)) |code| return .{ .code = code, .object = root.object };
    }
    inline for (.{ "error", "providerError" }) |key| {
        if (root.object.get(key)) |value| {
            if (value == .object) {
                if (errorObjectSource(value.object)) |source| return source;
            }
        }
    }
    return null;
}

fn errorObjectSource(object: std.json.ObjectMap) ?ErrorEventSource {
    if (errorObjectOwnCode(object)) |code| return .{ .code = code, .object = object };
    const nested = nestedErrorObject(object) orelse return null;
    const code = errorObjectOwnCode(nested) orelse return null;
    return .{ .code = code, .object = nested };
}

fn errorObjectOwnCode(object: std.json.ObjectMap) ?[]const u8 {
    if (object.get("code")) |value| {
        if (jsonValueString(value)) |code| return code;
    }
    return errorObjectType(object);
}

fn errorObjectType(object: std.json.ObjectMap) ?[]const u8 {
    const value = object.get("type") orelse return null;
    const kind = jsonValueString(value) orelse return null;
    for (error_type_names) |name| {
        if (std.mem.eql(u8, kind, name)) return null;
    }
    return kind;
}

fn nestedErrorObject(object: std.json.ObjectMap) ?std.json.ObjectMap {
    if (object.get("code")) |value| {
        if (jsonValueString(value) != null) return null;
    }
    if (errorObjectType(object) != null) return null;
    const nested = object.get("error") orelse return null;
    return if (nested == .object) nested.object else null;
}

fn captureProviderFailureObject(
    alloc: std.mem.Allocator,
    current: *?[]u8,
    object: std.json.ObjectMap,
    include_type: bool,
) !bool {
    if (include_type) {
        if (nestedErrorObject(object)) |nested| {
            if (try captureErrorObjectFields(alloc, current, nested, true)) return true;
        }
    }
    return captureErrorObjectFields(alloc, current, object, include_type);
}

fn captureErrorObjectFields(
    alloc: std.mem.Allocator,
    current: *?[]u8,
    object: std.json.ObjectMap,
    include_type: bool,
) !bool {
    const code = detailCode(object, include_type);
    const message = if (object.get("message")) |value| jsonValueString(value) else null;
    if (code) |code_text| {
        if (message) |message_text| {
            const combined = try alloc.print("{s}: {s}", .{ code_text, message_text });
            defer alloc.free(combined);
            try replaceProviderFailureDetail(alloc, current, combined);
            return true;
        }
    }

    const message_keys = [_][]const u8{ "message", "detail", "details", "reason" };
    for (&message_keys) |key| {
        if (object.get(key)) |value| {
            if (jsonValueString(value)) |text| {
                try replaceProviderFailureMessage(alloc, current, text);
                return true;
            }
        }
    }
    if (code) |code_text| {
        try replaceProviderFailureDetail(alloc, current, code_text);
        return true;
    }
    return false;
}

fn detailCode(object: std.json.ObjectMap, include_type: bool) ?[]const u8 {
    if (object.get("code")) |value| return jsonValueString(value);
    if (!include_type) return null;
    const value = object.get("type") orelse return null;
    const kind = jsonValueString(value) orelse return null;
    return if (std.mem.eql(u8, kind, "error")) null else kind;
}

fn captureProviderFailureDetail(alloc: std.mem.Allocator, current: *?[]u8, root: std.json.Value) !void {
    if (root != .object or current.* != null) return;
    if (try captureProviderFailureObject(alloc, current, root.object, false)) return;
    if (root.object.get("error")) |value| {
        if (jsonValueString(value)) |text| {
            try replaceProviderFailureMessage(alloc, current, text);
            return;
        }
        if (value == .object) {
            if (try captureProviderFailureObject(alloc, current, value.object, true)) return;
            try replaceProviderFailureRendered(alloc, current, value);
            return;
        }
    }
    if (root.object.get("providerError")) |value| {
        if (jsonValueString(value)) |text| {
            try replaceProviderFailureMessage(alloc, current, text);
            return;
        }
        if (value == .object) {
            if (try captureProviderFailureObject(alloc, current, value.object, true)) return;
        }
        try replaceProviderFailureRendered(alloc, current, value);
    }
}

const max_rendered_detail_depth = 32;

fn replaceProviderFailureRendered(alloc: std.mem.Allocator, current: *?[]u8, value: std.json.Value) !void {
    if (jsonNestsDeeperThan(value, max_rendered_detail_depth)) {
        debug_trace.logf("stream", "provider failure detail nests past {d} levels; using the provider_error label", .{max_rendered_detail_depth});
        try replaceProviderFailureDetail(alloc, current, "provider_error");
        return;
    }
    const rendered = try stringifyJsonValueOwned(alloc, value);
    defer alloc.free(rendered);
    try replaceProviderFailureDetail(alloc, current, rendered);
}

fn jsonNestsDeeperThan(value: std.json.Value, comptime limit: usize) bool {
    const Frame = struct { items: []const std.json.Value, next: usize = 0 };
    var stack: [limit]Frame = undefined;
    const root_items = jsonContainerItems(value) orelse return false;
    if (limit == 0) return true;
    stack[0] = .{ .items = root_items };
    var depth: usize = 1;
    while (depth > 0) {
        const top = &stack[depth - 1];
        if (top.next == top.items.len) {
            depth -= 1;
            continue;
        }
        const child = top.items[top.next];
        top.next += 1;
        const items = jsonContainerItems(child) orelse continue;
        if (depth == limit) return true;
        stack[depth] = .{ .items = items };
        depth += 1;
    }
    return false;
}

fn jsonContainerItems(value: std.json.Value) ?[]const std.json.Value {
    return switch (value) {
        .object => |object| object.values(),
        .array => |array| array.items,
        else => null,
    };
}

fn materializeToolCalls(
    alloc: std.mem.Allocator,
    accumulators: []const SseToolCallAccumulator,
) ![]const types.ToolCall {
    if (accumulators.len == 0) return &.{};

    const calls = try alloc.alloc(types.ToolCall, accumulators.len);
    var initialized: usize = 0;
    errdefer {
        for (calls[0..initialized]) |call| {
            alloc.free(call.id);
            alloc.free(call.name);
            alloc.free(call.arguments_json);
            if (call.provisional_id) |provisional_id| alloc.free(provisional_id);
            if (call.provider_result) |provider_result| alloc.free(provider_result);
        }
        alloc.free(calls);
    }

    for (accumulators, 0..) |acc, i| {
        const id = try alloc.dupe(u8, acc.id.items);
        errdefer alloc.free(id);
        const name = try alloc.dupe(u8, acc.name.items);
        errdefer alloc.free(name);
        const arguments = try alloc.dupe(u8, acc.arguments.items);
        errdefer alloc.free(arguments);
        const provisional_id = if (acc.provisional_id.items.len > 0)
            try alloc.dupe(u8, acc.provisional_id.items)
        else
            null;
        errdefer if (provisional_id) |value| alloc.free(value);
        const provider_result = if (acc.provider_result_state == .final)
            if (acc.provider_result) |result| try alloc.dupe(u8, result) else null
        else
            null;
        errdefer if (provider_result) |result| alloc.free(result);

        calls[i] = .{
            .id = id,
            .name = name,
            .arguments_json = arguments,
            .argument_integrity = acc.argument_integrity,
            .argument_diagnostic = acc.argument_diagnostic,
            .provisional_id = provisional_id,
            .provider_result = provider_result,
            .final_identity = acc.final_identity,
            .provenance = acc.provenance,
        };
        initialized += 1;
    }

    return calls;
}

fn extractFirstJsonStringValue(args: []const u8) ?[]const u8 {
    const colon = std.mem.findScalar(u8, args, ':') orelse return null;
    var i = colon + 1;
    while (i < args.len and args[i] == ' ') : (i += 1) {}
    if (i >= args.len or args[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < args.len) : (i += 1) {
        if (args[i] == '\\') {
            i += 1;
            continue;
        }
        if (args[i] == '"') return args[start..i];
    }
    return null;
}

fn finish_reason_label(finish_reason: ?types.ProviderFinishReason) []const u8 {
    return if (finish_reason) |reason| reason.label() else "(none)";
}

fn traceSseTermination(trace: ?ResolvedModelTrace, cause: []const u8, finish_reason: ?types.ProviderFinishReason) void {
    debug_trace.logf("stream", "termination cause={s} finish_reason={s}", .{
        cause,
        finish_reason_label(finish_reason),
    });
    if (trace) |resolved| {
        debug_trace.eventf("gateway", "sse_termination", resolved.ctx, "cause={s} finish_reason={s}", .{
            cause,
            finish_reason_label(finish_reason),
        });
    }
}

const SseFinishEvent = struct {
    finish_reason: types.ProviderFinishReason,
    raw: types.ProviderFinishRaw = .{},
    usage: types.Usage = .{},
};

const SseFinishParseError = error{
    InvalidProviderFinishReason,
    UnknownProviderFinishReason,
};

fn parseSseFinishEvent(
    alloc: std.mem.Allocator,
    root: std.json.Value,
    provider_failure_detail: *?[]u8,
) !SseFinishEvent {
    const finish_reason = try parseSseFinishReason(root);
    if (finish_reason == .provider_error) {
        try captureProviderFailureDetail(alloc, provider_failure_detail, root);
    }
    return .{
        .finish_reason = finish_reason,
        .raw = parseSseFinishRaw(root),
        .usage = parseSseUsage(root),
    };
}

fn parseSseFinishRaw(root: std.json.Value) types.ProviderFinishRaw {
    if (root != .object) return .{};
    const finish_reason = root.object.get("finishReason") orelse return .{};
    if (finish_reason != .object) return .{};
    const raw = finish_reason.object.get("raw") orelse return .{};
    if (raw != .string) return .{};
    return .init(raw.string);
}

fn parseSseFinishReason(root: std.json.Value) SseFinishParseError!types.ProviderFinishReason {
    if (root != .object) return error.InvalidProviderFinishReason;
    const finish_reason_value = root.object.get("finishReason") orelse
        return error.InvalidProviderFinishReason;
    if (finish_reason_value != .object) return error.InvalidProviderFinishReason;
    const unified_value = finish_reason_value.object.get("unified") orelse
        return error.InvalidProviderFinishReason;
    if (unified_value != .string) return error.InvalidProviderFinishReason;
    return types.ProviderFinishReason.parse_unified(unified_value.string) orelse
        error.UnknownProviderFinishReason;
}

fn parseSseUsage(root: std.json.Value) types.Usage {
    if (root != .object) return .{};
    const usage_value = root.object.get("usage") orelse return .{};
    if (usage_value != .object) return .{};
    return .{
        .input_tokens = parseSseTokenTotal(usage_value, "inputTokens"),
        .output_tokens = parseSseTokenTotal(usage_value, "outputTokens"),
        .cache_read_tokens = parseSseTokenDetail(usage_value, "inputTokens", "cacheRead"),
        .cache_write_tokens = parseSseTokenDetail(usage_value, "inputTokens", "cacheWrite"),
        .reasoning_tokens = parseSseTokenDetail(usage_value, "outputTokens", "reasoning"),
    };
}

fn parseSseTokenDetail(usage_value: std.json.Value, section: []const u8, key: []const u8) ?u64 {
    const section_value = usage_value.object.get(section) orelse return null;
    if (section_value != .object) return null;
    const detail = section_value.object.get(key) orelse return null;
    if (detail != .integer or detail.integer < 0) return null;
    return @intCast(detail.integer);
}

fn parseSseTokenTotal(usage_value: std.json.Value, key: []const u8) ?u64 {
    if (usage_value != .object) return null;
    const token_value = usage_value.object.get(key) orelse return null;
    if (token_value != .object) return null;
    const total_value = token_value.object.get("total") orelse return null;
    if (total_value != .integer or total_value.integer < 0) return null;
    return @intCast(total_value.integer);
}

fn parseSseResolvedProvider(alloc: std.mem.Allocator, root: std.json.Value) ?[]const u8 {
    if (root != .object) return null;
    const provider_metadata = root.object.get("providerMetadata") orelse return null;
    if (provider_metadata != .object) return null;
    const gateway = provider_metadata.object.get("gateway") orelse return null;
    if (gateway != .object) return null;
    const routing = gateway.object.get("routing") orelse return null;
    if (routing != .object) return null;
    const provider_value = routing.object.get("finalProvider") orelse
        routing.object.get("resolvedProvider") orelse return null;
    if (provider_value != .string or provider_value.string.len == 0 or
        provider_value.string.len > 128) return null;
    for (provider_value.string) |byte| {
        if (byte < 0x21 or byte > 0x7e) return null;
    }
    return alloc.dupe(u8, provider_value.string) catch null;
}

fn parseSseServiceTier(root: std.json.Value) ?types.ProviderServiceTier {
    if (root != .object) return null;
    const provider_metadata = root.object.get("providerMetadata") orelse
        root.object.get("provider_metadata") orelse return null;
    if (provider_metadata != .object) return null;
    const gateway = provider_metadata.object.get("gateway") orelse return null;
    if (gateway != .object) return null;
    const service_tier = gateway.object.get("serviceTier") orelse return null;
    if (service_tier != .string) return null;
    return types.ProviderServiceTier.parse(service_tier.string);
}

fn captureGenerationMetadata(
    alloc: std.mem.Allocator,
    root: std.json.Value,
    generation_id: *?[]u8,
    invalid: *bool,
) !void {
    if (root != .object) return;
    const provider_metadata = root.object.get("providerMetadata") orelse return;
    if (provider_metadata != .object) {
        invalid.* = true;
        return;
    }
    const gateway = provider_metadata.object.get("gateway") orelse return;
    if (gateway != .object) {
        invalid.* = true;
        return;
    }
    const generation_value = gateway.object.get("generationId") orelse return;
    if (generation_value != .string or !types.validGatewayGenerationId(generation_value.string)) {
        invalid.* = true;
        return;
    }
    if (generation_id.*) |existing| {
        if (!std.mem.eql(u8, existing, generation_value.string)) invalid.* = true;
        return;
    }
    generation_id.* = try alloc.dupe(u8, generation_value.string);
}

pub fn consumeGatewaySseStream(
    alloc: std.mem.Allocator,
    reader: *std.Io.Reader,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    on_reasoning_chunk: ?StreamCallback,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
    conversation: tool_call_ids.Conversation,
) !types.ModelCompletion {
    return consumeSseStreamTraced(
        alloc,
        reader,
        callback_ctx,
        on_content_chunk,
        on_tool_start,
        on_reasoning_chunk,
        null,
        null,
        cancel_flag,
        null,
        null,
        content_capture_limit,
        null,
        conversation,
    );
}

const SseStreamScope = struct {
    alloc: std.mem.Allocator,
    on_error: bool = false,
    content_buf: std.ArrayList(u8) = .empty,
    content_buf_live: bool = false,
    replay: GatewayReplayBuilder = undefined,
    replay_live: bool = false,
    call_ids: ?SseCallIds = null,
    event_arena: std.heap.ArenaAllocator = undefined,
    event_arena_live: bool = false,
    streamed_tool_inputs: std.ArrayList(SseStreamedToolInput) = .empty,
    streamed_tool_inputs_live: bool = false,
    tool_accumulators: std.ArrayList(SseToolCallAccumulator) = .empty,
    tool_accumulators_live: bool = false,
    finish_resolved_provider: ?[]const u8 = null,
    generation_id: ?[]u8 = null,
    resolved_model: ?[]u8 = null,
    provider_failure_detail: ?[]u8 = null,
    event_reader: sse.Reader = undefined,
    event_reader_live: bool = false,
    completion: ?*types.ModelCompletion = null,

    noinline fn release(self: *SseStreamScope) void {
        const alloc = self.alloc;
        if (self.on_error) {
            if (self.completion) |completion| deinitGatewayCompletion(alloc, completion);
        }
        if (self.event_reader_live) self.event_reader.deinit(alloc);
        if (self.provider_failure_detail) |detail| alloc.free(detail);
        if (self.resolved_model) |model| alloc.free(model);
        if (self.generation_id) |id| alloc.free(id);
        if (self.finish_resolved_provider) |provider| alloc.free(@constCast(provider));
        if (self.tool_accumulators_live) {
            for (self.tool_accumulators.items) |*acc| acc.deinit(alloc);
            self.tool_accumulators.deinit(alloc);
        }
        if (self.streamed_tool_inputs_live) {
            for (self.streamed_tool_inputs.items) |*record| record.deinit(alloc);
            self.streamed_tool_inputs.deinit(alloc);
        }
        if (self.event_arena_live) mem_utils.deinit_arena(self.event_arena);
        if (self.call_ids) |*ids| ids.deinit(alloc);
        if (self.replay_live) self.replay.deinit();
        if (self.content_buf_live) self.content_buf.deinit(alloc);
    }
};

fn consumeSseStreamTraced(
    alloc: std.mem.Allocator,
    reader: *std.Io.Reader,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    on_reasoning_chunk: ?StreamCallback,
    on_tool_input_chunk: ?StreamCallback,
    on_tool_input_progress: ?ToolInputProgressCallback,
    cancel_flag: *std.atomic.Value(bool),
    resolved_model_trace: ?ResolvedModelTrace,
    expected_provider_tool_name: ?[]const u8,
    content_capture_limit: ?usize,
    progress_watch: ?*ConnectedRequestWatch,
    conversation: tool_call_ids.Conversation,
) !types.ModelCompletion {
    var scope = SseStreamScope{ .alloc = alloc };
    defer scope.release();
    errdefer scope.on_error = true;

    scope.content_buf_live = true;
    scope.replay = .{ .alloc = alloc };
    scope.replay_live = true;
    scope.call_ids = try SseCallIds.init(alloc, conversation);
    var text_messages: TextMessageBoundary = .{};
    scope.event_arena = std.heap.ArenaAllocator.init(alloc);
    scope.event_arena_live = true;
    scope.streamed_tool_inputs_live = true;
    scope.tool_accumulators_live = true;

    var finish_reason_holder: ?types.ProviderFinishReason = null;
    var finish_raw: types.ProviderFinishRaw = .{};
    var finish_usage: types.Usage = .{};
    var finish_service_tier: ?types.ProviderServiceTier = null;
    var generation_metadata_invalid = false;
    var provider_result_identity_failure: ?types.ProviderResultIdentityFailure = null;
    var finish_timeout = false;
    var error_event_class: ?ErrorEventClass = null;
    var data_event_count: usize = 0;

    scope.event_reader = .{ .max_event_bytes = max_sse_event_line_bytes };
    scope.event_reader_live = true;

    while (true) {
        if (cancel_flag.load(.seq_cst)) {
            traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
            break;
        }

        const payload = scope.event_reader.next(alloc, reader, cancel_flag) catch |err| switch (err) {
            error.EventTooLarge => return error.GatewaySseEventTooLarge,
            error.Cancelled => {
                traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
                break;
            },
            error.ReadFailed => {
                if (cancel_flag.load(.seq_cst)) {
                    traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
                    break;
                }
                traceSseTermination(resolved_model_trace, "read_failure", finish_reason_holder);
                return error.ReadFailed;
            },
            else => return err,
        };
        const json_text = payload orelse {
            traceSseTermination(resolved_model_trace, "eof_without_finish", finish_reason_holder);
            break;
        };
        if (progress_watch) |watch| watch.markStreamProgress();
        if (std.mem.eql(u8, json_text, "[DONE]")) {
            traceSseTermination(resolved_model_trace, "done_without_finish", finish_reason_holder);
            break;
        }
        data_event_count += 1;

        defer _ = scope.event_arena.reset(.retain_capacity);
        if (json_depth.exceeds(json_text)) {
            debug_trace.logf("sse", "event type=too_deep bytes={d} max_depth={d}", .{ json_text.len, json_depth.max_depth });
            return error.InvalidGatewaySseEvent;
        }
        var root = std.json.parseFromSliceLeaky(std.json.Value, scope.event_arena.allocator(), json_text, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err == error.DuplicateField) {
                debug_trace.logf("sse", "event type=duplicate_key bytes={d}", .{json_text.len});
                return error.InvalidGatewaySseEvent;
            }
            traceMalformedSseEvent(json_text.len);
            return error.MalformedGatewaySseEvent;
        };
        traceParsedSseEvent(alloc, root, json_text.len);
        if (root != .object) continue;
        try captureGenerationMetadata(
            alloc,
            root,
            &scope.generation_id,
            &generation_metadata_invalid,
        );

        const type_val = root.object.get("type") orelse continue;
        if (type_val != .string) continue;
        const event_type = type_val.string;
        try scope.call_ids.?.rewrite(alloc, scope.event_arena.allocator(), &root, event_type, expected_provider_tool_name);

        const separated = text_messages.observe(event_type, root);
        if (separated) {
            const separator = types.ProviderReplay.message_separator;
            try scope.content_buf.appendSlice(alloc, capturedText(separator, content_capture_limit, scope.content_buf.items.len));
            on_content_chunk(callback_ctx, separator);
        }
        if (content_capture_limit == null) try scope.replay.observe(root, scope.content_buf.items.len, separated);

        if (std.mem.eql(u8, event_type, "response-metadata")) {
            if (root.object.get("modelId")) |model_val| {
                if (model_val == .string and model_val.string.len > 0 and model_val.string.len <= durable_model.max_bytes) {
                    if (scope.resolved_model) |existing| {
                        if (!std.mem.eql(u8, existing, model_val.string)) {
                            generation_metadata_invalid = true;
                        }
                    } else {
                        scope.resolved_model = try alloc.dupe(u8, model_val.string);
                    }
                } else {
                    generation_metadata_invalid = true;
                }
            }
            if (resolved_model_trace) |trace| {
                if (root.object.get("modelId")) |model_val| {
                    if (model_val == .string and model_val.string.len > 0) {
                        traceResolvedModelOnce(trace.requested_model, "sse.response-metadata.modelId", model_val.string, trace.ctx);
                    }
                }
            }
        } else if (std.mem.eql(u8, event_type, "error")) {
            const event_class = errorEventClass(root);
            if (ErrorEventClass.decides(error_event_class, event_class)) {
                error_event_class = event_class;
                if (scope.provider_failure_detail) |earlier| alloc.free(earlier);
                scope.provider_failure_detail = null;
            }
            try captureProviderFailureDetail(alloc, &scope.provider_failure_detail, root);
        } else if (std.mem.eql(u8, event_type, "text-delta")) {
            if (root.object.get("delta")) |delta_val| {
                if (delta_val == .string and delta_val.string.len > 0) {
                    try scope.content_buf.appendSlice(alloc, capturedText(delta_val.string, content_capture_limit, scope.content_buf.items.len));
                    on_content_chunk(callback_ctx, delta_val.string);
                }
            }
        } else if (std.mem.eql(u8, event_type, "reasoning-delta")) {
            if (on_reasoning_chunk) |callback| {
                if (root.object.get("delta")) |delta_val| {
                    if (delta_val == .string and delta_val.string.len > 0) {
                        callback(callback_ctx, delta_val.string);
                    }
                }
            }
        } else if (std.mem.eql(u8, event_type, "tool-input-start")) {
            const id = streamedToolInputId(root, .invalid_start) orelse continue;
            const name = if (root.object.get("toolName")) |name_value|
                if (name_value == .string) name_value.string else ""
            else
                "";

            if (findStreamedToolInput(scope.streamed_tool_inputs.items, id)) |index| {
                const existing = &scope.streamed_tool_inputs.items[index];
                if (existing.state != .open) {
                    traceStreamStateAnomaly(.late_start);
                } else if (!std.mem.eql(u8, existing.name.items, name)) {
                    traceStreamStateAnomaly(.conflicting_start);
                }
                continue;
            }

            var record = try initStreamedToolInput(alloc, id, name);
            scope.streamed_tool_inputs.append(alloc, record) catch |err| {
                record.deinit(alloc);
                return err;
            };
            if (name.len > 0) {
                if (on_tool_start) |cb| cb(callback_ctx, id, name, null, null);
            }
        } else if (std.mem.eql(u8, event_type, "tool-input-delta") or
            std.mem.eql(u8, event_type, "tool-input-end"))
        {
            const is_delta = std.mem.eql(u8, event_type, "tool-input-delta");
            const anomaly: StreamStateAnomaly = if (is_delta)
                .unmatched_or_late_delta
            else
                .unmatched_or_duplicate_end;
            const id = streamedToolInputId(root, anomaly) orelse continue;
            const index = findStreamedToolInput(scope.streamed_tool_inputs.items, id) orelse {
                traceStreamStateAnomaly(anomaly);
                continue;
            };
            const record = &scope.streamed_tool_inputs.items[index];
            if (record.state != .open) {
                traceStreamStateAnomaly(anomaly);
                continue;
            }
            if (is_delta) {
                const delta_value = root.object.get("delta") orelse continue;
                if (delta_value != .string) continue;
                try record.arguments.appendSlice(alloc, delta_value.string);
                if (on_tool_input_chunk) |callback| callback(callback_ctx, delta_value.string);
                if (on_tool_input_progress) |callback| callback(callback_ctx, record.id.items, record.arguments.items);
            } else {
                record.state = .ended;
            }
        } else if (std.mem.eql(u8, event_type, "tool-call")) {
            var acc: SseToolCallAccumulator = .{
                .id = .empty,
                .name = .empty,
                .arguments = .empty,
            };
            var acc_owned = true;
            defer if (acc_owned) acc.deinit(alloc);

            acc.final_identity = finalToolIdentity(root.object.get("toolCallId"));
            if (acc.final_identity == .valid) {
                try acc.id.appendSlice(alloc, root.object.get("toolCallId").?.string);
            }

            var duplicate_final_id = false;
            if (acc.final_identity == .valid) {
                for (scope.tool_accumulators.items) |prior| {
                    if (prior.final_identity == .valid and
                        std.mem.eql(u8, prior.id.items, acc.id.items))
                    {
                        duplicate_final_id = true;
                        break;
                    }
                }
            }

            var stream_index = if (acc.final_identity == .valid)
                findStreamedToolInput(scope.streamed_tool_inputs.items, acc.id.items)
            else
                null;

            const final_name_value = root.object.get("toolName");
            if (final_name_value) |name_val| {
                if (name_val == .string) try acc.name.appendSlice(alloc, name_val.string);
            }
            if (acc.name.items.len == 0 and final_name_value == null) {
                if (stream_index) |index| {
                    try acc.name.appendSlice(alloc, scope.streamed_tool_inputs.items[index].name.items);
                }
            }

            var final_name_compatible = true;
            if (stream_index) |index| {
                if (final_name_value) |name_value| {
                    const record = &scope.streamed_tool_inputs.items[index];
                    if (name_value != .string or
                        !std.mem.eql(u8, name_value.string, record.name.items))
                    {
                        final_name_compatible = false;
                        setProviderResultFailure(
                            &provider_result_identity_failure,
                            .conflicting_tool_name,
                        );
                    }
                }
            }

            const final_input_state = if (root.object.get("input")) |input_value| blk: {
                const classified = try appendSupportedFinalInput(
                    alloc,
                    &acc.arguments,
                    input_value,
                    acc.id.items,
                    acc.name.items,
                );
                acc.argument_integrity = classified.integrity;
                acc.argument_diagnostic = classified.diagnostic;
                break :blk if (classified.integrity == .valid)
                    FinalToolInputState.valid
                else
                    FinalToolInputState.malformed;
            } else FinalToolInputState.absent;
            if (stream_index == null and
                final_input_state == .valid and
                final_name_compatible and
                acc.final_identity == .valid and
                !duplicate_final_id)
            {
                stream_index = try findEquivalentEndedStreamedToolInput(
                    alloc,
                    scope.streamed_tool_inputs.items,
                    acc.name.items,
                    acc.arguments.items,
                );
            }
            if (final_input_state == .absent and
                final_name_compatible and
                acc.final_identity == .valid and
                !duplicate_final_id)
            {
                if (stream_index) |index| {
                    const record = &scope.streamed_tool_inputs.items[index];
                    switch (record.state) {
                        .ended => {
                            const classified = try appendSerializedToolArguments(
                                alloc,
                                &acc.arguments,
                                record.arguments.items,
                                acc.id.items,
                                acc.name.items,
                                .streamed_fallback,
                            );
                            acc.argument_integrity = classified.integrity;
                            acc.argument_diagnostic = classified.diagnostic;
                        },
                        .open => setProviderResultFailure(
                            &provider_result_identity_failure,
                            .incomplete_streamed_input,
                        ),
                        .finalized => setProviderResultFailure(
                            &provider_result_identity_failure,
                            .invalid_tool_input,
                        ),
                    }
                } else {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .invalid_tool_input,
                    );
                }
            }

            if (root.object.get("providerExecuted")) |provider_value| {
                if (provider_value == .bool) {
                    if (provider_value.bool) acc.provenance = .provider_executed;
                } else {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .malformed_provider_executed,
                    );
                }
            } else if (expected_provider_tool_name) |expected_name| {
                if (final_name_compatible and
                    std.mem.eql(u8, acc.name.items, expected_name))
                {
                    acc.provenance = .provider_executed;
                }
            }

            if (stream_index) |index| {
                const record = &scope.streamed_tool_inputs.items[index];
                if (!std.mem.eql(u8, record.id.items, acc.id.items)) {
                    try acc.provisional_id.appendSlice(alloc, record.id.items);
                }
                if (final_name_compatible and
                    !record.label_sent and
                    acc.argument_integrity == .valid)
                {
                    if (on_tool_start) |cb| {
                        record.label_sent = true;
                        cb(callback_ctx, record.id.items, record.name.items, extractFirstJsonStringValue(acc.arguments.items), acc.arguments.items);
                    }
                }
            }

            try scope.tool_accumulators.append(alloc, acc);
            acc_owned = false;
            if (stream_index) |index| {
                scope.streamed_tool_inputs.items[index].state = .finalized;
            }
        } else if (std.mem.eql(u8, event_type, "tool-result")) {
            const result_identity = finalToolIdentity(root.object.get("toolCallId"));
            if (result_identity != .valid) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    switch (result_identity) {
                        .absent => .absent,
                        .empty => .empty,
                        .wrong_type => .wrong_type,
                        .valid => unreachable,
                    },
                );
                continue;
            }

            const result_id = root.object.get("toolCallId").?.string;
            var matched_index: ?usize = null;
            var match_count: usize = 0;
            for (scope.tool_accumulators.items, 0..) |candidate, i| {
                if (candidate.final_identity == .valid and std.mem.eql(u8, candidate.id.items, result_id)) {
                    match_count += 1;
                    matched_index = i;
                }
            }
            if (match_count != 1) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    if (match_count == 0) .unmatched else .ambiguous,
                );
                continue;
            }

            const acc = &scope.tool_accumulators.items[matched_index.?];
            if (acc.provenance != .provider_executed) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .provenance_contradiction,
                );
                continue;
            }
            if (acc.provider_result_state == .final) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .duplicate_result,
                );
                continue;
            }

            const preliminary = if (root.object.get("preliminary")) |preliminary_value| blk: {
                if (preliminary_value != .bool) {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .malformed_preliminary,
                    );
                    continue;
                }
                break :blk preliminary_value.bool;
            } else false;

            const result_value = root.object.get("result") orelse {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .missing_result,
                );
                continue;
            };
            if (result_value == .null) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .missing_result,
                );
                continue;
            }

            const owned_result = try stringifyJsonValueOwned(alloc, result_value);
            if (acc.provider_result) |old_result| alloc.free(old_result);
            acc.provider_result = owned_result;
            acc.provider_result_state = if (preliminary) .preliminary else .final;
        } else if (std.mem.eql(u8, event_type, "finish")) {
            finish_timeout = providerFailureCause(root) == .gateway_stream_timeout;
            const finish_event = parseSseFinishEvent(alloc, root, &scope.provider_failure_detail) catch |err| switch (err) {
                error.InvalidProviderFinishReason, error.UnknownProviderFinishReason => {
                    traceSseTermination(resolved_model_trace, "invalid_finish", null);
                    break;
                },
                else => return err,
            };
            finish_reason_holder = finish_event.finish_reason;
            finish_raw = finish_event.raw;
            finish_usage = finish_event.usage;
            scope.finish_resolved_provider = parseSseResolvedProvider(alloc, root);
            finish_service_tier = parseSseServiceTier(root);
            traceSseTermination(resolved_model_trace, "valid_finish", finish_reason_holder);
            break;
        }
    }

    var completion: types.ModelCompletion = .{};
    scope.completion = &completion;

    if (scope.content_buf.items.len > 0) {
        completion.content = try scope.content_buf.toOwnedSlice(alloc);
    }

    try scope.call_ids.?.restoreCallsSentAgain(alloc, scope.tool_accumulators.items);
    completion.tool_calls = try materializeToolCalls(alloc, scope.tool_accumulators.items);
    const compaction_finish = finish_reason_holder == .other and std.mem.eql(u8, finish_raw.slice(), "compaction");
    if (finish_reason_holder == .stop or finish_reason_holder == .tool_calls or compaction_finish) {
        completion.provider_state_json = try scope.replay.finish(completion.content orelse "", completion.tool_calls);
    } else if (finish_reason_holder == .length) {
        completion.provider_state_json = scope.replay.finish(completion.content orelse "", completion.tool_calls) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }

    if (error_event_class) |class| {
        const finish = finishFromErrorEvents(class, finish_reason_holder);
        if (finish != finish_reason_holder) {
            debug_trace.logf("stream", "sse error event decided finish class={s}", .{@tagName(class)});
        }
        finish_reason_holder = finish;
    }
    completion.provider_result_identity_failure = provider_result_identity_failure;
    completion.provider_failure_cause = streamFailureCause(error_event_class, finish_reason_holder, finish_timeout);
    completion.provider_failure_detail = scope.provider_failure_detail;
    scope.provider_failure_detail = null;
    completion.generation_id = scope.generation_id;
    scope.generation_id = null;
    completion.resolved_provider = scope.finish_resolved_provider;
    scope.finish_resolved_provider = null;
    completion.service_tier = finish_service_tier;
    completion.generation_metadata_invalid = generation_metadata_invalid;
    completion.finish_reason = finish_reason_holder;
    completion.finish_reason_raw = finish_raw;
    completion.usage = finish_usage;

    debug_trace.logf(
        "stream",
        "sse summary events={d} finish_reason={s} provider_finish_reason={s}",
        .{
            data_event_count,
            finish_reason_label(completion.finish_reason),
            completion.finish_reason_raw.slice(),
        },
    );

    return completion;
}

fn finalToolIdentity(value: ?std.json.Value) types.FinalToolIdentity {
    const actual = value orelse return .absent;
    if (actual != .string) return .wrong_type;
    return if (actual.string.len == 0) .empty else .valid;
}

const LoopbackGatewayMode = enum {
    reset_on_accept,
    tls_handshake_stall,
    request_send_stall,
    response_head_stall,
    response_body_stall,
    response_body_delayed_success,
    response_body_progress,
    retry_once,
    retry_once_then_success,
    success,
    success_capture,
    model_catalog_success,
    private_model_catalog_success,
    keep_alive_reuse,
    keep_alive_close_after_response,
    keep_alive_truncated_head_on_reuse,
    keep_alive_head_stall_on_reuse,
    keep_alive_partial_head_reset_on_reuse,
    reset_mid_request,
    reset_after_head_read,
    slow_terminal_chunk,
    never_terminating_body,
};

const LoopbackGatewayFixture = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    mode: LoopbackGatewayMode,
    hold_ms: u64,
    thread: ?std.Thread = null,
    server_open: bool = true,
    accept_started: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    accepted: std.atomic.Value(bool) = .init(false),
    accepted_count: std.atomic.Value(usize) = .init(0),
    requests_served: std.atomic.Value(usize) = .init(0),
    reached_stage: std.atomic.Value(bool) = .init(false),
    request_headers: [16 * 1024]u8 = undefined,
    request_headers_len: std.atomic.Value(usize) = .init(0),
    failure: ?anyerror = null,

    fn init(mode: LoopbackGatewayMode, hold_ms: u64) !@This() {
        var fixture: @This() = .{
            .server = undefined,
            .mode = mode,
            .hold_ms = hold_ms,
        };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        fixture.server = try address.listen(fixture.io(), .{ .reuse_address = true });
        return fixture;
    }

    fn start(self: *@This()) !void {
        std.debug.assert(self.thread == null);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *@This()) void {
        if (!self.server_open) return;

        self.stopping.store(true, .seq_cst);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.server.deinit(self.io());
        self.server_open = false;
    }

    fn port(self: *@This()) u16 {
        return self.server.socket.address.getPort();
    }

    fn io(self: *@This()) std.Io {
        return self.io_backend.io();
    }

    fn acceptNext(self: *@This(), zio: std.Io) testing_listener.AcceptError!?std.Io.net.Stream {
        return testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping);
    }

    fn waitForAcceptStart(self: *@This(), timeout_ms: u64) bool {
        return self.waitForSignal(&self.accept_started, timeout_ms);
    }

    fn waitForStageOrDone(self: *@This(), request_done: *std.atomic.Value(bool)) bool {
        var waited_ms: i64 = 0;
        while (!self.reached_stage.load(.seq_cst)) : (waited_ms += 1) {
            if (request_done.load(.seq_cst) or self.stopping.load(.seq_cst)) return false;
            if (waited_ms >= test_open_wait_limit_ms) return false;
            sleepBlocking(1);
        }
        return true;
    }

    fn waitForSignal(self: *@This(), signal: *std.atomic.Value(bool), timeout_ms: u64) bool {
        var remaining_ms = timeout_ms;
        while (remaining_ms > 0) : (remaining_ms -= 1) {
            if (signal.load(.seq_cst)) return true;
            if (self.stopping.load(.seq_cst)) return false;
            sleepBlocking(1);
        }
        return signal.load(.seq_cst);
    }

    fn sleepBlocking(milliseconds: u64) void {
        var sleep_io_backend: std.Io.Threaded = .init_single_threaded;
        sleep_io_backend.io().sleep(.fromMilliseconds(@intCast(milliseconds)), .real) catch {};
    }

    fn hold(self: *@This()) void {
        var remaining_ms = self.hold_ms;
        while (remaining_ms > 0 and !self.stopping.load(.seq_cst)) {
            const sleep_ms: u64 = @min(remaining_ms, 10);
            sleepBlocking(sleep_ms);
            remaining_ms -= sleep_ms;
        }
    }

    fn markStage(self: *@This()) void {
        self.reached_stage.store(true, .seq_cst);
    }

    fn captureRequestHeaders(self: *@This(), headers: []const u8) void {
        const len = @min(headers.len, self.request_headers.len);
        @memcpy(self.request_headers[0..len], headers[0..len]);
        self.request_headers_len.store(len, .seq_cst);
    }

    fn capturedHeaderValue(self: *@This(), name: []const u8) ?[]const u8 {
        const len = self.request_headers_len.load(.seq_cst);
        if (len == 0) return null;
        return rawHeaderValue(self.request_headers[0..len], name);
    }

    fn run(self: *@This()) void {
        self.runFallible() catch |err| {
            self.failure = err;
        };
    }

    fn runFallible(self: *@This()) !void {
        const zio = self.io();
        self.accept_started.store(true, .seq_cst);
        var stream = (try self.acceptNext(zio)) orelse return;
        defer stream.close(zio);
        if (self.stopping.load(.seq_cst)) return;
        self.accepted.store(true, .seq_cst);
        _ = self.accepted_count.fetchAdd(1, .seq_cst);

        switch (self.mode) {
            .reset_on_accept => {
                const reset_on_close: std.posix.linger = .{
                    .onoff = 1,
                    .linger = 0,
                };
                try std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.LINGER,
                    std.mem.asBytes(&reset_on_close),
                );
                self.markStage();
            },
            .tls_handshake_stall => {
                self.markStage();
                self.hold();
            },
            .request_send_stall => {
                const receive_buffer: c_int = 1024;
                std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.RCVBUF,
                    std.mem.asBytes(&receive_buffer),
                ) catch {};
                self.markStage();
                self.hold();
            },
            .response_head_stall => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                self.hold();
            },
            .response_body_stall => {
                try readLoopbackGatewayRequest(zio, stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"partial\",\"delta\":\"partial\"}\n\n",
                );
                self.markStage();
                self.hold();
            },
            .response_body_delayed_success => {
                try readLoopbackGatewayRequest(zio, stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n",
                );
                self.markStage();
                self.hold();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
            },
            .response_body_progress => {
                try readLoopbackGatewayRequest(zio, stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n",
                );
                self.markStage();
                for (0..30) |_| {
                    if (self.stopping.load(.seq_cst)) return;
                    writeLoopbackGatewayBytes(zio, stream, ": progress\n\n") catch return;
                    sleepBlocking(20);
                }
                self.hold();
            },
            .retry_once => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 503 Service Unavailable\r\n" ++
                        "Content-Length: 0\r\n" ++
                        "Connection: close\r\n\r\n",
                );
            },
            .retry_once_then_success => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 503 Service Unavailable\r\n" ++
                        "Content-Length: 0\r\n" ++
                        "Connection: close\r\n\r\n",
                );

                var recovered_stream = (try self.acceptNext(zio)) orelse return;
                defer recovered_stream.close(zio);
                _ = self.accepted_count.fetchAdd(1, .seq_cst);
                try readLoopbackGatewayRequest(zio, recovered_stream, self);
                try writeLoopbackGatewayBytes(
                    zio,
                    recovered_stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
            },
            .success => {
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
                self.hold();
            },
            .success_capture => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
                        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
                );
            },
            .model_catalog_success => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        loopback_model_catalog_json,
                );
            },
            .private_model_catalog_success => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                try writeLoopbackGatewayBytes(
                    zio,
                    stream,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        loopback_private_model_catalog_json,
                );
            },
            .keep_alive_reuse => {
                self.markStage();
                self.serveKeepAliveLoop(zio, stream);
            },
            .keep_alive_close_after_response => {
                self.markStage();
                self.serveKeepAliveOnce(zio, stream);
                stream.shutdown(zio, .both) catch {};
                var recovered = (try self.acceptNext(zio)) orelse return;
                defer recovered.close(zio);
                _ = self.accepted_count.fetchAdd(1, .seq_cst);
                self.serveKeepAliveOnce(zio, recovered);
            },
            .keep_alive_truncated_head_on_reuse => {
                self.markStage();
                var socket_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &socket_buffer);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeKeepAliveResponse(zio, stream);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeLoopbackGatewayBytes(zio, stream, "HTTP/1.1 200 OK\r\n");
                stream.shutdown(zio, .both) catch {};
                var resent = (try self.acceptUnexpected(zio)) orelse return;
                defer resent.close(zio);
                self.serveKeepAliveOnce(zio, resent);
            },
            .keep_alive_head_stall_on_reuse => {
                self.markStage();
                var socket_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &socket_buffer);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeKeepAliveResponse(zio, stream);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                var resent = (try self.acceptUnexpected(zio)) orelse return;
                resent.close(zio);
            },
            .keep_alive_partial_head_reset_on_reuse => {
                self.markStage();
                var socket_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &socket_buffer);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeKeepAliveResponse(zio, stream);
                try readKeepAliveRequest(&reader.interface);
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writeLoopbackGatewayBytes(zio, stream, "HTTP/1.1 200 OK\r\n");
                sleepBlocking(300);
                const rst: std.posix.linger = .{ .onoff = 1, .linger = 0 };
                try std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.LINGER,
                    std.mem.asBytes(&rst),
                );
            },
            .reset_mid_request => {
                var one: [1]u8 = undefined;
                var reader = stream.reader(zio, &one);
                _ = reader.interface.takeByte() catch {};
                const rst: std.posix.linger = .{ .onoff = 1, .linger = 0 };
                try std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.LINGER,
                    std.mem.asBytes(&rst),
                );
                self.markStage();
            },
            .reset_after_head_read => {
                var socket_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &socket_buffer);
                var header_buf: [512]u8 = undefined;
                var header_len: usize = 0;
                while (header_len < header_buf.len) {
                    header_buf[header_len] = reader.interface.takeByte() catch break;
                    header_len += 1;
                    if (std.mem.endsWith(u8, header_buf[0..header_len], "\r\n\r\n")) break;
                }
                sleepBlocking(200);
                const rst: std.posix.linger = .{ .onoff = 1, .linger = 0 };
                try std.posix.setsockopt(
                    stream.socket.handle,
                    std.posix.SOL.SOCKET,
                    std.posix.SO.LINGER,
                    std.mem.asBytes(&rst),
                );
                self.markStage();
            },
            .slow_terminal_chunk => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                var frame_buf: [512]u8 = undefined;
                const partial = try std.mem.print(
                    &frame_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n",
                    .{ keep_alive_sse_payload.len, keep_alive_sse_payload },
                );
                try writeLoopbackGatewayBytes(zio, stream, partial);
                self.hold();
                try writeLoopbackGatewayBytes(zio, stream, "0\r\n\r\n");
            },
            .never_terminating_body => {
                try readLoopbackGatewayRequest(zio, stream, self);
                self.markStage();
                var frame_buf: [512]u8 = undefined;
                const partial = try std.mem.print(
                    &frame_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n",
                    .{ keep_alive_sse_payload.len, keep_alive_sse_payload },
                );
                try writeLoopbackGatewayBytes(zio, stream, partial);
                while (!self.stopping.load(.seq_cst)) {
                    writeLoopbackGatewayBytes(zio, stream, "1\r\n:\r\n") catch return;
                    sleepBlocking(50);
                }
            },
        }
    }

    fn serveKeepAliveLoop(self: *@This(), zio: std.Io, stream: std.Io.net.Stream) void {
        var socket_buffer: [4096]u8 = undefined;
        var reader = stream.reader(zio, &socket_buffer);
        while (!self.stopping.load(.seq_cst)) {
            readKeepAliveRequest(&reader.interface) catch return;
            _ = self.requests_served.fetchAdd(1, .seq_cst);
            writeKeepAliveResponse(zio, stream) catch return;
        }
    }

    fn acceptUnexpected(self: *@This(), zio: std.Io) !?std.Io.net.Stream {
        var extra = (try self.acceptNext(zio)) orelse return null;
        if (self.stopping.load(.seq_cst)) {
            extra.close(zio);
            return null;
        }
        _ = self.accepted_count.fetchAdd(1, .seq_cst);
        return extra;
    }

    fn serveKeepAliveOnce(self: *@This(), zio: std.Io, stream: std.Io.net.Stream) void {
        var socket_buffer: [4096]u8 = undefined;
        var reader = stream.reader(zio, &socket_buffer);
        readKeepAliveRequest(&reader.interface) catch return;
        _ = self.requests_served.fetchAdd(1, .seq_cst);
        writeKeepAliveResponse(zio, stream) catch return;
    }
};

const loopback_model_catalog_json =
    "{\"data\":[{\"id\":\"openai/gpt-5\",\"type\":\"language\",\"tags\":[\"reasoning\",\"tool-use\",\"vision\",\"file-input\",\"web-search\",\"explicit-caching\",\"implicit-caching\"],\"context_window\":256000,\"max_tokens\":32000},{\"id\":\"anthropic/claude-opus-4\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000},{\"id\":\"anthropic/claude-sonnet-4\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000}]}";

const loopback_private_model_catalog_json =
    "{\"data\":[{\"id\":\"openai/gpt-5\",\"type\":\"language\",\"tags\":[\"reasoning\",\"tool-use\",\"vision\",\"file-input\",\"web-search\",\"explicit-caching\",\"implicit-caching\"],\"context_window\":256000,\"max_tokens\":32000},{\"id\":\"anthropic/claude-opus-4\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000},{\"id\":\"anthropic/claude-sonnet-4\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000},{\"id\":\"private/blue-hornbill\",\"type\":\"language\",\"tags\":[\"tool-use\"],\"context_window\":200000}]}";

pub const TestModelCatalogFixture = struct {
    fixture: LoopbackGatewayFixture,

    pub fn init() !@This() {
        return .{ .fixture = try LoopbackGatewayFixture.init(.model_catalog_success, 0) };
    }

    pub fn initPrivate() !@This() {
        return .{ .fixture = try LoopbackGatewayFixture.init(.private_model_catalog_success, 0) };
    }

    pub fn start(self: *@This()) !void {
        try self.fixture.start();
    }

    pub fn deinit(self: *@This()) void {
        self.fixture.deinit();
    }

    pub fn port(self: *@This()) u16 {
        return self.fixture.port();
    }

    pub fn waitForAcceptStart(self: *@This(), timeout_ms: u64) bool {
        return self.fixture.waitForAcceptStart(timeout_ms);
    }

    pub fn failure(self: *@This()) ?anyerror {
        return self.fixture.failure;
    }

    pub fn capturedHeaderValue(self: *@This(), name: []const u8) ?[]const u8 {
        return self.fixture.capturedHeaderValue(name);
    }
};

const ConnectionSetupHarness = struct {
    fixture: LoopbackGatewayFixture,
    url: []u8,

    fn init(mode: LoopbackGatewayMode, use_tls: bool) !ConnectionSetupHarness {
        var fixture = try LoopbackGatewayFixture.init(mode, 500);
        errdefer fixture.deinit();
        const url = try std.testing.allocator.print(
            "{s}://127.0.0.1:{d}/chat",
            .{ if (use_tls) "https" else "http", fixture.port() },
        );
        return .{ .fixture = fixture, .url = url };
    }

    fn start(self: *@This()) !void {
        try self.fixture.start();
        if (!self.fixture.waitForAcceptStart(5000)) return error.TestFixtureDidNotStart;
    }

    fn deinit(self: *@This()) void {
        self.fixture.deinit();
        std.testing.allocator.free(self.url);
    }
};

fn readLoopbackGatewayRequest(zio: std.Io, stream: std.Io.net.Stream, fixture: *LoopbackGatewayFixture) !void {
    var socket_buffer: [4096]u8 = undefined;
    var reader = stream.reader(zio, &socket_buffer);
    var request: [16 * 1024]u8 = undefined;
    var header_len: usize = 0;

    while (header_len < request.len) {
        request[header_len] = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.TestRequestClosedEarly,
            else => return err,
        };
        header_len += 1;
        if (!std.mem.endsWith(u8, request[0..header_len], "\r\n\r\n")) continue;

        const headers = request[0 .. header_len - 4];
        fixture.captureRequestHeaders(headers);
        if (loopbackContentLength(headers)) |content_length| {
            reader.interface.discardAll(content_length) catch |err| switch (err) {
                error.EndOfStream => return error.TestRequestClosedEarly,
                else => return err,
            };
        }
        return;
    }

    return error.TestRequestTooLarge;
}

fn rawHeaderValue(headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon_index = std.mem.findScalar(u8, line, ':') orelse continue;
        const header_name = std.mem.trim(u8, line[0..colon_index], " \t");
        if (!std.ascii.eqlIgnoreCase(header_name, name)) continue;
        return std.mem.trim(u8, line[colon_index + 1 ..], " \t");
    }
    return null;
}

const keep_alive_sse_payload =
    "data: {\"type\":\"text-delta\",\"id\":\"answer\",\"delta\":\"ok\"}\n\n" ++
    "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";

const keep_alive_padding = text_utils.repeat(":", 66 * 1024);

fn readKeepAliveRequest(reader: *std.Io.Reader) !void {
    var header_buf: [16 * 1024]u8 = undefined;
    var header_len: usize = 0;
    while (header_len < header_buf.len) {
        header_buf[header_len] = try reader.takeByte();
        header_len += 1;
        if (std.mem.endsWith(u8, header_buf[0..header_len], "\r\n\r\n")) break;
    } else {
        return error.TestRequestTooLarge;
    }
    if (loopbackContentLength(header_buf[0 .. header_len - 4])) |content_length| {
        try reader.discardAll(content_length);
    }
}

fn writeKeepAliveResponse(zio: std.Io, stream: std.Io.net.Stream) !void {
    var head_buf: [512]u8 = undefined;
    const head_events = try std.mem.print(
        &head_buf,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n",
        .{ keep_alive_sse_payload.len, keep_alive_sse_payload },
    );
    try writeLoopbackGatewayBytes(zio, stream, head_events);
    io_mod.sleep(150 * std.time.ns_per_ms);
    var tail_head_buf: [64]u8 = undefined;
    const tail_head = try std.mem.print(&tail_head_buf, "{x}\r\n", .{keep_alive_padding.len});
    try writeLoopbackGatewayBytes(zio, stream, tail_head);
    try writeLoopbackGatewayBytes(zio, stream, keep_alive_padding);
    try writeLoopbackGatewayBytes(zio, stream, "\r\n0\r\n\r\n");
}

fn loopbackContentLength(headers: []const u8) ?usize {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const name = "content-length:";
        if (line.len < name.len or !std.ascii.eqlIgnoreCase(line[0..name.len], name)) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \t"), 10) catch null;
    }
    return null;
}

fn writeLoopbackGatewayBytes(zio: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(zio, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

const StuckLookupOpen = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    connect_after_cancel: bool = false,

    fn override(self: *StuckLookupOpen) RequestOpenOverride {
        return .{ .ctx = self, .run = run };
    }

    fn run(
        raw: *anyopaque,
        client: *std.http.Client,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
    ) anyerror!std.http.Client.Request {
        const self: *StuckLookupOpen = @ptrCast(@alignCast(raw));
        const zio = io_mod.getIo();
        self.entered.store(true, .seq_cst);
        var cancel_pending = false;
        while (!self.release.load(.seq_cst)) {
            zio.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) {
                error.Canceled => {
                    cancel_pending = true;
                    self.cancelled.store(true, .seq_cst);
                },
            };
        }
        if (cancel_pending and !self.connect_after_cancel) zio.recancel();
        return client.request(method, uri, options);
    }

    fn waitEntered(self: *StuckLookupOpen) bool {
        const zio = io_mod.getIo();
        const started = std.Io.Clock.Timestamp.now(zio, .awake);
        while (!self.entered.load(.seq_cst)) {
            if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= test_open_wait_limit_ms) return false;
            std.Thread.yield() catch {};
        }
        return true;
    }

    fn waitCancelled(self: *StuckLookupOpen) !void {
        var waited_ms: usize = 0;
        while (!self.cancelled.load(.seq_cst)) : (waited_ms += 1) {
            if (waited_ms > 5_000) return error.TestOpenNeverCancelled;
            io_mod.sleep(std.time.ns_per_ms);
        }
    }
};

const PooledOpenFixture = struct {
    server: std.Io.net.Server,
    url: []u8,
    pool: http_pool.HttpPool,

    fn init(self: *PooledOpenFixture) !void {
        const zio = io_mod.getIo();
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(zio, .{ .reuse_address = true });
        errdefer self.server.deinit(zio);
        self.url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{self.server.socket.address.getPort()});
        self.pool = http_pool.HttpPool.init(std.testing.allocator);
    }

    fn deinit(self: *PooledOpenFixture) void {
        _ = self.pool.deinit();
        std.testing.allocator.free(self.url);
        self.server.deinit(io_mod.getIo());
    }
};

pub fn waitForOwnClientOpenJobs() !void {
    var waited_ms: usize = 0;
    while (own_client_open_jobs.load(.acquire) != 0) : (waited_ms += 1) {
        if (waited_ms > 5_000) return error.TestOpenJobStillRunning;
        io_mod.sleep(std.time.ns_per_ms);
    }
}

const UnpooledOpenFixture = struct {
    server: std.Io.net.Server,
    url: []u8,

    const Late = enum { none, closed };

    fn init() !UnpooledOpenFixture {
        const zio = io_mod.getIo();
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try address.listen(zio, .{ .reuse_address = true });
        errdefer server.deinit(zio);
        const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
        return .{ .server = server, .url = url };
    }

    fn deinit(self: *UnpooledOpenFixture) void {
        std.testing.allocator.free(self.url);
        self.server.deinit(io_mod.getIo());
    }

    fn lateConnection(self: *UnpooledOpenFixture, appear_ms: i32) !Late {
        const zio = io_mod.getIo();
        var listener = [_]std.posix.pollfd{.{ .fd = self.server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&listener, appear_ms) == 0) return .none;
        var stream = (try testing_listener.acceptIfWaiting(&self.server, zio)) orelse return .closed;
        defer stream.close(zio);
        var peer = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&peer, 2_000) == 0) return error.TestConnectionLeftOpen;
        var buffer: [64]u8 = undefined;
        var reader = stream.reader(zio, &buffer);
        var byte: [1]u8 = undefined;
        const read = reader.interface.readSliceShort(&byte) catch |err| switch (err) {
            error.ReadFailed => return .closed,
        };
        return if (read == 0) .closed else error.TestConnectionLeftOpen;
    }

    fn expectNoneLeftOpen(self: *UnpooledOpenFixture) !void {
        _ = try self.lateConnection(50);
    }
};

const GatedAnswer = struct {
    value: u8,

    fn deinit(_: *GatedAnswer, _: std.mem.Allocator) void {}
};
