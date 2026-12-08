const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const build_options = @import("build_options");
const client_mod = @import("client.zig");
const chat_codec = @import("chat_completions_protocol.zig");
const definitions = @import("../core/config/configured_provider.zig");
const streams = @import("../core/agent/stream_provider.zig");
const io = @import("../core/shared/io.zig");
const secret = @import("../core/auth/secret.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const request_deadlines = @import("request_deadlines.zig");
const sse = @import("sse.zig");
const catalog_fetch_failure = @import("catalog_fetch_failure.zig");
const testing_listener = @import("../core/shared/testing_listener.zig");
const command_auth = if (build_options.libfx) struct {} else @import("../core/auth/command_auth.zig");
const ExtraHeader = if (build_options.libfx) struct { name: []const u8, value: []u8 } else @import("../core/auth/command_helper.zig").Header;
const Allocator = std.mem.Allocator;

pub const default_connect_ms: u32 = 30_000;
pub const default_first_response_ms: u32 = 120_000;
const short_reply_ms: u32 = 30_000;
const max_error_bytes = 64 * 1024;
const max_secret_bytes = 16 * 1024;
pub const max_models_bytes = 4 * 1024 * 1024;

pub const ConsumeFn = *const fn (alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest, progress: ?sse.Progress) anyerror!streams.Result;

pub const Headers = struct {
    list: []std.http.Header = &.{},
    owned: usize = 0,
    settings_owned: usize = 0,
    storage: []std.http.Header = &.{},

    pub fn resolve(alloc: Allocator, definition: *const definitions.Definition, extra: []const ExtraHeader) !Headers {
        const list = try alloc.alloc(std.http.Header, definition.headers.len + extra.len + 1);
        var headers: Headers = .{ .list = list[0..0], .storage = list };
        errdefer headers.deinit(alloc);
        var version_given = false;
        for (definition.headers) |header| {
            const value = io.getenv(header.env);
            switch (definitions.header_value(value)) {
                .usable => {},
                .unset, .empty => return error.MissingConfiguredProviderHeader,
                .too_long, .unsendable => return error.InvalidConfiguredProviderHeader,
            }
            list[headers.owned] = .{ .name = header.name, .value = try alloc.dupe(u8, value.?) };
            headers.owned += 1;
            headers.settings_owned += 1;
            headers.list = list[0..headers.owned];
            version_given = version_given or std.ascii.eqlIgnoreCase(header.name, "anthropic-version");
        }
        for (extra) |header| {
            if (headerNamed(list[0..headers.settings_owned], header.name)) {
                debug_trace.logf("gateway", "event=configured_helper_header_skipped connection={s} header={s} reason=settings_precedence", .{ definition.id, header.name });
                continue;
            }
            const owned_name = try alloc.dupe(u8, header.name);
            errdefer alloc.free(owned_name);
            const owned_value = try alloc.dupe(u8, header.value);
            list[headers.owned] = .{ .name = owned_name, .value = owned_value };
            headers.owned += 1;
            headers.list = list[0..headers.owned];
            version_given = version_given or std.ascii.eqlIgnoreCase(header.name, "anthropic-version");
        }
        var count = headers.owned;
        if (definition.protocol == .@"anthropic-messages" and !version_given) {
            list[count] = .{ .name = "anthropic-version", .value = "2023-06-01" };
            count += 1;
        }
        headers.list = list[0..count];
        return headers;
    }

    pub fn deinit(self: *Headers, alloc: Allocator) void {
        for (self.list[0..self.owned], 0..) |header, index| {
            if (index >= self.settings_owned) alloc.free(@constCast(header.name));
            secret.zeroAndFree(alloc, @constCast(header.value));
        }
        alloc.free(self.storage);
        self.* = .{};
    }

    fn mask(self: *const Headers, alloc: Allocator, detail: []u8, token: ?[]const u8) Allocator.Error![]u8 {
        var masked = detail;
        if (token) |value| masked = try maskOne(alloc, masked, value);
        for (self.list[0..self.owned]) |header| masked = try maskOne(alloc, masked, header.value);
        return masked;
    }
};

fn headerNamed(headers: []const std.http.Header, name: []const u8) bool {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

fn maskOne(alloc: Allocator, detail: []u8, value: []const u8) Allocator.Error![]u8 {
    defer secret.zeroAndFree(alloc, detail);
    return chat_codec.redact_error_detail(alloc, detail, value);
}

fn expired(deadline: std.Io.Clock.Timestamp) bool {
    return !std.Io.Clock.Timestamp.compare(std.Io.Clock.Timestamp.now(io.getIo(), .awake), .lt, deadline);
}

fn phaseDeadline(milliseconds: i64, caller: ?std.Io.Clock.Timestamp) std.Io.Clock.Timestamp {
    const phase = std.Io.Clock.Timestamp.fromNow(io.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(milliseconds) });
    if (caller) |deadline| if (std.Io.Clock.Timestamp.compare(deadline, .lt, phase)) return deadline;
    return phase;
}

fn commandConnection(definition: *const definitions.Definition) command_auth.Connection {
    return .{
        .identity = definition.binding_identity(),
        .argv = definition.auth.command,
        .cwd = definition.working_dir orelse io.homeDir(),
    };
}

pub fn tokenOf(definition: *const definitions.Definition, request: streams.ModelRequest) !?[]const u8 {
    if (request.credential.credentialSource() != .configured) return error.ConfiguredProviderCredentialRequired;
    const token = request.credential.secret();
    if (token) |value| {
        if (value.len > max_secret_bytes) return error.InvalidConfiguredProviderCredential;
        for (value) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidConfiguredProviderCredential;
    }
    switch (definition.auth) {
        .none => if (token != null) return error.UnexpectedConfiguredProviderCredential,
        .bearer => if (token == null) return error.MissingConfiguredProviderCredential,
        .command => if (token != null) return error.UnexpectedConfiguredProviderCredential,
    }
    return token;
}

fn firstResponseMs(definition: *const definitions.Definition) u32 {
    return definition.timeouts.first_response_ms orelse default_first_response_ms;
}

pub fn send(alloc: Allocator, definition: *const definitions.Definition, request: streams.ModelRequest, payload: []const u8, consume: ConsumeFn) !streams.Result {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (definition.auth == .command) {
        if (comptime build_options.libfx) return error.ConfiguredCommandAuthUnavailable;
        _ = try tokenOf(definition, request);
        var lease = command_auth.token(alloc, commandConnection(definition), request.cancel_flag, request.deadline) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Cancelled => error.Cancelled,
            error.Timeout => error.Timeout,
            error.HelperFailed => error.ConfiguredCommandAuthFailed,
            error.TooManyConnections => error.ConfiguredCommandAuthLimit,
        };
        defer lease.deinit(alloc);
        var headers = try Headers.resolve(alloc, definition, lease.headers);
        defer headers.deinit(alloc);
        var result = try postAndClassify(alloc, definition, request, lease.token, &headers, payload, consume);
        if (result == .failed and result.failed.http_status == .unauthorized) {
            command_auth.refused(definition.binding_identity(), lease.gen);
            result.failed.renews_credential_on_replay = true;
        }
        return result;
    }
    const token = try tokenOf(definition, request);
    var headers = try Headers.resolve(alloc, definition, &.{});
    defer headers.deinit(alloc);
    return postAndClassify(alloc, definition, request, token, &headers, payload, consume);
}

