const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../../shared/io.zig");
const secret = @import("../../auth/secret.zig");
const gateway_client = @import("../../../gateway/client.zig");
const credentials = @import("credentials.zig");
const transport = @import("transport.zig");

pub const connect_limit_ms: i64 = 10_000;
pub const call_limit_ms: i64 = 30_000;
pub const bring_back_idle_limit_ms: i64 = 30_000;
pub const no_limit_ms: i64 = std.math.maxInt(i64);
pub const max_log_line_bytes: usize = 256 * 1024;
const send_buffer_bytes: usize = 16 * 1024;
const read_chunk_bytes: usize = 4 * 1024;
const transfer_buffer_bytes: usize = 16 * 1024;

pub const Limits = struct {
    connect_ms: i64 = connect_limit_ms,
    total_ms: i64 = no_limit_ms,
    idle_ms: i64 = no_limit_ms,
};

pub const buffered_limits: Limits = .{ .total_ms = call_limit_ms };
pub const exec_limits: Limits = .{};
pub const bring_back_limits: Limits = .{ .idle_ms = bring_back_idle_limit_ms };
pub const reattach_limits: Limits = exec_limits;
pub const upload_base_ms: i64 = 30_000;
pub const upload_unit_bytes: u64 = 128 * 1024;
pub const upload_ms_per_unit: i64 = 1_000;

pub fn fsWriteLimits(chunk_bytes: u64) Limits {
    return uploadLimits(chunk_bytes, upload_base_ms, upload_ms_per_unit);
}

fn uploadLimits(chunk_bytes: u64, base_ms: i64, ms_per_unit: i64) Limits {
    const units: i64 = @intCast(chunk_bytes / upload_unit_bytes);
    return .{ .total_ms = base_ms + units * ms_per_unit };
}

pub const Sized = struct {
    len: u64,
    source: *std.Io.Reader,
};

/// with Transfer-Encoding: chunked. Both are copied from their reader, so the
pub const Body = union(enum) {
    none,
    sized: Sized,
    chunked: *std.Io.Reader,
};

pub const Call = struct {
    step: []const u8,
    method: std.http.Method,
    path: []const u8,
    headers: []const std.http.Header = &.{},
    body: Body = .none,
    content_type: []const u8 = "application/json",
    limits: Limits = buffered_limits,
    sent: ?*std.atomic.Value(bool) = null,
    send_gate: ?*std.atomic.Value(u8) = null,
};

pub const gate_open: u8 = 0;
pub const gate_began: u8 = 1;
pub const gate_closed: u8 = 2;

pub const StreamError = std.mem.Allocator.Error || error{
    Cancelled,
    ConnectTimeout,
    Timeout,
    StreamStalled,
    TransportFailed,
    BodyLengthMismatch,
    BodyTooLarge,
    InvalidPath,
    LogLineTooLong,
};

