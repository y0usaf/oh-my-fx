const std = @import("std");
const Io = std.Io;
const lines = @import("lines.zig");
const Bell = @import("bell.zig").Bell;
const sse = @import("../protocol/sse.zig");
const http_headers = @import("../protocol/http_headers.zig");
const wire = @import("../protocol/wire.zig");
const elicitation_url = @import("../protocol/elicitation_url.zig");
const Budget = @import("budget.zig").Budget;
const Read = @import("budget.zig").Read;
const host_api = @import("../host.zig");

pub const Options = struct {
    url: []const u8,
    headers: []const std.http.Header = &.{},
    proxy: host_api.Proxy = .{},
    max_message: usize = @import("limits.zig").max_message_bytes,
    max_in_flight: usize = 32,
    bell: ?*Bell = null,
    max_idle_ms: u32 = 60_000,
    prepare_tls: ?PrepareTls = null,
};

pub const PrepareTls = *const fn (*std.http.Client, std.Uri) anyerror!void;

pub const Method = enum { post, get, delete };

pub const Ending = enum {
    complete,
    accepted,
    http_failure,
    unreadable,
    broken,
    too_large,
    rejected,
};

pub const Incoming = union(enum) {
    message: struct { key: u64, status: u16, bytes: []const u8, message: wire.Message, event_id: ?[]const u8, retry_ms: ?u32 },
    refused: struct { key: u64, err: wire.DecodeError, bytes: []const u8, event_id: ?[]const u8, retry_ms: ?u32 },
    mark: struct { key: u64, event_id: ?[]const u8, retry_ms: ?u32 },
    session: struct { key: u64, id: []const u8 },
    opened: u64,
    ended: struct { key: u64, status: u16, how: Ending, challenge: ?[]const u8, bytes: u32 = 0 },
    fetched: struct { key: u64, status: u16, body: []const u8, location: ?[]const u8, media: []const u8, challenge: ?[]const u8 },
    timeout,
};

pub const Error = error{ InvalidUrl, TooManyInFlight, ConcurrencyUnavailable } || std.mem.Allocator.Error || Io.Cancelable;

const Posted = union(enum) {
    event: struct { key: u64, status: u16, data: ?[]u8, event_id: ?[]u8, retry_ms: ?u32 },
    session: struct { key: u64, id: []u8 },
    opened: u64,
    ended: struct { key: u64, status: u16, how: Ending, challenge: ?[]u8 = null, bytes: u32 = 0 },
    fetched: struct { key: u64, status: u16 = 0, body: ?[]u8 = null, location: ?[]u8 = null, media: ?[]u8 = null, challenge: ?[]u8 = null },

    fn free(p: Posted, gpa: std.mem.Allocator) void {
        switch (p) {
            .event => |e| {
                if (e.data) |d| gpa.free(d);
                if (e.event_id) |i| gpa.free(i);
            },
            .session => |s| gpa.free(s.id),
            .ended => |e| if (e.challenge) |c| gpa.free(c),
            .fetched => |f| {
                if (f.body) |b| gpa.free(b);
                if (f.location) |l| gpa.free(l);
                if (f.media) |m| gpa.free(m);
                if (f.challenge) |c| gpa.free(c);
            },
            .opened => {},
        }
    }
};

const waiting_room = 32;

const Slot = struct {
    state: enum { free, waiting, running } = .free,
    key: u64 = 0,
    order: u64 = 0,
    arena: std.heap.ArenaAllocator,
    future: Io.Future(void) = undefined,
    method: Method = .post,
    body: ?[]u8 = null,
    headers: []std.http.Header = &.{},
    fetch: ?struct { uri: std.Uri, content_type: []u8 } = null,
};