fn postAndClassify(
    alloc: Allocator,
    definition: *const definitions.Definition,
    request: streams.ModelRequest,
    token: ?[]const u8,
    headers: *const Headers,
    payload: []const u8,
    consume: ConsumeFn,
) !streams.Result {
    var wait: request_deadlines.Wait = .connecting;
    return post(alloc, definition, request, token, headers, payload, consume, &wait) catch |err| {
        request.attempt_evidence.network_failure = client_mod.networkFailureEvidence(err, request.delivery.load());
        if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (request.deadline) |deadline| if (expired(deadline)) return error.Timeout;
        if (err == error.Timeout or err == error.StreamStalled) {
            debug_trace.logf("gateway", "event=configured_wait_ran_out connection={s} setting={s} err={s}", .{ definition.id, wait.setting(), @errorName(err) });
        }
        if (err == error.Timeout and wait == .awaiting_head) {
            request.attempt_evidence.expired_wait = .{ .wait = wait, .connection = definition.id, .bound_ms = firstResponseMs(definition) };
        }
        return err;
    };
}

fn post(
    alloc: Allocator,
    definition: *const definitions.Definition,
    request: streams.ModelRequest,
    token: ?[]const u8,
    headers: *const Headers,
    payload: []const u8,
    consume: ConsumeFn,
    wait: *request_deadlines.Wait,
) !streams.Result {
    const url = try definition.request_url(alloc);
    defer alloc.free(url);
    const authorization = if (token) |value| try secret.allocPrint(alloc, "Bearer {s}", .{value}) else null;
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);
    var uri = try std.Uri.parse(url);
    uri.scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) "https" else if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) "http" else return error.UnsupportedUriScheme;
    const extra = try std.mem.concat(alloc, std.http.Header, &.{ &.{.{ .name = "accept", .value = "text/event-stream" }}, headers.list });
    defer alloc.free(extra);
    try request.admission.admit();
    const timeouts = definition.timeouts;
    var opened = try client_mod.openBoundedPost(request.cancel_flag, phaseDeadline(timeouts.connect_ms orelse default_connect_ms, request.deadline), .{
        .uri = uri,
        .authorization = authorization,
        .extra_headers = extra,
    });
    defer opened.deinit();
    wait.* = .awaiting_head;
    const http = &opened.request;
    var watch: client_mod.ConnectionWatch = .init(.{
        .timeout_ms = firstResponseMs(definition),
        .stall_timeout_ms = if (timeouts.stall_ms) |stall_ms| stall_ms else client_mod.ConnectionWatch.bodyStallTimeoutMs(request.deadline),
    });
    defer watch.stop();
    if (http.connection) |connection| try watch.start(request.cancel_flag, request.deadline, connection.stream_writer.stream);
    if (watch.armHead()) |err| return err;
    http.transfer_encoding = .{ .content_length = payload.len };
    var buffer: [8192]u8 = undefined;
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    request.delivery.markPossiblySent();
    var body = try http.sendBodyUnflushed(&buffer);
    try body.writer.writeAll(payload);
    try body.end();
    if (http.connection) |connection| try connection.flush();
    var response = http.receiveHead(&.{}) catch |err| return watch.failure(err);
    if (watch.commitHead()) |err| return err;
    wait.* = .streaming;
    if (response.head.status != .ok) {
        watch.stop();
        watch = .init(.{ .patient = true, .stall_timeout_ms = std.math.maxInt(i64) });
        if (http.connection) |connection| try watch.start(request.cancel_flag, phaseDeadline(short_reply_ms, request.deadline), connection.stream_writer.stream);
    }
    var retry_after: ?u64 = null;
    var response_headers = response.head.iterateHeaders();
    while (response_headers.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
        retry_after = std.fmt.parseUnsigned(u64, std.mem.trim(u8, header.value, " \t"), 10) catch null;
        break;
    };
    var transfer: [64 * 1024]u8 = undefined;
    const reader = response.reader(&transfer);
    if (response.head.status != .ok) {
        var detail = reader.allocRemaining(alloc, .limited(max_error_bytes)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "Provider error response exceeded the local limit"),
            else => return err,
        };
        detail = try headers.mask(alloc, detail, token);
        return .{ .failed = .{ .kind = client_mod.httpFailureKind(alloc, .fromHttpStatus(response.head.status), detail), .http_status = response.head.status, .detail = detail, .retry_after_seconds = retry_after, .ownership = .owned } };
    }
    var result = consume(alloc, reader, request, watch.progress()) catch |err| return watch.failure(err);
    if (watch.finish()) |err| {
        result.deinit(alloc);
        return err;
    }
    if (result == .failed and result.failed.ownership == .owned) {
        if (result.failed.detail) |detail| {
            result.failed.detail = null;
            result.failed.detail = headers.mask(alloc, @constCast(detail), token) catch |err| {
                result.deinit(alloc);
                return err;
            };
        }
    }
    return result;
}