pub const Stream = struct {
    alloc: std.mem.Allocator,
    cancel: *std.atomic.Value(bool),
    total_deadline: ?std.Io.Clock.Timestamp,
    opened: gateway_client.OpenedRequest,
    response: std.http.Client.Response = undefined,
    body: *std.Io.Reader = undefined,
    watch: *gateway_client.ConnectionWatch,
    line_buffer: []u8,
    transfer: []u8,
    status: u16,

    pub fn nextLine(self: *Stream) StreamError!?[]u8 {
        var length: usize = 0;
        while (true) {
            if (self.cancel.load(.seq_cst)) return error.Cancelled;
            const buffered = self.body.buffered();
            if (std.mem.findScalar(u8, buffered, '\n')) |end| {
                try self.appendLine(&length, buffered[0..end]);
                self.body.toss(end + 1);
                return self.line_buffer[0..length];
            }
            try self.appendLine(&length, buffered);
            self.body.toss(buffered.len);
            self.body.fillMore() catch |err| switch (err) {
                error.EndOfStream => {
                    try self.endOfBody();
                    return if (length == 0) null else self.line_buffer[0..length];
                },
                error.ReadFailed => return self.failure(error.ReadFailed),
            };
            self.markProgress();
        }
    }

    fn appendLine(self: *Stream, length: *usize, piece: []const u8) StreamError!void {
        if (piece.len > max_log_line_bytes - length.*) return error.LogLineTooLong;
        @memcpy(self.line_buffer[length.*..][0..piece.len], piece);
        length.* += piece.len;
    }

    fn endOfBody(self: *Stream) StreamError!void {
        const cause = self.watch.failure(error.EndOfStream);
        if (cause != error.EndOfStream) return mapWatch(cause);
    }

    pub fn read(self: *Stream, dest: []u8) StreamError!usize {
        if (self.cancel.load(.seq_cst)) return error.Cancelled;
        while (self.body.bufferedLen() == 0) {
            self.body.fillMore() catch |err| switch (err) {
                error.EndOfStream => {
                    try self.endOfBody();
                    return 0;
                },
                error.ReadFailed => return self.failure(error.ReadFailed),
            };
            self.markProgress();
            if (self.cancel.load(.seq_cst)) return error.Cancelled;
        }
        const available = self.body.buffered();
        const count = @min(dest.len, available.len);
        @memcpy(dest[0..count], available[0..count]);
        self.body.toss(count);
        return count;
    }

    pub fn finish(self: *Stream) StreamError!void {
        if (self.watch.finish()) |err| return mapWatch(err);
    }

    pub fn close(self: *Stream) void {
        const alloc = self.alloc;
        self.watch.stop();
        alloc.destroy(self.watch);
        self.opened.deinit();
        alloc.free(self.line_buffer);
        alloc.free(self.transfer);
        alloc.destroy(self);
    }

    fn start(self: *Stream, call: Call) StreamError!void {
        const connection = self.opened.request.connection orelse return error.TransportFailed;
        if (call.send_gate) |gate| {
            if (gate.cmpxchgStrong(gate_open, gate_began, .seq_cst, .seq_cst) != null) return error.Cancelled;
        }
        self.watch.start(self.cancel, self.total_deadline, connection.stream_writer.stream) catch return error.TransportFailed;
        try self.sendBody(call.body);
        if (call.sent) |flag| flag.store(true, .seq_cst);
        if (self.cancel.load(.seq_cst)) return error.Cancelled;
        if (self.watch.armHead()) |err| return mapWatch(err);
        self.response = self.opened.request.receiveHead(&.{}) catch |err| return self.failure(err);
        if (self.watch.commitHead()) |err| return mapWatch(err);
        self.body = self.response.reader(self.transfer);
        self.status = @backingInt(self.response.head.status);
    }

    fn sendBody(self: *Stream, body: Body) StreamError!void {
        switch (body) {
            .none => {
                if (self.opened.request.method.requestHasBody()) {
                    self.opened.request.transfer_encoding = .{ .content_length = 0 };
                    var empty = std.Io.Reader.fixed("");
                    try self.writeBody(&empty, 0);
                } else {
                    self.opened.request.sendBodiless() catch |err| return self.failure(err);
                }
            },
            .sized => |sized| {
                self.opened.request.transfer_encoding = .{ .content_length = sized.len };
                try self.writeBody(sized.source, sized.len);
            },
            .chunked => |source| {
                self.opened.request.transfer_encoding = .chunked;
                try self.writeBody(source, null);
            },
        }
    }

    fn writeBody(self: *Stream, source: *std.Io.Reader, expected: ?u64) StreamError!void {
        var buffer: [send_buffer_bytes]u8 = undefined;
        var body_writer = self.opened.request.sendBodyUnflushed(&buffer) catch |err| return self.failure(err);
        const copied = source.streamRemaining(&body_writer.writer) catch |err| return self.failure(err);
        if (expected) |len| {
            if (copied != len) return error.BodyLengthMismatch;
        }
        body_writer.end() catch |err| return self.failure(err);
        if (self.opened.request.connection) |connection| {
            connection.flush() catch |err| return self.failure(err);
        }
    }

    fn failure(self: *Stream, err: anyerror) StreamError {
        if (self.cancel.load(.seq_cst)) return error.Cancelled;
        const cause = self.watch.failure(err);
        if (cause == err and self.totalExpired()) return error.Timeout;
        return mapWatch(cause);
    }

    fn totalExpired(self: *const Stream) bool {
        const limit = self.total_deadline orelse return false;
        return !std.Io.Clock.Timestamp.compare(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake), .lt, limit);
    }

    fn markProgress(self: *Stream) void {
        const progress = self.watch.progress();
        progress.mark_fn(progress.context);
    }
};

pub fn open(
    alloc: std.mem.Allocator,
    cancel: *std.atomic.Value(bool),
    base: transport.BaseUrl,
    real: credentials.Token,
    trace: credentials.Trace,
    call: Call,
) StreamError!*Stream {
    const stream = openCall(alloc, cancel, base, real, call) catch |err| {
        transport.traceFailure(trace, call.step, err);
        return err;
    };
    transport.traceStatus(trace, call.step, stream.status);
    return stream;
}