pub const Client = struct {
    io: Io,
    gpa: std.mem.Allocator,
    options: Options,
    uri: std.Uri,
    http: std.http.Client,
    queue: Io.Queue(Posted),
    queue_buffer: [64]Posted = undefined,
    slots: []Slot,
    running: usize = 0,
    sent: u64 = 0,
    own: Bell = undefined,
    held: ?Posted = null,
    budget: Budget,
    last_used_ms: i64 = 0,
    roots_error: ?anyerror = null,
    used_lock: Io.Mutex = .init,

    pub fn init(c: *Client, io: Io, gpa: std.mem.Allocator, options: Options) Error!void {
        const slots = try gpa.alloc(Slot, options.max_in_flight + waiting_room);
        for (slots) |*s| s.* = .{ .arena = .init(gpa) };
        c.* = .{
            .io = io,
            .gpa = gpa,
            .options = options,
            .uri = parseUrl(options.url) catch {
                gpa.free(slots);
                return error.InvalidUrl;
            },
            .http = .{ .allocator = gpa, .io = io, .http_proxy = options.proxy.http, .https_proxy = options.proxy.https },
            .queue = undefined,
            .slots = slots,
            .budget = .{ .max = options.max_message },
        };
        c.queue = .init(&c.queue_buffer);
        c.own.init(io);
    }

    pub fn deinit(c: *Client) void {
        for (c.slots) |*s| {
            if (s.state == .running) s.future.cancel(c.io);
            s.arena.deinit();
        }
        c.release();
        var leftover: [1]Posted = undefined;
        while ((c.queue.get(c.io, &leftover, 0) catch 0) == 1) leftover[0].free(c.gpa);
        c.http.deinit();
        c.gpa.free(c.slots);
        c.budget.deinit(c.gpa);
    }

    pub fn send(c: *Client, key: u64, method: Method, body: ?[]const u8, headers: []const std.http.Header) Error!void {
        const slot = try c.claim(key, method);
        errdefer slot.state = .free;
        const a = slot.arena.allocator();
        const all = try a.alloc(std.http.Header, headers.len + c.options.headers.len);
        for (headers, 0..) |h, i| all[i] = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
        @memcpy(all[headers.len..], c.options.headers);
        slot.headers = all;
        slot.body = if (body) |b| try a.dupe(u8, b) else null;
        if (c.running < c.options.max_in_flight) try c.start(slot);
    }

    pub fn fetch(c: *Client, key: u64, method: Method, url: []const u8, body: ?[]const u8, content_type: []const u8, headers: []const std.http.Header) Error!void {
        const slot = try c.claim(key, method);
        errdefer slot.state = .free;
        const a = slot.arena.allocator();
        const uri = try parseUrl(try a.dupe(u8, url));
        const all = try a.alloc(std.http.Header, headers.len);
        for (headers, all) |h, *o| o.* = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
        slot.headers = all;
        slot.body = if (body) |b| try a.dupe(u8, b) else null;
        slot.fetch = .{ .uri = uri, .content_type = try a.dupe(u8, content_type) };
        if (c.running < c.options.max_in_flight) try c.start(slot);
    }

    fn claim(c: *Client, key: u64, method: Method) Error!*Slot {
        const slot = for (c.slots) |*s| {
            if (s.state == .free) break s;
        } else return error.TooManyInFlight;
        _ = slot.arena.reset(.retain_capacity);
        c.sent += 1;
        slot.* = .{ .state = .waiting, .key = key, .order = c.sent, .method = method, .arena = slot.arena };
        return slot;
    }

    fn start(c: *Client, slot: *Slot) error{ConcurrencyUnavailable}!void {
        slot.future = c.io.concurrent(task, .{ c, slot }) catch return error.ConcurrencyUnavailable;
        slot.state = .running;
        c.running += 1;
    }

    fn task(c: *Client, slot: *const Slot) void {
        if (slot.fetch) |f|
            c.fetchTask(slot.key, slot.method, f.uri, slot.body, f.content_type, slot.headers)
        else
            c.exchange(slot.key, slot.method, slot.body, slot.headers);
    }

    fn startWaiting(c: *Client) void {
        if (c.running >= c.options.max_in_flight) return;
        var oldest: ?*Slot = null;
        for (c.slots) |*s| {
            if (s.state == .waiting and (oldest == null or s.order < oldest.?.order)) oldest = s;
        }
        if (oldest) |s| c.start(s) catch {};
    }

    pub fn cancel(c: *Client, key: u64) void {
        for (c.slots) |*s| if (s.state != .free and s.key == key) {
            if (s.state == .running) {
                s.future.cancel(c.io);
                c.running -= 1;
            }
            s.state = .free;
        };
        c.startWaiting();
    }

    pub fn next(c: *Client, timeout_ms: ?u32) Error!Incoming {
        const deadline = if (timeout_ms) |ms| now(c.io) + ms else null;
        while (true) {
            if (c.poll()) |incoming| return incoming;
            const left: ?u32 = if (deadline) |d| @intCast(@max(0, d - now(c.io))) else null;
            if (left == 0) return .timeout;
            try c.own.wait(left);
        }
    }

    pub fn poll(c: *Client) ?Incoming {
        c.release();
        var one: [1]Posted = undefined;
        while ((c.queue.get(c.io, &one, 0) catch 0) == 1) {
            c.giveBack(one[0]);
            if (c.take(one[0])) |incoming| return incoming;
        }
        return null;
    }

    fn take(c: *Client, posted: Posted) ?Incoming {
        switch (posted) {
            .event => |e| {
                if (!c.inFlight(e.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.held = posted;
                if (e.data) |data| if (wire.decode(data)) |message| return .{ .message = .{
                    .key = e.key,
                    .status = e.status,
                    .bytes = data,
                    .message = message,
                    .event_id = e.event_id,
                    .retry_ms = e.retry_ms,
                } } else |err| if (data.len > 0) return .{ .refused = .{
                    .key = e.key,
                    .err = err,
                    .bytes = data,
                    .event_id = e.event_id,
                    .retry_ms = e.retry_ms,
                } };
                if (e.event_id == null and e.retry_ms == null) {
                    c.release();
                    return null;
                }
                return .{ .mark = .{ .key = e.key, .event_id = e.event_id, .retry_ms = e.retry_ms } };
            },
            .session => |s| {
                if (!c.inFlight(s.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.held = posted;
                return .{ .session = .{ .key = s.key, .id = s.id } };
            },
            .opened => |key| {
                if (!c.inFlight(key)) return null;
                c.held = posted;
                return .{ .opened = key };
            },
            .ended => |e| {
                if (!c.inFlight(e.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.settle(e.key);
                c.held = posted;
                return .{ .ended = .{ .key = e.key, .status = e.status, .how = e.how, .challenge = e.challenge, .bytes = e.bytes } };
            },
            .fetched => |f| {
                if (!c.inFlight(f.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.settle(f.key);
                c.held = posted;
                return .{ .fetched = .{ .key = f.key, .status = f.status, .body = f.body orelse "", .location = f.location, .media = f.media orelse "", .challenge = f.challenge } };
            },
        }
    }

    fn settle(c: *Client, key: u64) void {
        for (c.slots) |*s| if (s.state == .running and s.key == key) {
            s.future.await(c.io);
            s.state = .free;
            c.running -= 1;
        };
        c.startWaiting();
    }

    fn inFlight(c: *const Client, key: u64) bool {
        for (c.slots) |s| if (s.state == .running and s.key == key) return true;
        return false;
    }

    fn release(c: *Client) void {
        if (c.held) |held| {
            var rest = held;
            switch (rest) {
                .event => |*e| if (e.data) |d| {
                    c.budget.recycle(c.io, c.gpa, d);
                    e.data = null;
                },
                else => {},
            }
            rest.free(c.gpa);
        }
        c.held = null;
    }

    fn giveBack(c: *Client, posted: Posted) void {
        switch (posted) {
            .event => |e| if (e.data) |d| c.budget.give(c.io, d.len),
            else => {},
        }
    }

    fn put(c: *Client, posted: Posted) Io.Cancelable!void {
        c.queue.putOne(c.io, posted) catch |err| {
            c.giveBack(posted);
            posted.free(c.gpa);
            return switch (err) {
                error.Canceled => error.Canceled,
                error.Closed => unreachable,
            };
        };
        c.own.ring();
        if (c.options.bell) |b| b.ring();
    }

    fn exchange(c: *Client, key: u64, method: Method, body: ?[]u8, headers: []const std.http.Header) void {
        const ending = c.run(key, method, body, headers) catch |err| switch (err) {
            error.Canceled => return,
        };
        c.put(.{ .ended = .{ .key = key, .status = ending.status, .how = ending.how, .challenge = ending.challenge, .bytes = ending.bytes } }) catch {};
    }

    const Result = struct { status: u16 = 0, how: Ending, challenge: ?[]u8 = null, bytes: u32 = 0 };

    const identity_only = blk: {
        var accept: @FieldType(std.http.Client.Request, "accept_encoding") = @splat(false);
        accept[@backingInt(std.http.ContentEncoding.identity)] = true;
        break :blk accept;
    };

    fn run(c: *Client, key: u64, method: Method, body: ?[]u8, headers: []const std.http.Header) Io.Cancelable!Result {
        if (!http_headers.sendable(headers)) return .{ .how = .http_failure };
        defer _ = c.markUsed();
        var req = (try c.openSent(method, c.uri, .{
            .headers = .{ .content_type = if (body != null) .{ .override = "application/json" } else .default, .accept_encoding = .{ .override = "identity" } },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        }, body)) orelse return .{ .how = .broken };
        defer endRequest(&req);
        var response = req.receiveHead(&.{}) catch |err| {
            const read_err = if (req.connection) |conn| conn.stream_reader.err else null;
            if (headEndsAsCancel(err, read_err)) return error.Canceled;
            return .{ .how = .broken };
        };
        const status: u16 = @backingInt(response.head.status);
        var challenge: std.ArrayList(u8) = .empty;
        defer challenge.deinit(c.gpa);
        var it = response.head.iterateHeaders();
        var session_seen = false;
        while (it.next()) |h| {
            if (!session_seen and std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                session_seen = true;
                const id = c.gpa.dupe(u8, h.value) catch return .{ .status = status, .how = .broken };
                try c.put(.{ .session = .{ .key = key, .id = id } });
            } else if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) {
                if (challenge.items.len > 0) challenge.appendSlice(c.gpa, ", ") catch return .{ .status = status, .how = .broken };
                challenge.appendSlice(c.gpa, h.value) catch return .{ .status = status, .how = .broken };
            }
        }
        if (status == 401 or (status == 403 and challenge.items.len > 0))
            return .{ .status = status, .how = .rejected, .challenge = challenge.toOwnedSlice(c.gpa) catch return .{ .status = status, .how = .broken } };
        if (status == 202) return .{ .status = status, .how = .accepted };
        const content_type = response.head.content_type orelse "";
        var transfer: [64]u8 = undefined;
        const reader = response.reader(&transfer);
        if (std.ascii.startsWithIgnoreCase(content_type, "text/event-stream")) {
            if (status / 100 == 2) try c.put(.{ .opened = key });
            return c.readEvents(key, status, reader, req.connection);
        }
        if (!isJson(content_type)) return .{ .status = status, .how = .http_failure };
        var read: Read = .{};
        var answer: std.ArrayList(u8) = .empty;
        defer {
            c.budget.drop(c.io, &read);
            answer.deinit(c.gpa);
        }
        c.readBody(reader, &read, &answer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.TooLong => return .{ .status = status, .how = .too_large },
            error.ReadFailed => if (req.connection != null and connectionCanceled(req.connection.?))
                return error.Canceled
            else
                return .{ .status = status, .how = .broken },
            error.OutOfMemory => return .{ .status = status, .how = .broken },
        };
        if (wire.decode(answer.items)) |message| {
            if (status / 100 != 2 and message == .response and message.response.body == .result)
                return .{ .status = status, .how = .http_failure };
            const len = answer.items.len;
            try c.budget.post(c.io, &read, len);
            const bytes = answer.toOwnedSlice(c.gpa) catch {
                c.budget.give(c.io, len);
                return .{ .status = status, .how = .broken };
            };
            try c.put(.{ .event = .{ .key = key, .status = status, .data = bytes, .event_id = null, .retry_ms = null } });
            return .{ .status = status, .how = .complete };
        } else |_| {
            if (status / 100 != 2) return .{ .status = status, .how = .http_failure };
            return .{ .status = status, .how = .unreadable, .bytes = @intCast(@min(answer.items.len, std.math.maxInt(u32))) };
        }
    }

    fn openSent(c: *Client, method: Method, uri: std.Uri, options: std.http.Client.RequestOptions, body: ?[]u8) Io.Cancelable!?std.http.Client.Request {
        if (c.options.prepare_tls) |prepare| {
            prepare(&c.http, uri) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                c.setRootsError(err);
                return null;
            };
            c.setRootsError(null);
        }
        var fresh = false;
        while (true) {
            var with = options;
            with.connection = try c.takeKept(uri, fresh);
            var req = c.options.proxy.request(&c.http, switch (method) {
                .post => .POST,
                .get => .GET,
                .delete => .DELETE,
            }, uri, with) catch |err| {
                if (with.connection) |kept| c.http.connection_pool.release(kept, c.io);
                if (err == error.Canceled) return error.Canceled;
                return null;
            };
            req.accept_encoding = identity_only;
            const sending = if (body) |b| send: {
                req.transfer_encoding = .{ .content_length = b.len };
                break :send req.sendBodyComplete(b);
            } else req.sendBodiless();
            sending catch {
                const canceled = connectionCanceled(req.connection.?);
                req.connection.?.closing = true;
                req.deinit();
                if (canceled) return error.Canceled;
                if (fresh) return null;
                fresh = true;
                continue;
            };
            return req;
        }
    }

    fn takeKept(c: *Client, uri: std.Uri, fresh: bool) Io.Cancelable!?*std.http.Client.Connection {
        var host: [Io.net.HostName.max_len]u8 = undefined;
        const criteria = criteriaOf(uri, &host) orelse return null;
        const stale = fresh or c.markUsed() > c.options.max_idle_ms;
        const pool = &c.http.connection_pool;
        while (try pool.findConnection(c.io, criteria)) |kept| {
            if (!stale and !closedByServer(kept)) return kept;
            kept.closing = true;
            pool.release(kept, c.io);
        }
        return null;
    }

    pub fn rootsError(c: *Client) ?anyerror {
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        return c.roots_error;
    }

    fn setRootsError(c: *Client, err: ?anyerror) void {
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        c.roots_error = err;
    }

    fn markUsed(c: *Client) i64 {
        const at = now(c.io);
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        const idle = at - c.last_used_ms;
        c.last_used_ms = at;
        return idle;
    }

    fn readBody(c: *Client, reader: *Io.Reader, read: *Read, body: *std.ArrayList(u8)) (Io.Cancelable || error{ TooLong, ReadFailed, OutOfMemory })!void {
        var adopted = false;
        while (true) {
            if (body.items.len == c.options.max_message) {
                _ = reader.peekByte() catch |err| switch (err) {
                    error.EndOfStream => return,
                    error.ReadFailed => return error.ReadFailed,
                };
                return error.TooLong;
            }
            const step = @min(c.budget.allowance, c.options.max_message - body.items.len);
            try c.budget.grow(c.io, read, body.items.len + step);
            if (read.large and !adopted) {
                c.budget.adopt(c.io, c.gpa, body);
                adopted = true;
            }
            try body.ensureUnusedCapacity(c.gpa, step);
            const n = reader.readSliceShort(body.unusedCapacitySlice()[0..step]) catch return error.ReadFailed;
            body.items.len += n;
            if (n < step) return;
        }
    }

    fn fetchTask(c: *Client, key: u64, method: Method, uri: std.Uri, body: ?[]u8, content_type: []const u8, headers: []const std.http.Header) void {
        const got = c.fetchRun(key, method, uri, body, content_type, headers) catch |err| switch (err) {
            error.Canceled => return,
        };
        c.put(.{ .fetched = got }) catch {};
    }

    fn fetchRun(c: *Client, key: u64, method: Method, uri: std.Uri, body: ?[]u8, content_type: []const u8, headers: []const std.http.Header) Io.Cancelable!@FieldType(Posted, "fetched") {
        const none: @FieldType(Posted, "fetched") = .{ .key = key };
        if (!http_headers.sendable(headers)) return none;
        defer _ = c.markUsed();
        var req = (try c.openSent(method, uri, .{
            .headers = .{ .content_type = if (body != null) .{ .override = content_type } else .default, .accept_encoding = .{ .override = "identity" } },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        }, body)) orelse return none;
        defer endRequest(&req);
        var response = req.receiveHead(&.{}) catch |err| {
            const read_err = if (req.connection) |conn| conn.stream_reader.err else null;
            if (headEndsAsCancel(err, read_err)) return error.Canceled;
            return none;
        };
        var got: @FieldType(Posted, "fetched") = .{ .key = key, .status = @backingInt(response.head.status) };
        errdefer (Posted{ .fetched = got }).free(c.gpa);
        var challenge: std.ArrayList(u8) = .empty;
        defer challenge.deinit(c.gpa);
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (got.location == null and std.ascii.eqlIgnoreCase(h.name, "location")) {
                got.location = c.gpa.dupe(u8, h.value) catch null;
            } else if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) {
                if (challenge.items.len > 0) challenge.appendSlice(c.gpa, ", ") catch {};
                challenge.appendSlice(c.gpa, h.value) catch {};
            }
        }
        if (challenge.items.len > 0) got.challenge = challenge.toOwnedSlice(c.gpa) catch null;
        if (response.head.content_type) |media| got.media = c.gpa.dupe(u8, media) catch null;
        var transfer: [64]u8 = undefined;
        got.body = response.reader(&transfer).allocRemaining(c.gpa, .limited(1 << 20)) catch |err| {
            if (err == error.ReadFailed and req.connection != null and connectionCanceled(req.connection.?)) return error.Canceled;
            return got;
        };
        return got;
    }

    const Counter = struct {
        c: *Client,
        read: *Read,
        data: *std.ArrayList(u8),
        adopted: bool = false,

        pub fn grow(n: *Counter, held: usize) Io.Cancelable!void {
            if (held <= n.read.held) return;
            const step = n.c.budget.allowance;
            try n.c.budget.grow(n.c.io, n.read, @min(@divCeil(held, step) * step, n.c.options.max_message));
            if (n.read.large and !n.adopted) {
                n.c.budget.adopt(n.c.io, n.c.gpa, n.data);
                n.adopted = true;
            }
        }
    };

    fn readEvents(c: *Client, key: u64, status: u16, reader: *Io.Reader, connection: ?*std.http.Client.Connection) Io.Cancelable!Result {
        var parser: sse.Parser = .{};
        defer parser.deinit(c.gpa);
        var data: std.ArrayList(u8) = .empty;
        var read: Read = .{};
        var counter: Counter = .{ .c = c, .read = &read, .data = &data };
        defer {
            c.budget.drop(c.io, &read);
            data.deinit(c.gpa);
        }
        var stream: lines.SseLines = .{};
        while (true) {
            const mark = data.items.len;
            const got = stream.read(reader, c.gpa, &data, c.options.max_message, &counter) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ReadFailed => if (connection != null and connectionCanceled(connection.?))
                    return error.Canceled
                else
                    return .{ .status = status, .how = .broken },
                error.OutOfMemory => return .{ .status = status, .how = .broken },
            };
            if (got.too_long) return .{ .status = status, .how = .too_large };
            const event = parser.line(c.gpa, &data, mark) catch return .{ .status = status, .how = .broken };
            if (event) |e| {
                const event_id: ?[]u8 = if (e.id) |i| c.gpa.dupe(u8, i) catch return .{ .status = status, .how = .broken } else null;
                var posted: ?[]u8 = null;
                if (e.data != null and data.items.len > 0) {
                    const len = data.items.len;
                    c.budget.post(c.io, &read, len) catch |err| {
                        if (event_id) |i| c.gpa.free(i);
                        return err;
                    };
                    counter.adopted = false;
                    posted = data.toOwnedSlice(c.gpa) catch {
                        c.budget.give(c.io, len);
                        if (event_id) |i| c.gpa.free(i);
                        return .{ .status = status, .how = .broken };
                    };
                } else data.clearRetainingCapacity();
                if (posted != null or event_id != null or e.retry_ms != null)
                    try c.put(.{ .event = .{ .key = key, .status = status, .data = posted, .event_id = event_id, .retry_ms = e.retry_ms } });
            }
            if (read.large and data.items.len == 0) {
                c.budget.drop(c.io, &read);
                data.clearAndFree(c.gpa);
                counter.adopted = false;
            }
            if (got.at_end) return .{ .status = status, .how = .complete };
        }
    }
};

fn endRequest(req: *std.http.Client.Request) void {
    if (req.method.requestHasBody() and req.reader.state == .received_head) {
        if (req.connection) |connection| connection.closing = true;
    }
    req.deinit();
}

fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

fn closedByServer(kept: *std.http.Client.Connection) bool {
    if (kept.reader().bufferedLen() > 0 or kept.stream_reader.interface.bufferedLen() > 0) return true;
    var ready = [_]std.posix.pollfd{.{ .fd = kept.stream_reader.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&ready, 0) catch return true) > 0;
}

fn parseUrl(url: []const u8) error{InvalidUrl}!std.Uri {
    if (elicitation_url.hasSpaceOrControl(url)) return error.InvalidUrl;
    var uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (elicitation_url.bracketedAuthorityIsBad(url) or elicitation_url.authorityPortIsBad(url)) uri.host = null;
    return uri;
}

pub const ipv6_loopback: Io.net.HostName = .{ .bytes = "::1" };

pub fn isIpv6Loopback(uri: std.Uri) bool {
    if (!std.mem.eql(u8, uri.scheme, "http")) return false;
    if (uri.user != null or uri.password != null) return false;
    const written = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return std.mem.eql(u8, written, "[::1]");
}

fn criteriaOf(uri: std.Uri, buffer: *[Io.net.HostName.max_len]u8) ?std.http.Client.ConnectionPool.Criteria {
    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return null;
    const host = if (isIpv6Loopback(uri)) ipv6_loopback else Io.net.HostName.fromUri(uri, buffer) catch return null;
    return .{
        .host = host,
        .port = uri.port orelse switch (protocol) {
            .plain => 80,
            .tls => 443,
        },
        .protocol = protocol,
    };
}

pub fn isJson(media: []const u8) bool {
    const end = std.mem.findScalar(u8, media, ';') orelse media.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, media[0..end], " \t"), "application/json");
}

fn headEndsAsCancel(err: anyerror, read_err: ?Io.net.Stream.Reader.Error) bool {
    if (err != error.ReadFailed) return err == error.Canceled;
    const seen = read_err orelse return false;
    return seen == error.Canceled;
}
fn connectionCanceled(connection: *const std.http.Client.Connection) bool {
    if (connection.stream_reader.err) |err| if (err == error.Canceled) return true;
    if (connection.stream_writer.err) |err| if (err == error.Canceled) return true;
    return false;
}
const testing = std.testing;
const test_wait_seconds = 5;
const test_wait_ms = test_wait_seconds * std.time.ms_per_s;
const idle_server_wait_ms = 30_000;

const drop_poll_step_ms = 20;

fn waitFor(event: *std.Io.Event) !void {
    event.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(test_wait_seconds), .clock = .awake } }) catch return error.TestSignalNeverCame;
}