pub const ModelsFailure = enum {
    cancelled,
    credential,
    transport,
    timeout,
    http_status,
    malformed,

    pub fn text(self: ModelsFailure) []const u8 {
        return switch (self) {
            .cancelled => "the request was cancelled",
            .credential => "its key or a header is not set in the environment",
            .transport => "the server could not be reached",
            .timeout => "the server did not answer in time",
            .http_status => "the server refused the request",
            .malformed => "the reply was not a model list",
        };
    }
};

pub const ModelsResult = union(enum) {
    ids: std.ArrayList([]u8),
    failure: ModelsFailure,
};

pub fn freeIds(alloc: Allocator, ids: *std.ArrayList([]u8)) void {
    for (ids.items) |id| alloc.free(id);
    ids.deinit(alloc);
}

const ModelsResponse = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *ModelsResponse, alloc: Allocator) void {
        alloc.free(self.body);
        self.* = undefined;
    }
};

const ModelsOperation = struct {
    alloc: Allocator,
    url: []const u8,
    authorization: ?[]const u8,
    headers: []const std.http.Header,

    pub fn run(self: *@This()) !ModelsResponse {
        var request_headers: std.http.Client.Request.Headers = .{
            .user_agent = .{ .override = client_mod.user_agent },
            .accept_encoding = .omit,
        };
        if (self.authorization) |value| request_headers.authorization = .{ .override = value };
        const body_buffer = try self.alloc.alloc(u8, max_models_bytes + 1);
        defer self.alloc.free(body_buffer);
        var response_writer = std.Io.Writer.fixed(body_buffer);
        const extra = try std.mem.concat(self.alloc, std.http.Header, &.{ &.{.{ .name = "accept", .value = "application/json" }}, self.headers });
        defer self.alloc.free(extra);
        const result = client_mod.fetchWholeBodyOnOpenJob(.{
            .location = .{ .url = self.url },
            .method = .GET,
            .headers = request_headers,
            .extra_headers = extra,
            .response_writer = &response_writer,
            .redirect_behavior = .unhandled,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.ModelListTooLarge,
            else => return err,
        };
        const body = response_writer.buffered();
        if (body.len > max_models_bytes) return error.ModelListTooLarge;
        return .{ .status = result.status, .body = try self.alloc.dupe(u8, body) };
    }
};

fn modelsFailureFor(err: anyerror) ModelsFailure {
    return if (catalog_fetch_failure.classify(err).category == .malformed_response) .malformed else .transport;
}

pub fn fetchModelIds(alloc: Allocator, definition: *const definitions.Definition, cancel_flag: ?*std.atomic.Value(bool)) Allocator.Error!ModelsResult {
    var never_cancelled = std.atomic.Value(bool).init(false);
    const cancel = cancel_flag orelse &never_cancelled;
    if (cancel.load(.seq_cst)) return .{ .failure = .cancelled };
    const bound_ms = definition.timeouts.first_response_ms orelse short_reply_ms;
    const deadline = std.Io.Clock.Timestamp.fromNow(io.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(bound_ms) });
    if (definition.auth == .command) {
        if (comptime build_options.libfx) return .{ .failure = .credential };
        var lease = command_auth.token(alloc, commandConnection(definition), cancel, deadline) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Cancelled => .{ .failure = .cancelled },
            error.Timeout => .{ .failure = .timeout },
            error.HelperFailed, error.TooManyConnections => .{ .failure = .credential },
        };
        defer lease.deinit(alloc);
        var headers = Headers.resolve(alloc, definition, lease.headers) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failure = .credential },
        };
        defer headers.deinit(alloc);
        const authorization = try alloc.print("Bearer {s}", .{lease.token});
        defer secret.zeroAndFree(alloc, authorization);
        var status: ?std.http.Status = null;
        const result = try fetchModelsWithAuth(alloc, definition, cancel, deadline, bound_ms, authorization, headers.list, &status);
        if (result == .failure and result.failure == .http_status and status == .unauthorized) {
            command_auth.refused(definition.binding_identity(), lease.gen);
        }
        return result;
    }
    var headers = Headers.resolve(alloc, definition, &.{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = .credential },
    };
    defer headers.deinit(alloc);
    var authorization: ?[]u8 = null;
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);
    switch (definition.auth) {
        .none => {},
        .bearer => |env| {
            const token = io.getenv(env) orelse return .{ .failure = .credential };
            if (token.len == 0 or token.len > max_secret_bytes) return .{ .failure = .credential };
            for (token) |byte| if (byte <= 0x20 or byte >= 0x7f) return .{ .failure = .credential };
            authorization = try alloc.print("Bearer {s}", .{token});
        },
        .command => return .{ .failure = .credential },
    }
    return fetchModelsWithAuth(alloc, definition, cancel, deadline, bound_ms, authorization, headers.list, null);
}

