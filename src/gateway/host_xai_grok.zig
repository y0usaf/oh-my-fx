const std = @import("std");
const stream_provider = @import("../core/agent/stream_provider.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const versions = @import("../core/gateway/provider_versions.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const responses_protocol = @import("responses_protocol.zig");
const gateway_client = @import("client.zig");
const host_stream = @import("host_stream_provider.zig");
const host_model_catalog = @import("host_model_catalog.zig");
const xai_grok = @import("xai_grok.zig");
const xai_grok_models = @import("xai_grok_models.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");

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
        .provider_id = .grok,
        .refresh_interval_ms = versions.refresh_interval_ms,
    };
}

fn fetchCatalog(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
    if (input.access != .host_managed) {
        return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
    }
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const headers = [_]std.http.Header{
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "X-XAI-Token-Auth", .value = "xai-grok-cli" },
        .{ .name = "x-grok-client-version", .value = versions.grok_client_version },
        .{ .name = "x-grok-client-identifier", .value = "fx" },
    };
    const models_url = xai_grok_models.modelsUrl(alloc) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .runtime } };
    };
    defer alloc.free(models_url);
    const body = switch (try host_model_catalog.get(alloc, context.transport, models_url, &headers, input.cancel_flag, xai_grok_models.max_catalog_bytes)) {
        .body => |body| body,
        .failure => |failure| return .{ .failure = failure },
    };
    defer alloc.free(body);

    const modalities_url = xai_grok_models.modalitiesUrl(alloc) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .runtime } };
    };
    defer alloc.free(modalities_url);
    const modality_headers = [_]std.http.Header{.{ .name = "accept", .value = "application/json" }};
    const modalities: ?[]u8 = switch (try host_model_catalog.get(alloc, context.transport, modalities_url, &modality_headers, input.cancel_flag, xai_grok_models.max_catalog_bytes)) {
        .body => |modalities| modalities,
        .failure => |failure| blk: {
            if (failure.category == .cancellation) return .{ .failure = failure };
            debug_trace.logf("catalog", "Grok modality enrichment unavailable category={t}", .{failure.category});
            break :blk null;
        },
    };
    defer if (modalities) |value| alloc.free(value);
    return xai_grok_models.catalogFromBodies(alloc, body, modalities);
}

fn buildRequest(_: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    return xai_grok.buildRequest(alloc, request);
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (host_stream.deadlineExpired(request.deadline)) return error.Timeout;
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    if (!xai_grok.acceptsCredential(request.credential)) {
        return stream_provider.failResult(error.GrokSubscriptionCredentialRequired);
    }
    try xai_grok.validateModel(request.model);
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const transport = context.transport;
    const payload = request.prepared_request_body orelse
        try xai_grok.buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const endpoint = xai_grok.responsesEndpoint() catch |err| return stream_provider.failResult(err);

    var extra_buf: [xai_grok.max_extra_headers]std.http.Header = undefined;
    const extra = xai_grok.extraHeaders(&extra_buf, .{
        .subscription = true,
        .client_version = versions.grok_client_version,
        .model = request.model,
        .session_id = request.session_id,
    });
    var headers_buf: [xai_grok.max_extra_headers + 1]std.http.Header = undefined;
    headers_buf[0] = .{ .name = "content-type", .value = "application/json" };
    @memcpy(headers_buf[1..][0..extra.len], extra);

    const opened = try host_stream.openPost(alloc, transport, request, endpoint, headers_buf[0 .. extra.len + 1], payload);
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
    const result = xai_grok.completeFromStream(alloc, request, &reader.interface, null) catch |err| switch (err) {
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