fn openCall(
    alloc: std.mem.Allocator,
    cancel: *std.atomic.Value(bool),
    base: transport.BaseUrl,
    real: credentials.Token,
    call: Call,
) StreamError!*Stream {
    if (cancel.load(.seq_cst)) return error.Cancelled;
    const url = transport.requestUrl(alloc, base, call.path) catch |err| return mapTransport(err);
    defer alloc.free(url);
    const uri = std.Uri.parse(url) catch return error.InvalidPath;
    const authorization = try fmt_rt.allocPrint(alloc, "Bearer {s}", .{transport.bearerToken(base, real)});
    defer secret.zeroAndFree(alloc, authorization);

    var connect: Connect = .{
        .alloc = alloc,
        .uri = uri,
        .method = call.method,
        .authorization = authorization,
        .call = call,
    };
    const connect_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(call.limits.connect_ms),
    });
    var connected = gateway_client.runBoundedHttpOperation(Connected, alloc, cancel, connect_deadline, &connect) catch |err| {
        return mapConnect(err);
    };

    const line_buffer = alloc.alloc(u8, max_log_line_bytes) catch |err| {
        connected.deinit(alloc);
        return err;
    };
    const transfer = alloc.alloc(u8, transfer_buffer_bytes) catch |err| {
        alloc.free(line_buffer);
        connected.deinit(alloc);
        return err;
    };
    const watch = alloc.create(gateway_client.ConnectionWatch) catch |err| {
        alloc.free(transfer);
        alloc.free(line_buffer);
        connected.deinit(alloc);
        return err;
    };
    watch.* = .init(.{
        .timeout_ms = call_limit_ms,
        .patient = true,
        .stall_timeout_ms = call.limits.idle_ms,
    });
    const stream = alloc.create(Stream) catch |err| {
        alloc.destroy(watch);
        alloc.free(transfer);
        alloc.free(line_buffer);
        connected.deinit(alloc);
        return err;
    };
    stream.* = .{
        .alloc = alloc,
        .cancel = cancel,
        .total_deadline = totalDeadline(call.limits.total_ms),
        .opened = connected.opened,
        .watch = watch,
        .line_buffer = line_buffer,
        .transfer = transfer,
        .status = 0,
    };
    errdefer stream.close();
    try stream.start(call);
    return stream;
}

pub fn callBuffered(
    alloc: std.mem.Allocator,
    cancel: *std.atomic.Value(bool),
    base: transport.BaseUrl,
    real: credentials.Token,
    trace: credentials.Trace,
    call: Call,
) StreamError!transport.Response {
    const stream = try open(alloc, cancel, base, real, trace, call);
    defer stream.close();
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(alloc);
    var chunk: [read_chunk_bytes]u8 = undefined;
    while (true) {
        const count = try stream.read(&chunk);
        if (count == 0) break;
        if (body.items.len + count > transport.max_response_bytes) return error.BodyTooLarge;
        try body.appendSlice(alloc, chunk[0..count]);
    }
    try stream.finish();
    return .{ .status = stream.status, .body = try body.toOwnedSlice(alloc) };
}

fn totalDeadline(total_ms: i64) ?std.Io.Clock.Timestamp {
    if (total_ms == no_limit_ms) return null;
    return std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(total_ms) });
}

const Connected = struct {
    opened: gateway_client.OpenedRequest,

    pub fn deinit(self: *Connected, alloc: std.mem.Allocator) void {
        _ = alloc;
        self.opened.deinit();
    }
};

const ConnectHook = if (builtin.is_test) struct {
    var opener: ?*const fn (*Connect) anyerror!Connected = null;
} else struct {};

const Connect = struct {
    alloc: std.mem.Allocator,
    uri: std.Uri,
    method: std.http.Method,
    authorization: []const u8,
    call: Call,

    pub fn run(self: *Connect) anyerror!Connected {
        if (comptime builtin.is_test) {
            if (ConnectHook.opener) |opener| return opener(self);
        }
        const opened = try gateway_client.openRequestOnJob(self.method, self.uri, .{
            .headers = .{
                .accept_encoding = .omit,
                .authorization = .{ .override = self.authorization },
                .content_type = if (hasBody(self.call.body)) .{ .override = self.call.content_type } else .default,
            },
            .extra_headers = self.call.headers,
            .redirect_behavior = .unhandled,
        });
        return .{ .opened = opened };
    }
};

fn hasBody(body: Body) bool {
    return switch (body) {
        .none => false,
        .sized, .chunked => true,
    };
}

fn mapTransport(err: transport.RequestError) StreamError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidPath => error.InvalidPath,
        else => error.TransportFailed,
    };
}

fn mapConnect(err: anyerror) StreamError {
    return switch (err) {
        error.Timeout => error.ConnectTimeout,
        else => mapWatch(err),
    };
}

fn mapWatch(err: anyerror) StreamError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Cancelled => error.Cancelled,
        error.Timeout => error.Timeout,
        error.StreamStalled => error.StreamStalled,
        else => error.TransportFailed,
    };
}

const CountingAllocator = struct {
    inner: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const memory = self.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grow(len);
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.resized(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const moved = self.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.resized(memory.len, new_len);
        return moved;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.live -= memory.len;
        self.inner.rawFree(memory, alignment, ret_addr);
    }

    fn grow(self: *CountingAllocator, bytes: usize) void {
        self.live += bytes;
        self.peak = @max(self.peak, self.live);
    }

    fn resized(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        if (new_len > old_len) self.grow(new_len - old_len) else self.live -= old_len - new_len;
    }
};