fn fetchModelsWithAuth(
    alloc: Allocator,
    definition: *const definitions.Definition,
    cancel: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    bound_ms: u32,
    authorization: ?[]const u8,
    headers: []const std.http.Header,
    status_out: ?*?std.http.Status,
) Allocator.Error!ModelsResult {
    const url = try definition.models_url(alloc);
    defer alloc.free(url);
    var operation = ModelsOperation{ .alloc = alloc, .url = url, .authorization = authorization, .headers = headers };
    var response = client_mod.runBoundedHttpOperation(ModelsResponse, alloc, cancel, deadline, &operation) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return .{ .failure = .cancelled },
        error.Timeout => {
            debug_trace.logf("gateway", "event=configured_models_timeout connection={s} setting=timeouts.first_response_ms bound_ms={d}", .{ definition.id, bound_ms });
            return .{ .failure = .timeout };
        },
        error.ModelListTooLarge => return .{ .failure = .malformed },
        else => |other| return .{ .failure = modelsFailureFor(other) },
    };
    defer response.deinit(alloc);
    if (response.status != .ok) {
        if (status_out) |out| out.* = response.status;
        return .{ .failure = .http_status };
    }
    return parseModelIds(alloc, response.body);
}

pub fn parseModelIds(alloc: Allocator, body: []const u8) Allocator.Error!ModelsResult {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = .malformed },
    };
    defer parsed.deinit();
    const list = switch (parsed.value) {
        .array => |array| array,
        .object => |object| switch (object.get("data") orelse return .{ .failure = .malformed }) {
            .array => |array| array,
            else => return .{ .failure = .malformed },
        },
        else => return .{ .failure = .malformed },
    };
    var ids: std.ArrayList([]u8) = .empty;
    errdefer freeIds(alloc, &ids);
    var seen: collections.StringArrayMap(void) = .empty;
    defer seen.deinit(alloc);
    for (list.items) |entry| {
        if (entry != .object) continue;
        const id = switch (entry.object.get("id") orelse continue) {
            .string => |string| string,
            else => continue,
        };
        definitions.validate_model_id(id) catch continue;
        const slot = try seen.getOrPut(alloc, id);
        if (slot.found_existing) continue;
        const owned = try alloc.dupe(u8, id);
        errdefer alloc.free(owned);
        try ids.append(alloc, owned);
        slot.key_ptr.* = owned;
    }
    return .{ .ids = ids };
}