const Peak = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(p: *Peak) std.mem.Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grew(p: *Peak, old: usize, new: usize) void {
        if (new >= old) {
            const total = p.live.fetchAdd(new - old, .monotonic) + new - old;
            _ = p.peak.fetchMax(total, .monotonic);
        } else _ = p.live.fetchSub(old - new, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawAlloc(len, a, ra) orelse return null;
        p.grew(0, len);
        return out;
    }

    fn resize(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        if (!p.child.rawResize(memory, a, new_len, ra)) return false;
        p.grew(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawRemap(memory, a, new_len, ra) orelse return null;
        p.grew(memory.len, new_len);
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        p.child.rawFree(memory, a, ra);
        p.grew(memory.len, 0);
    }
};

const Drop = enum { keep, reset, close };

fn readRequest(r: *Io.Reader) !void {
    const name = "content-length:";
    var length: usize = 0;
    while (true) {
        const line = try r.takeDelimiterInclusive('\n');
        if (line.len <= 2) break;
        if (std.ascii.startsWithIgnoreCase(line, name)) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \r\n"), 10);
    }
    try r.discardAll(length);
}

fn answerKept(stream: Io.net.Stream, drop: Drop, requests: *std.atomic.Value(u32), dropped: *std.Io.Event, answered: *std.Io.Event) !void {
    var closed = false;
    defer if (!closed) stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    const answer = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
    while (true) {
        readRequest(&r.interface) catch return Io.sleep(testing.io, .fromMilliseconds(idle_server_wait_ms), .awake);
        _ = requests.fetchAdd(1, .monotonic);
        try w.interface.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\n\r\n", .{answer.len});
        try w.interface.writeAll(answer);
        try w.interface.flush();
        switch (drop) {
            .keep => {},
            .close => {
                closed = true;
                stream.close(testing.io);
                dropped.set(testing.io);
                return;
            },
            .reset => {
                answered.wait(testing.io) catch {};
                try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&std.posix.linger{ .onoff = 1, .linger = 0 }));
                closed = true;
                stream.close(testing.io);
                dropped.set(testing.io);
                return;
            },
        }
    }
}

