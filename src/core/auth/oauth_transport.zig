const std = @import("std");
const secret = @import("secret.zig");

const Allocator = std.mem.Allocator;

pub const Method = enum {
    get,
    post_form,
    post_json,
};

pub const default_request_timeout_ms: i64 = 15_000;

pub const Request = struct {
    method: Method,
    url: []const u8,
    payload: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    dpop: ?[]const u8 = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    deadline: ?std.Io.Clock.Timestamp = null,
    max_response_bytes: ?usize = null,
    outlives_cancel: bool = false,
    send_gate: ?*SendGate = null,
};

pub const SendGate = struct {
    cancel_flag: *std.atomic.Value(bool),
    state: std.atomic.Value(State) = .init(.waiting),

    const State = enum(u8) { waiting, sending, cancelled };

    pub fn cancelBeforeSend(self: *SendGate) bool {
        if (!self.cancel_flag.load(.seq_cst)) return false;
        return self.state.cmpxchgStrong(.waiting, .cancelled, .seq_cst, .seq_cst) == null;
    }

    pub fn beginSend(self: *SendGate) error{Cancelled}!void {
        if (self.state.cmpxchgStrong(.waiting, .sending, .seq_cst, .seq_cst) != null) return error.Cancelled;
    }

    pub fn cancelled(self: *const SendGate) bool {
        return self.state.load(.seq_cst) == .cancelled;
    }

    fn sent(self: *const SendGate) bool {
        return self.state.load(.seq_cst) == .sending;
    }
};

pub const Disposition = enum {
    accepted,
    rejected,
};

pub const Response = struct {
    disposition: Disposition,
    body: []u8,
    status: u16 = 0,
    dpop_nonce: ?[]u8 = null,
    date_header: ?[]u8 = null,

    pub fn deinit(self: *Response, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.body);
        if (self.dpop_nonce) |nonce| secret.zeroAndFree(alloc, nonce);
        if (self.date_header) |date| alloc.free(date);
        self.* = .{
            .disposition = .rejected,
            .body = &.{},
        };
    }

    pub fn takeBody(self: *Response) []u8 {
        const body = self.body;
        self.body = &.{};
        return body;
    }
};

pub const ExecuteFn = *const fn (
    ?*anyopaque,
    Allocator,
    Request,
) anyerror!Response;

pub const Provider = struct {
    context: ?*anyopaque = null,
    execute_fn: ExecuteFn,

    pub fn execute(self: Provider, alloc: Allocator, request: Request) !Response {
        return self.execute_fn(self.context, alloc, request);
    }
};

pub const Cancellable = struct {
    inner: Provider,
    cancel_flag: *std.atomic.Value(bool),
    cancel_until_sent: bool = false,
    refresh_sent: std.atomic.Value(bool) = .init(false),

    pub fn provider(self: *Cancellable) Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: Request) !Response {
        const self: *Cancellable = @ptrCast(@alignCast(raw.?));
        if (request.outlives_cancel) return self.executeRefresh(alloc, request);
        var bounded = request;
        bounded.cancel_flag = self.cancel_flag;
        return self.inner.execute(alloc, bounded);
    }

    fn executeRefresh(self: *Cancellable, alloc: Allocator, request: Request) !Response {
        if (self.refresh_sent.load(.seq_cst)) return self.inner.execute(alloc, request);
        if (self.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (!self.cancel_until_sent) {
            self.refresh_sent.store(true, .seq_cst);
            return self.inner.execute(alloc, request);
        }
        var gate: SendGate = .{ .cancel_flag = self.cancel_flag };
        defer if (gate.sent()) self.refresh_sent.store(true, .seq_cst);
        var gated = request;
        gated.send_gate = &gate;
        return self.inner.execute(alloc, gated);
    }
};

fn unavailable(
    _: ?*anyopaque,
    _: Allocator,
    _: Request,
) !Response {
    return error.OAuthTransportUnavailable;
}

const TwoRequestRefresh = struct {
    cancel: *std.atomic.Value(bool),
    cancel_before_send: bool = false,
    calls: usize = 0,

    fn provider(self: *TwoRequestRefresh) Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: Request) !Response {
        const self: *TwoRequestRefresh = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls == 1 and self.cancel_before_send) self.cancel.store(true, .seq_cst);
        if (request.send_gate) |gate| {
            if (gate.cancelBeforeSend()) return error.Cancelled;
            try gate.beginSend();
        }
        if (request.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        if (self.calls == 1) self.cancel.store(true, .seq_cst);
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, if (self.calls == 1) "tokens" else "account") };
    }
};

pub const unavailable_provider = Provider{
    .execute_fn = unavailable,
};