const CaptureServer = struct {
    alloc: Allocator,
    state: *State,
    thread: std.Thread,

    const max_requests = 4;

    const State = struct {
        alloc: Allocator,
        server: std.Io.net.Server,
        answers: []const []const u8,
        heads: [max_requests]?[]u8 = @splat(null),
        count: usize = 0,
        joined: bool = false,
        stopping: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *State) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *State) !void {
            const zio = io.getIo();
            for (self.answers, 0..) |answer, index| {
                const stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
                defer stream.close(zio);
                var read_buffer: [4096]u8 = undefined;
                var reader = stream.reader(zio, &read_buffer);
                var head_buf: [16 * 1024]u8 = undefined;
                var head_len: usize = 0;
                while (head_len < head_buf.len) {
                    head_buf[head_len] = try reader.interface.takeByte();
                    head_len += 1;
                    if (std.mem.endsWith(u8, head_buf[0..head_len], "\r\n\r\n")) break;
                }
                const head = head_buf[0..head_len];
                const body_len = contentLength(head);
                for (0..body_len) |_| _ = try reader.interface.takeByte();
                self.heads[index] = try self.alloc.dupe(u8, head);
                self.count = index + 1;
                var write_buffer: [4096]u8 = undefined;
                var writer = stream.writer(zio, &write_buffer);
                writer.interface.writeAll(answer) catch {};
                writer.interface.flush() catch {};
            }
        }
    };

    fn contentLength(head: []const u8) usize {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) continue;
            return std.fmt.parseUnsigned(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
        }
        return 0;
    }

    fn start(alloc: Allocator, answers: []const []const u8) !CaptureServer {
        std.debug.assert(answers.len <= max_requests);
        const zio = io.getIo();
        const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        const state = try alloc.create(State);
        errdefer alloc.destroy(state);
        state.* = .{
            .alloc = alloc,
            .server = try std.Io.net.IpAddress.listen(&address, zio, .{ .reuse_address = true }),
            .answers = answers,
        };
        errdefer state.server.deinit(zio);
        const thread = try std.Thread.spawn(.{}, State.run, .{state});
        return .{ .alloc = alloc, .state = state, .thread = thread };
    }

    fn url(self: CaptureServer, alloc: Allocator, path: []const u8) ![]u8 {
        return alloc.print("http://127.0.0.1:{d}{s}", .{ self.state.server.socket.address.getPort(), path });
    }

    fn headAt(self: CaptureServer, index: usize) []const u8 {
        return self.state.heads[index].?;
    }

    fn finish(self: CaptureServer) !void {
        if (!self.state.joined) {
            self.thread.join();
            self.state.joined = true;
        }
        if (self.state.failure) |err| return err;
    }

    fn deinit(self: CaptureServer) void {
        if (!self.state.joined) {
            self.state.stopping.store(true, .seq_cst);
            self.thread.join();
            self.state.joined = true;
        }
        self.state.server.deinit(io.getIo());
        for (self.state.heads) |maybe_head| if (maybe_head) |head| self.alloc.free(head);
        self.alloc.destroy(self.state);
    }
};
