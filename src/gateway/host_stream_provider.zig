const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const gateway_client = @import("client.zig");
const vercel_protocol = @import("vercel_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const vercel_failure_diagnostics = @import("vercel_failure_diagnostics.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");

const Allocator = std.mem.Allocator;
const max_error_body_bytes = 1024 * 1024;
const cooperative_pulse_interval_ms = 50;

pub const Transport = struct {
    context: ?*anyopaque,
    open_fn: *const fn (?*anyopaque, []const u8, []const u8, []const u8, []const u8) anyerror!i32,
    status_fn: *const fn (?*anyopaque, i32, *u16) i32,
    next_fn: *const fn (?*anyopaque, i32, []u8) i32,
    close_fn: *const fn (?*anyopaque, i32) void,
    consumed_fn: ?*const fn (?*anyopaque, i32) void = null,
    retry_after_fn: ?*const fn (?*anyopaque, i32) i32 = null,

    fn open(self: Transport, method: []const u8, url: []const u8, headers: []const u8, body: []const u8) !i32 {
        return self.open_fn(self.context, method, url, headers, body);
    }

    fn status(self: Transport, handle: i32, status_out: *u16) i32 {
        return self.status_fn(self.context, handle, status_out);
    }

    fn next(self: Transport, handle: i32, out: []u8) i32 {
        return self.next_fn(self.context, handle, out);
    }

    pub fn close(self: Transport, handle: i32) void {
        self.close_fn(self.context, handle);
    }

    fn consumed(self: Transport, handle: i32) void {
        if (self.consumed_fn) |notify| notify(self.context, handle);
    }
};

pub fn httpStatus(code: u16) ?std.http.Status {
    if (code < 100 or code > 599) return null;
    return @fromBackingInt(@intCast(code));
}

pub const ProviderContext = struct {
    build_fn: *const fn (Allocator, stream_provider.RequestData) anyerror![]u8,
    endpoint: Endpoint,
    transport: Transport,
};

pub const Endpoint = union(enum) {
    fixed: []const u8,
    resolve: *const fn () []const u8,

    fn url(self: Endpoint) []const u8 {
        return switch (self) {
            .fixed => |fixed| fixed,
            .resolve => |resolve| resolve(),
        };
    }
};

pub fn provider(context: *ProviderContext) stream_provider.Provider {
    return .{
        .context = context,
        .stream_fn = stream,
        .build_request_fn = buildRequest,
        .project_replay_fn = vercel_protocol.selectReplayParts,
        .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
        .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
        .effort_updates_fn = vercel_model_policy.effortUpdates,
    };
}

pub fn initContext(
    build_fn: *const fn (Allocator, stream_provider.RequestData) anyerror![]u8,
    endpoint: Endpoint,
    transport: Transport,
) ProviderContext {
    return .{ .build_fn = build_fn, .endpoint = endpoint, .transport = transport };
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (deadlineExpired(request.deadline)) return error.Timeout;
    const context: *ProviderContext = @ptrCast(@alignCast(raw.?));
    const transport = context.transport;
    const payload = request.prepared_request_body orelse
        try context.build_fn(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const auth = if (request.credential.secret()) |credential|
        try alloc.print("Bearer {s}", .{credential})
    else
        null;
    defer if (auth) |value| alloc.free(value);

    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    try headers.appendSlice(alloc, &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "HTTP-Referer", .value = "https://github.com/vercel-labs/fx" },
        .{ .name = "X-Title", .value = "fx" },
        .{ .name = "ai-gateway-protocol-version", .value = "0.0.1" },
        .{ .name = "ai-language-model-specification-version", .value = "4" },
        .{ .name = "ai-language-model-id", .value = request.model },
        .{ .name = "ai-language-model-streaming", .value = "true" },
    });
    if (auth) |value| try headers.append(alloc, .{ .name = "authorization", .value = value });
    if (request.credential.tenant()) |team| if (team.len > 0) try headers.append(alloc, .{ .name = "x-vercel-ai-gateway-team", .value = team });
    if (request.session_id) |session_id| if (session_id.len > 0) try headers.appendSlice(alloc, &.{
        .{ .name = "x-session-id", .value = session_id },
        .{ .name = "x-session-affinity", .value = session_id },
    });
    var trace_headers: [gateway_client.agent_trace_headers_max]std.http.Header = undefined;
    try headers.appendSlice(alloc, gateway_client.agentTraceHeaders(&trace_headers, request.session_id, request.agent_trace));

    const opened = try openPost(alloc, transport, request, context.endpoint.url(), headers.items, payload);
    defer transport.close(opened.handle);
    if (opened.status != .ok) {
        const body = try readErrorBody(alloc, transport, opened.handle, request);
        const kind = gateway_client.httpFailureKind(alloc, stream_provider.FailureKind.fromHttpStatus(opened.status), body);
        const size_rejected = kind == .invalid_request and vercel_failure_diagnostics.providerRejectedRequestSize(alloc, body);
        return .{ .failed = .{
            .kind = if (size_rejected) .request_too_large else kind,
            .http_status = opened.status,
            .detail = try chat_completions_protocol.redactOwnedErrorBody(alloc, body, request.credential.secret()),
            .retry_after_seconds = opened.retry_after_seconds,
            .ownership = .owned,
        } };
    }

    var reader: HostStreamReader = undefined;
    reader.init(
        transport,
        opened.handle,
        request.cancel_flag,
        request.deadline,
        request.cooperative_pulse,
    );
    var events = request.events;
    const completion = gateway_client.consumeGatewaySseStream(
        alloc,
        &reader.interface,
        &events,
        stream_provider.EventSink.onContentChunk,
        stream_provider.EventSink.onToolStart,
        stream_provider.EventSink.onReasoningChunk,
        request.cancel_flag,
        request.content_capture_limit,
        .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages },
    ) catch |err| switch (err) {
        error.ReadFailed => return readFailure(&reader, request.cancel_flag),
        else => return err,
    };
    signalConsumed(transport, opened.handle, request, completion);
    return .{ .completed = .{
        .completion = completion,
        .ownership = .owned,
    } };
}