fn serveKept(server: *Io.net.Server, drop: Drop, connections: *std.atomic.Value(u32), requests: *std.atomic.Value(u32), dropped: *std.Io.Event, answered: *std.Io.Event) !void {
    var answering: [4]?Io.Future(@typeInfo(@TypeOf(answerKept)).@"fn".return_type.?) = @splat(null);
    defer for (&answering) |*a| if (a.*) |*f| f.cancel(testing.io) catch {};
    for (&answering) |*a| {
        const stream = try server.accept(testing.io);
        _ = connections.fetchAdd(1, .monotonic);
        a.* = try testing.io.concurrent(answerKept, .{ stream, drop, requests, dropped, answered });
    }
    try Io.sleep(testing.io, .fromMilliseconds(idle_server_wait_ms), .awake);
}

const Kept = struct {
    server: Io.net.Server,
    connections: std.atomic.Value(u32) = .init(0),
    requests: std.atomic.Value(u32) = .init(0),
    dropped: std.Io.Event = .unset,
    answered: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveKept)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(k: *Kept, drop: Drop) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        try k.serve(try address.listen(testing.io, .{ .reuse_address = true }), drop);
    }

    fn serve(k: *Kept, server: Io.net.Server, drop: Drop) !void {
        k.* = .{ .server = server };
        k.url = try std.mem.print(&k.url_buffer, "http://{f}/mcp", .{k.server.socket.address});
        k.serving = try testing.io.concurrent(serveKept, .{ &k.server, drop, &k.connections, &k.requests, &k.dropped, &k.answered });
    }

    fn answerRead(k: *Kept) void {
        k.answered.set(testing.io);
    }

    fn waitForDrop(k: *Kept, c: *Client) !void {
        try waitFor(&k.dropped);
        k.dropped.reset();
        k.answered.reset();
        const node = c.http.connection_pool.free.last orelse return error.TestConnectionNotKept;
        const connection: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
        var fds = [_]std.posix.pollfd{.{
            .fd = connection.stream_reader.stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        var waited_ms: u32 = 0;
        while (waited_ms < test_wait_ms) : (waited_ms += drop_poll_step_ms) {
            if (try std.posix.poll(&fds, drop_poll_step_ms) > 0) return;
        }
        return error.TestConnectionNotDropped;
    }

    fn stop(k: *Kept) void {
        if (k.serving) |*f| f.cancel(testing.io) catch {};
        k.server.deinit(testing.io);
    }
};

fn serveSilent(server: *Io.net.Server, reading: *std.Io.Event, released: *std.Io.Event) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    readRequest(&r.interface) catch return;
    reading.set(testing.io);
    released.wait(testing.io) catch {};
}

