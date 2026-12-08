const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");
const gemini_interactions_protocol = @import("gemini_interactions_protocol.zig");
const google_gemini = @import("google_gemini.zig");
const google_gemini_models = @import("google_gemini_models.zig");
const host_stream = @import("host_stream_provider.zig");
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
        .project_replay_fn = gemini_interactions_protocol.project_replay,
        .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
        .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
    };
}

pub const model_catalog_provider = google_gemini_models.fixed_model_catalog_provider;

fn buildRequest(_: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    return google_gemini.buildRequest(alloc, request);
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    const route = google_gemini.routeForCredential(request.credential.credentialSource()) orelse {
        return stream_provider.failResult(error.GeminiCredentialRequired);
    };
    return streamForRoute(raw, alloc, request, route);
}

fn streamForRoute(
    raw: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    route: google_gemini.Route,
) anyerror!stream_provider.Result {
    if (host_stream.deadlineExpired(request.deadline)) return error.Timeout;
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    if (route != .api_key) {
        return stream_provider.failResult(error.GooglePlanRouteUnsupported);
    }
    if (request.credential.credentialSource() != .host_managed) {
        return stream_provider.failResult(error.GeminiCredentialRequired);
    }
    _ = google_gemini.resolveThinkingLevel(request.model, request.provider_options.reasoning) catch |err| {
        return stream_provider.failResult(err);
    };

    const context: *Context = @ptrCast(@alignCast(raw.?));
    const transport = context.transport;
    const payload = request.prepared_request_body orelse
        try google_gemini.buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);

    const endpoint = google_gemini.interactionsEndpoint(alloc) catch |err| return stream_provider.failResult(err);
    defer alloc.free(endpoint);

    var extra_buf: [google_gemini.max_extra_headers]std.http.Header = undefined;
    const extra = google_gemini.extraHeaders(&extra_buf, null);
    var headers_buf: [google_gemini.max_extra_headers + 1]std.http.Header = undefined;
    headers_buf[0] = .{ .name = "content-type", .value = "application/json" };
    @memcpy(headers_buf[1..][0..extra.len], extra);

    const opened = try host_stream.openPost(alloc, transport, request, endpoint, headers_buf[0 .. extra.len + 1], payload);
    defer transport.close(opened.handle);
    if (opened.status != .ok) {
        return mapHttpError(alloc, transport, opened, request, route);
    }

    var reader: host_stream.HostStreamReader = undefined;
    reader.init(transport, opened.handle, request.cancel_flag, request.deadline, request.cooperative_pulse);
    const result = gemini_interactions_protocol.consume_stream(
        alloc,
        &reader.interface,
        request.data(),
        .{},
        request.events,
        request.cancel_flag,
        null,
    ) catch |err| switch (err) {
        error.ReadFailed => return host_stream.readFailure(&reader, request.cancel_flag),
        else => return err,
    };
    switch (result) {
        .completed => |completed| host_stream.signalConsumed(transport, opened.handle, request, completed.completion),
        else => {},
    }
    return result;
}

fn mapHttpError(
    alloc: Allocator,
    transport: host_stream.Transport,
    opened: host_stream.OpenedPost,
    request: stream_provider.ModelRequest,
    route: google_gemini.Route,
) !stream_provider.Result {
    const body = try host_stream.readErrorBody(alloc, transport, opened.handle, request);
    defer alloc.free(body);
    var retry_after_buf: [32]u8 = undefined;
    const retry_after_str: ?[]const u8 = if (opened.retry_after_seconds) |secs|
        fmt_rt.bufPrint(&retry_after_buf, "{d}", .{secs}) catch null
    else
        null;
    const plan = try google_gemini.classifyHttpFailure(
        alloc,
        route,
        opened.status,
        if (body.len > google_gemini.max_error_body_bytes) "" else body,
        retry_after_str,
        request.credential.secret(),
    );
    defer if (plan.interactive_message) |msg| alloc.free(msg);
    const detail = try chat_completions_protocol.redactOwnedErrorBody(
        alloc,
        plan.message,
        request.credential.secret(),
    );
    return .{ .failed = .{
        .kind = plan.kind,
        .needs_account_change = plan.needs_account_change,
        .http_status = opened.status,
        .detail = detail,
        .retry_after_seconds = plan.retry_after_seconds,
        .ownership = .owned,
    } };
}

const FakeTransport = @import("host_transport_testing.zig").FakeTransport;