pub const OpenedPost = struct {
    handle: i32,
    status: std.http.Status,
    retry_after_seconds: ?u64 = null,
};

pub fn openPost(
    alloc: Allocator,
    transport: Transport,
    request: stream_provider.ModelRequest,
    endpoint: []const u8,
    headers: []const std.http.Header,
    payload: []const u8,
) !OpenedPost {
    var headers_json: std.Io.Writer.Allocating = .init(alloc);
    defer headers_json.deinit();
    try text_utils.writeJsonCompact(headers, &headers_json.writer);

    try request.admission.admit();
    request.delivery.markPossiblySent();
    const handle = try transport.open("POST", endpoint, headers_json.writer.buffered(), payload);
    if (handle < 0) return error.HostStreamFailed;
    errdefer transport.close(handle);

    var status_code: u16 = 0;
    while (true) {
        if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (deadlineExpired(request.deadline)) return error.Timeout;
        const status_result = transport.status(handle, &status_code);
        if (status_result == 1) break;
        if (status_result == -2) return error.Cancelled;
        if (status_result < 0) return error.HostStreamFailed;
        try pulse(request.cooperative_pulse);
    }
    const http_status = httpStatus(status_code) orelse return error.HostStreamFailed;
    const retry_after: ?u64 = if (transport.retry_after_fn) |read| blk: {
        const seconds = read(transport.context, handle);
        break :blk if (seconds < 0) null else @intCast(seconds);
    } else null;
    return .{ .handle = handle, .status = http_status, .retry_after_seconds = retry_after };
}

pub const GetResponse = struct {
    status: std.http.Status,
    body: []u8,
};

pub fn getBounded(
    alloc: Allocator,
    transport: Transport,
    url: []const u8,
    headers: []const std.http.Header,
    max_body_bytes: usize,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    cooperative_pulse: ?stream_provider.CooperativePulse,
) !GetResponse {
    var headers_json: std.Io.Writer.Allocating = .init(alloc);
    defer headers_json.deinit();
    try text_utils.writeJsonCompact(headers, &headers_json.writer);

    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const handle = try transport.open("GET", url, headers_json.writer.buffered(), "");
    if (handle < 0) return error.HostStreamFailed;
    defer transport.close(handle);

    var status_code: u16 = 0;
    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (deadlineExpired(deadline)) return error.Timeout;
        const status_result = transport.status(handle, &status_code);
        if (status_result == 1) break;
        if (status_result == -2) return error.Cancelled;
        if (status_result < 0) return error.HostStreamFailed;
        try pulse(cooperative_pulse);
    }
    const http_status = httpStatus(status_code) orelse return error.HostStreamFailed;
    const body = try readBoundedBody(alloc, transport, handle, max_body_bytes, cancel_flag, deadline, cooperative_pulse);
    return .{ .status = http_status, .body = body };
}

