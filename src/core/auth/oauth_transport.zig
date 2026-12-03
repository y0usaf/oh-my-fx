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

test "cancellable transport adds its cancel flag to every request" {
    const Recorder = struct {
        seen: ?*std.atomic.Value(bool) = null,

        fn execute(raw: ?*anyopaque, _: Allocator, request: Request) !Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.seen = request.cancel_flag;
            return .{ .disposition = .accepted, .body = &.{} };
        }
    };
    var recorder: Recorder = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var cancellable: Cancellable = .{
        .inner = .{ .context = &recorder, .execute_fn = Recorder.execute },
        .cancel_flag = &cancel,
    };
    var response = try cancellable.provider().execute(std.testing.allocator, .{ .method = .get, .url = "https://issuer.test" });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(&cancel, recorder.seen.?);

    recorder.seen = &cancel;
    var refresh = try cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true });
    defer refresh.deinit(std.testing.allocator);
    try std.testing.expect(recorder.seen == null);
    var next_refresh: Cancellable = .{
        .inner = .{ .context = &recorder, .execute_fn = Recorder.execute },
        .cancel_flag = &cancel,
    };
    recorder.seen = &cancel;
    cancel.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, next_refresh.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true }));
    try std.testing.expectEqual(&cancel, recorder.seen.?);
}

test "a refresh stopped by a cancel before its send returns Cancelled" {
    const Lookup = struct {
        cancel: *std.atomic.Value(bool),
        polls: usize = 0,

        fn execute(raw: ?*anyopaque, _: Allocator, request: Request) !Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const gate = request.send_gate orelse return error.TestUnexpectedResult;
            while (self.polls < 1000) : (self.polls += 1) {
                if (self.polls == 2) self.cancel.store(true, .seq_cst);
                if (gate.cancelBeforeSend()) return error.Cancelled;
            }
            return error.TestUnexpectedResult;
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var lookup: Lookup = .{ .cancel = &cancel };
    var cancellable: Cancellable = .{
        .inner = .{ .context = &lookup, .execute_fn = Lookup.execute },
        .cancel_flag = &cancel,
        .cancel_until_sent = true,
    };
    try std.testing.expectError(error.Cancelled, cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true }));
    try std.testing.expectEqual(@as(usize, 2), lookup.polls);
}

test "a refresh that has started to send ignores a cancel" {
    const Answer = struct {
        cancel: *std.atomic.Value(bool),

        fn execute(raw: ?*anyopaque, _: Allocator, request: Request) !Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const gate = request.send_gate orelse return error.TestUnexpectedResult;
            try gate.beginSend();
            self.cancel.store(true, .seq_cst);
            if (gate.cancelBeforeSend()) return error.TestUnexpectedResult;
            return .{ .disposition = .accepted, .body = try std.testing.allocator.dupe(u8, "tokens") };
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var answer: Answer = .{ .cancel = &cancel };
    var cancellable: Cancellable = .{
        .inner = .{ .context = &answer, .execute_fn = Answer.execute },
        .cancel_flag = &cancel,
        .cancel_until_sent = true,
    };
    var response = try cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("tokens", response.body);
}

test "a send gate lets a cancel win only before the send starts" {
    var cancel = std.atomic.Value(bool).init(true);
    var cancelled_first: SendGate = .{ .cancel_flag = &cancel };
    try std.testing.expect(cancelled_first.cancelBeforeSend());
    try std.testing.expect(cancelled_first.cancelled());
    try std.testing.expectError(error.Cancelled, cancelled_first.beginSend());

    cancel.store(false, .seq_cst);
    var sent_first: SendGate = .{ .cancel_flag = &cancel };
    try sent_first.beginSend();
    cancel.store(true, .seq_cst);
    try std.testing.expect(!sent_first.cancelBeforeSend());
    try std.testing.expect(!sent_first.cancelled());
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

test "a cancel after a refresh starts to send lets the rest of the refresh run" {
    for ([_]bool{ false, true }) |cancel_until_sent| {
        var cancel = std.atomic.Value(bool).init(false);
        var issuer: TwoRequestRefresh = .{ .cancel = &cancel };
        var cancellable: Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel, .cancel_until_sent = cancel_until_sent };
        var token = try cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true });
        defer token.deinit(std.testing.allocator);
        try std.testing.expect(cancel.load(.seq_cst));

        var account = try cancellable.provider().execute(std.testing.allocator, .{ .method = .get, .url = "https://issuer.test/userinfo", .outlives_cancel = true });
        defer account.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("account", account.body);
        try std.testing.expectEqual(@as(usize, 2), issuer.calls);
    }
}

test "a refresh cancelled before its first send sends none of its later requests" {
    var cancel = std.atomic.Value(bool).init(false);
    var issuer: TwoRequestRefresh = .{ .cancel = &cancel, .cancel_before_send = true };
    var cancellable: Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel, .cancel_until_sent = true };
    try std.testing.expectError(error.Cancelled, cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true }));
    try std.testing.expectError(error.Cancelled, cancellable.provider().execute(std.testing.allocator, .{ .method = .get, .url = "https://issuer.test/userinfo", .outlives_cancel = true }));
    try std.testing.expectEqual(@as(usize, 1), issuer.calls);
}

test "a cancel after a refresh sent still cuts off a request outside the refresh" {
    var cancel = std.atomic.Value(bool).init(false);
    var issuer: TwoRequestRefresh = .{ .cancel = &cancel };
    var cancellable: Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel, .cancel_until_sent = true };
    var token = try cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true });
    defer token.deinit(std.testing.allocator);
    try std.testing.expectError(error.Cancelled, cancellable.provider().execute(std.testing.allocator, .{ .method = .get, .url = "https://issuer.test/models" }));
}

pub const unavailable_provider = Provider{
    .execute_fn = unavailable,
};

test "response transfers owned bytes exactly once" {
    var response = Response{
        .disposition = .accepted,
        .body = try std.testing.allocator.dupe(u8, "secret"),
        .dpop_nonce = try std.testing.allocator.dupe(u8, "nonce-secret"),
        .date_header = try std.testing.allocator.dupe(u8, "Thu, 01 Jan 1970 00:00:00 GMT"),
    };
    const body = response.takeBody();
    defer secret.zeroAndFree(std.testing.allocator, body);

    response.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), response.body.len);
    try std.testing.expect(response.dpop_nonce == null);
    try std.testing.expect(response.date_header == null);
    try std.testing.expectEqualStrings("secret", body);
}
