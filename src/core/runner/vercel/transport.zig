const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const io_mod = @import("../../shared/io.zig");
const secret = @import("../../auth/secret.zig");
const gateway_client = @import("../../../gateway/client.zig");
const credentials = @import("credentials.zig");

pub const default_origin = "https://api.vercel.com";
pub const override_env = "FX_TEST_VERCEL_API_URL";
pub const test_token = "fx-test-token";
pub const request_deadline_ms: i64 = 10_000;
pub const max_response_bytes: usize = 256 * 1024;

pub const Kind = enum { default, loopback_test, ignored_override };

pub const BaseUrl = struct {
    kind: Kind,
    origin: []const u8,
};

pub fn resolveBaseUrl(override: ?[]const u8) BaseUrl {
    const value = override orelse return .{ .kind = .default, .origin = default_origin };
    if (isLoopbackOrigin(value)) return .{ .kind = .loopback_test, .origin = value };
    return .{ .kind = .ignored_override, .origin = default_origin };
}

const loopback_v4 = "http://127.0.0.1:";
const loopback_v6 = "http://[::1]:";

fn isLoopbackOrigin(value: []const u8) bool {
    const port_text = if (std.mem.startsWith(u8, value, loopback_v4))
        value[loopback_v4.len..]
    else if (std.mem.startsWith(u8, value, loopback_v6))
        value[loopback_v6.len..]
    else
        return false;
    return validPort(port_text);
}

fn validPort(text: []const u8) bool {
    if (text.len == 0 or text.len > 5 or text[0] == '0') return false;
    var port: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return false;
        port = port * 10 + (byte - '0');
    }
    return port >= 1 and port <= 65535;
}

pub fn bearerToken(base: BaseUrl, real: credentials.Token) []const u8 {
    return switch (base.kind) {
        .loopback_test => test_token,
        .default, .ignored_override => real.bytes(),
    };
}

pub const Call = struct {
    step: []const u8,
    method: std.http.Method,
    path: []const u8,
    body: ?[]const u8 = null,
    max_bytes: usize = max_response_bytes,
};

pub const Response = struct {
    status: u16,
    body: []u8,

    pub fn deinit(self: Response, alloc: std.mem.Allocator) void {
        alloc.free(self.body);
    }
};

pub const RequestError = std.mem.Allocator.Error || error{
    Cancelled,
    Timeout,
    TransportFailed,
    BodyTooLarge,
    InvalidPath,
};

fn request(
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    base: BaseUrl,
    real: credentials.Token,
    trace: credentials.Trace,
    call: Call,
) RequestError!Response {
    return requestWithin(alloc, cancel_flag, base, real, trace, call, request_deadline_ms);
}

pub fn requestWithin(
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    base: BaseUrl,
    real: credentials.Token,
    trace: credentials.Trace,
    call: Call,
    deadline_ms: i64,
) RequestError!Response {
    const response = perform(alloc, cancel_flag, base, real, call, deadline_ms) catch |err| {
        const mapped = mapError(err);
        traceFailure(trace, call.step, mapped);
        return mapped;
    };
    traceStatus(trace, call.step, response.status);
    return response;
}

fn perform(
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    base: BaseUrl,
    real: credentials.Token,
    call: Call,
    deadline_ms: i64,
) anyerror!Response {
    const url = try requestUrl(alloc, base, call.path);
    defer alloc.free(url);
    var operation: Operation = .{
        .alloc = alloc,
        .url = url,
        .bearer = bearerToken(base, real),
        .method = call.method,
        .body = call.body,
        .max_bytes = call.max_bytes,
    };
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(deadline_ms),
    });
    return gateway_client.runBoundedHttpOperation(Response, alloc, cancel_flag, deadline, &operation);
}

pub fn requestUrl(alloc: std.mem.Allocator, base: BaseUrl, path: []const u8) RequestError![]u8 {
    if (path.len == 0 or path[0] != '/') return error.InvalidPath;
    for (path) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidPath;
    }
    return fmt_rt.allocPrint(alloc, "{s}{s}", .{ base.origin, path });
}

const Operation = struct {
    alloc: std.mem.Allocator,
    url: []const u8,
    bearer: []const u8,
    method: std.http.Method,
    body: ?[]const u8,
    max_bytes: usize,

    pub fn run(self: *@This()) anyerror!Response {
        const uri = try std.Uri.parse(self.url);
        const authorization = try fmt_rt.allocPrint(self.alloc, "Bearer {s}", .{self.bearer});
        defer secret.zeroAndFree(self.alloc, authorization);
        const accept = [_]std.http.Header{.{ .name = "Accept", .value = "application/json" }};
        var opened = try gateway_client.openRequestOnJob(self.method, uri, .{
            .headers = .{
                .accept_encoding = .omit,
                .authorization = .{ .override = authorization },
                .content_type = if (self.body != null) .{ .override = "application/json" } else .default,
            },
            .extra_headers = &accept,
            .redirect_behavior = .unhandled,
        });
        defer opened.deinit();
        const req = &opened.request;

        if (self.body) |body| {
            const copy = try self.alloc.dupe(u8, body);
            defer self.alloc.free(copy);
            try req.sendBodyComplete(copy);
        } else if (self.method.requestHasBody()) {
            var empty: [0]u8 = .{};
            try req.sendBodyComplete(&empty);
        } else {
            try req.sendBodiless();
        }

        var response = try req.receiveHead(&.{});
        const status: u16 = @backingInt(response.head.status);
        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        const body = reader.allocRemaining(self.alloc, .limited(self.max_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return error.BodyTooLarge,
            else => return err,
        };
        return .{ .status = status, .body = body };
    }
};

fn mapError(err: anyerror) RequestError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => error.Cancelled,
        error.Timeout => error.Timeout,
        error.BodyTooLarge => error.BodyTooLarge,
        error.InvalidPath => error.InvalidPath,
        else => error.TransportFailed,
    };
}

pub fn traceStatus(trace: credentials.Trace, step: []const u8, status: u16) void {
    var buffer: [256]u8 = undefined;
    const text = fmt_rt.bufPrint(&buffer, "vercel request: step {s}, status {d}", .{ step, status }) catch return;
    trace.write(text);
}

pub fn traceFailure(trace: credentials.Trace, step: []const u8, err: anyerror) void {
    var buffer: [256]u8 = undefined;
    const text = fmt_rt.bufPrint(&buffer, "vercel request: step {s}, failed {s}", .{ step, @errorName(err) }) catch return;
    trace.write(text);
}