pub fn readErrorBody(
    alloc: Allocator,
    transport: Transport,
    handle: i32,
    request: stream_provider.ModelRequest,
) ![]u8 {
    return readBody(alloc, transport, handle, max_error_body_bytes, request.cancel_flag, request.deadline, request.cooperative_pulse);
}

pub const ReadFailure = error{ Timeout, Cancelled, HostStreamFailed };

pub fn readFailure(reader: *const HostStreamReader, cancel_flag: *std.atomic.Value(bool)) ReadFailure {
    if (reader.timed_out) return error.Timeout;
    if (cancel_flag.load(.seq_cst) or reader.aborted) return error.Cancelled;
    return error.HostStreamFailed;
}

pub fn signalConsumed(
    transport: Transport,
    handle: i32,
    request: stream_provider.ModelRequest,
    completion: @import("../core/shared/types.zig").ModelCompletion,
) void {
    const types = @import("../core/shared/types.zig");
    if (transport.consumed_fn != null and
        !request.cancel_flag.load(.seq_cst) and
        types.classifyProviderCompletion(completion) == .completed and
        types.authoritativeToolAdmission(completion) == .admitted and
        completion.provider_failure_cause == null)
    {
        transport.consumed(handle);
    }
}

fn buildRequest(
    raw: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.RequestData,
) anyerror![]u8 {
    const context: *ProviderContext = @ptrCast(@alignCast(raw.?));
    return context.build_fn(alloc, request);
}

fn pulse(value: ?stream_provider.CooperativePulse) !void {
    if (value) |callback| try callback.pulse();
}

pub fn deadlineExpired(deadline: ?std.Io.Clock.Timestamp) bool {
    const value = deadline orelse return false;
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    return !std.Io.Clock.Timestamp.compare(now, .lt, value);
}

fn readBody(
    alloc: Allocator,
    transport: Transport,
    handle: i32,
    max_bytes: usize,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    cooperative_pulse: ?stream_provider.CooperativePulse,
) ![]u8 {
    return readBoundedBody(alloc, transport, handle, max_bytes, cancel_flag, deadline, cooperative_pulse) catch |err| switch (err) {
        error.ResponseTooLarge => error.HostStreamFailed,
        else => |other| other,
    };
}

fn readBoundedBody(
    alloc: Allocator,
    transport: Transport,
    handle: i32,
    max_bytes: usize,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    cooperative_pulse: ?stream_provider.CooperativePulse,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var chunk: [4096]u8 = undefined;
    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (deadlineExpired(deadline)) return error.Timeout;
        const count = transport.next(handle, &chunk);
        if (count == -3) {
            try pulse(cooperative_pulse);
            continue;
        }
        if (count == -2) return error.Cancelled;
        if (count < 0) return error.HostStreamFailed;
        if (count == 0) break;
        const len: usize = @intCast(count);
        if (len > max_bytes - out.items.len) return error.ResponseTooLarge;
        try out.appendSlice(alloc, chunk[0..len]);
    }
    return out.toOwnedSlice(alloc);
}

