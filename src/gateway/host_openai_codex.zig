const std = @import("std");
const stream_provider = @import("../core/agent/stream_provider.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const versions = @import("../core/gateway/provider_versions.zig");
const responses_protocol = @import("responses_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const gateway_client = @import("client.zig");
const host_stream = @import("host_stream_provider.zig");
const host_model_catalog = @import("host_model_catalog.zig");
const openai_codex = @import("openai_codex.zig");
const openai_codex_models = @import("openai_codex_models.zig");

const Allocator = std.mem.Allocator;

pub const Context = struct {
    transport: host_stream.Transport,
};

pub fn provider(context: *Context) stream_provider.Provider {
    return .{
        .context = context,
        .stream_fn = stream,
        .build_request_fn = buildRequest,
        .project_replay_fn = responses_protocol.selectReplayParts,
        .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
        .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
    };
}

pub fn modelCatalogProvider(context: *Context) model_catalog.Provider {
    return .{
        .context = context,
        .fetch_fn = fetchCatalog,
        .provider_id = .codex,
        .refresh_interval_ms = versions.refresh_interval_ms,
    };
}

fn fetchCatalog(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
    if (input.access != .host_managed) {
        return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
    }
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const headers = [_]std.http.Header{.{ .name = "originator", .value = "fx" }};

    const url = openai_codex_models.modelsUrl(alloc, versions.codex_client_version) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .runtime } };
    };
    defer alloc.free(url);
    const body = switch (try host_model_catalog.get(alloc, context.transport, url, &headers, input.cancel_flag, openai_codex_models.max_catalog_bytes)) {
        .body => |body| body,
        .failure => |failure| return .{ .failure = failure },
    };
    defer alloc.free(body);
    return openai_codex_models.catalogFromBody(alloc, body);
}

fn buildRequest(_: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    return openai_codex.buildRequest(alloc, request);
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (host_stream.deadlineExpired(request.deadline)) return error.Timeout;
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    if (!openai_codex.acceptsCredential(request.credential)) {
        return stream_provider.failResult(error.CodexSubscriptionCredentialRequired);
    }
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const transport = context.transport;
    const payload = request.prepared_request_body orelse
        try openai_codex.buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const endpoint = openai_codex.responsesEndpoint() catch |err| return stream_provider.failResult(err);

    var auth = try openai_codex.requestAuthHeaders(alloc, request.credential);
    defer auth.deinit(alloc);
    var extra_buf: [openai_codex.max_extra_headers]std.http.Header = undefined;
    const extra = openai_codex.extraHeaders(&extra_buf, auth.account_id, request.session_id);
    var headers_buf: [openai_codex.max_extra_headers + 2]std.http.Header = undefined;
    var count: usize = 0;
    headers_buf[count] = .{ .name = "content-type", .value = "application/json" };
    count += 1;
    if (auth.authorization) |value| {
        headers_buf[count] = .{ .name = "authorization", .value = value };
        count += 1;
    }
    @memcpy(headers_buf[count..][0..extra.len], extra);
    count += extra.len;

    const opened = try host_stream.openPost(alloc, transport, request, endpoint, headers_buf[0..count], payload);
    defer transport.close(opened.handle);
    if (opened.status != .ok) {
        const body = try host_stream.readErrorBody(alloc, transport, opened.handle, request);
        return .{ .failed = .{
            .kind = gateway_client.httpFailureKind(alloc, .fromHttpStatus(opened.status), body),
            .http_status = opened.status,
            .detail = body,
            .retry_after_seconds = opened.retry_after_seconds,
            .ownership = .owned,
        } };
    }

    var reader: host_stream.HostStreamReader = undefined;
    reader.init(transport, opened.handle, request.cancel_flag, request.deadline, request.cooperative_pulse);
    const result = openai_codex.completeFromStream(alloc, request, &reader.interface, null) catch |err| switch (err) {
        error.ReadFailed => return host_stream.readFailure(&reader, request.cancel_flag),
        else => return err,
    };
    switch (result) {
        .completed => |completed| host_stream.signalConsumed(transport, opened.handle, request, completed.completion),
        else => {},
    }
    return result;
}

const FakeTransport = @import("host_transport_testing.zig").FakeTransport;