const Silent = struct {
    server: Io.net.Server,
    reading: std.Io.Event = .unset,
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveSilent)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(s: *Silent) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        s.* = .{ .server = try address.listen(testing.io, .{ .reuse_address = true }) };
        s.url = try std.mem.print(&s.url_buffer, "http://{f}/mcp", .{s.server.socket.address});
        s.serving = try testing.io.concurrent(serveSilent, .{ &s.server, &s.reading, &s.released });
    }

    fn stop(s: *Silent) void {
        s.released.set(testing.io);
        if (s.serving) |*f| f.cancel(testing.io) catch {};
        s.server.deinit(testing.io);
    }
};

const PartialBody = struct {
    server: Io.net.Server,
    answered: std.Io.Event = .unset,
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(servePartialBody)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(b: *PartialBody, head: []const u8) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        b.* = .{ .server = try address.listen(testing.io, .{ .reuse_address = true }) };
        b.url = try std.mem.print(&b.url_buffer, "http://{f}/mcp", .{b.server.socket.address});
        b.serving = try testing.io.concurrent(servePartialBody, .{ &b.server, head, &b.answered, &b.released });
    }

    fn stop(b: *PartialBody) void {
        b.released.set(testing.io);
        if (b.serving) |*f| f.cancel(testing.io) catch {};
        b.server.deinit(testing.io);
    }
};

fn servePartialBody(server: *Io.net.Server, head: []const u8, answered: *std.Io.Event, released: *std.Io.Event) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    readRequest(&r.interface) catch return;
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.writeAll(head);
    try w.interface.flush();
    answered.set(testing.io);
    released.wait(testing.io) catch {};
}