pub const HostStreamReader = struct {
    transport: Transport = undefined,
    handle: i32 = -1,
    cancel_flag: *std.atomic.Value(bool) = undefined,
    deadline: ?std.Io.Clock.Timestamp = null,
    cooperative_pulse: ?stream_provider.CooperativePulse = null,
    last_cooperative_pulse: ?std.Io.Clock.Timestamp = null,
    aborted: bool = false,
    timed_out: bool = false,
    buffer: [16 * 1024]u8 = undefined,
    interface: std.Io.Reader = undefined,

    pub fn init(
        self: *@This(),
        transport: Transport,
        handle: i32,
        cancel_flag: *std.atomic.Value(bool),
        deadline: ?std.Io.Clock.Timestamp,
        cooperative_pulse: ?stream_provider.CooperativePulse,
    ) void {
        self.* = .{
            .transport = transport,
            .handle = handle,
            .cancel_flag = cancel_flag,
            .deadline = deadline,
            .cooperative_pulse = cooperative_pulse,
            .last_cooperative_pulse = if (cooperative_pulse != null)
                std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)
            else
                null,
        };
        self.interface = .{ .vtable = &.{ .stream = streamReader, .readVec = readVec }, .buffer = &self.buffer, .seek = 0, .end = 0 };
    }

    fn readVec(reader: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", reader));
        if (self.cancel_flag.load(.seq_cst)) return self.abortRead();
        for (data) |dest| if (dest.len > 0) return self.readHost(dest);
        const dest = reader.buffer[reader.end..];
        if (dest.len == 0) return 0;
        const count = try self.readHost(dest);
        reader.end += count;
        return 0;
    }

    fn abortRead(self: *@This()) std.Io.Reader.Error {
        self.aborted = true;
        return error.ReadFailed;
    }

    fn abortDeadline(self: *@This()) std.Io.Reader.Error {
        self.timed_out = true;
        return error.ReadFailed;
    }

    fn pulseAt(self: *@This(), now: std.Io.Clock.Timestamp) !void {
        if (self.cooperative_pulse == null) return;
        self.last_cooperative_pulse = now;
        try pulse(self.cooperative_pulse);
    }

    fn pulseIfDueAt(self: *@This(), now: std.Io.Clock.Timestamp) !void {
        if (self.cooperative_pulse == null) return;
        const last_pulse = self.last_cooperative_pulse orelse return;
        const elapsed_ms = last_pulse.durationTo(now).raw.toMilliseconds();
        if (elapsed_ms < cooperative_pulse_interval_ms) return;
        try self.pulseAt(now);
    }

    fn readHost(self: *@This(), dest: []u8) std.Io.Reader.Error!usize {
        while (true) {
            if (self.cancel_flag.load(.seq_cst)) return self.abortRead();
            if (deadlineExpired(self.deadline)) return self.abortDeadline();
            if (self.cooperative_pulse != null) {
                self.pulseIfDueAt(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)) catch return error.ReadFailed;
            }
            if (self.cancel_flag.load(.seq_cst)) return self.abortRead();
            const count = self.transport.next(self.handle, dest);
            if (count == -3) {
                if (self.cooperative_pulse != null) {
                    self.pulseAt(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)) catch return error.ReadFailed;
                }
                continue;
            }
            if (count == -2) return self.abortRead();
            if (count < 0) return error.ReadFailed;
            if (count == 0) return error.EndOfStream;
            return @intCast(count);
        }
    }

    fn streamReader(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try writer.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const count = readVec(reader, &data) catch |err| return err;
        writer.advance(count);
        return count;
    }
};

const ScriptedGet = struct {
    pending_statuses: usize = 0,
    status_result: i32 = 1,
    not_ready_reads: usize = 0,
    chunks: []const []const u8 = &.{},
    chunk: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    method: []const u8 = "",
    headers_buf: [256]u8 = undefined,
    headers: []const u8 = "",
    body_len: usize = 0,

    fn transport(self: *ScriptedGet) Transport {
        return .{ .context = self, .open_fn = open, .status_fn = status, .next_fn = next, .close_fn = close };
    }

    fn open(raw: ?*anyopaque, method: []const u8, _: []const u8, headers: []const u8, body: []const u8) anyerror!i32 {
        const self: *ScriptedGet = @ptrCast(@alignCast(raw.?));
        self.opens += 1;
        self.method = method;
        @memcpy(self.headers_buf[0..headers.len], headers);
        self.headers = self.headers_buf[0..headers.len];
        self.body_len = body.len;
        return 7;
    }

    fn status(raw: ?*anyopaque, _: i32, status_out: *u16) i32 {
        const self: *ScriptedGet = @ptrCast(@alignCast(raw.?));
        if (self.pending_statuses > 0) {
            self.pending_statuses -= 1;
            return 0;
        }
        status_out.* = 200;
        return self.status_result;
    }

    fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
        const self: *ScriptedGet = @ptrCast(@alignCast(raw.?));
        if (self.not_ready_reads > 0) {
            self.not_ready_reads -= 1;
            return -3;
        }
        if (self.chunk == self.chunks.len) return 0;
        const bytes = self.chunks[self.chunk];
        self.chunk += 1;
        @memcpy(out[0..bytes.len], bytes);
        return @intCast(bytes.len);
    }

    fn close(raw: ?*anyopaque, _: i32) void {
        const self: *ScriptedGet = @ptrCast(@alignCast(raw.?));
        self.closes += 1;
    }
};

const CountingPulse = struct {
    count: usize = 0,
    cancel_flag: ?*std.atomic.Value(bool) = null,

    fn run(raw: *anyopaque) anyerror!void {
        const self: *CountingPulse = @ptrCast(@alignCast(raw));
        self.count += 1;
        if (self.cancel_flag) |flag| flag.store(true, .seq_cst);
    }

    fn callback(self: *CountingPulse) stream_provider.CooperativePulse {
        return .{ .ctx = self, .run = run };
    }
};
