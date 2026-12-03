const std = @import("std");
const browser_callback = @import("../auth/browser_callback.zig");

const Allocator = std.mem.Allocator;

var never_canceled: std.atomic.Value(bool) = .init(false);

pub const Listener = struct {
    server: std.Io.net.Server,
    port: u16,
    localhost: bool = false,
    state: struct {
        mutex: std.Io.Mutex = .init,
        buf: [64]u8 = undefined,
        len: usize = 0,
    } = .{},

    pub fn open(io: std.Io, port: ?u16) !Listener {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port orelse 0);
        var server = try address.listen(io, .{ .reuse_address = port != null });
        return .{ .port = server.socket.address.getPort(), .server = server };
    }

    pub fn close(l: *Listener, io: std.Io) void {
        l.server.deinit(io);
    }

    pub fn redirectUri(l: *const Listener, buffer: *[64]u8) []const u8 {
        const origin = l.prefix();
        const path = "/callback";
        comptime std.debug.assert("http://127.0.0.1:".len + std.fmt.count("{d}", .{std.math.maxInt(@TypeOf(l.port))}) + path.len <= buffer.len);
        @memcpy(buffer[0..origin.len], origin);
        const port_end = origin.len + std.fmt.printInt(buffer[origin.len..], l.port, 10, .lower, .{});
        buffer[port_end..][0..path.len].* = path.*;
        return buffer[0 .. port_end + path.len];
    }

    fn prefix(l: *const Listener) []const u8 {
        return if (l.localhost) "http://localhost:" else "http://127.0.0.1:";
    }

    pub fn expect(l: *Listener, io: std.Io, authorize: []const u8) void {
        const query_at = std.mem.findScalar(u8, authorize, '?') orelse return;
        const state = param(authorize[query_at + 1 ..], "state") orelse return;
        if (state.len > l.state.buf.len) return;
        l.state.mutex.lockUncancelable(io);
        defer l.state.mutex.unlock(io);
        @memcpy(l.state.buf[0..state.len], state);
        l.state.len = state.len;
    }

    fn isOwn(l: *Listener, io: std.Io, fields: []const u8) bool {
        const state = param(fields, "state") orelse return false;
        l.state.mutex.lockUncancelable(io);
        defer l.state.mutex.unlock(io);
        return l.state.len != 0 and std.mem.eql(u8, state, l.state.buf[0..l.state.len]);
    }

    pub fn accept(l: *Listener, io: std.Io, alloc: Allocator) ![]u8 {
        var waiting: Waiting = .{ .listener = l, .io = io };
        while (true) {
            try io.checkCancel();
            const taken = try browser_callback.await(Return, takeReturn, alloc, &l.server, &waiting, &never_canceled, null);
            var got = taken orelse continue;
            defer got.deinit();
            got.respond(if (got.callback.refused) .failed else .ok) catch {};
            return got.callback.url;
        }
    }
};

const Waiting = struct { listener: *Listener, io: std.Io };

const Return = struct { url: []u8, refused: bool };

fn takeReturn(context: ?*anyopaque, alloc: Allocator, target: []const u8) browser_callback.ParseResult(Return) {
    const w: *Waiting = @ptrCast(@alignCast(context.?));
    const query_at = std.mem.findScalar(u8, target, '?') orelse return .unrelated;
    const query = target[query_at + 1 ..];
    if (!std.mem.eql(u8, target[0..query_at], "/callback") or !w.listener.isOwn(w.io, query)) return .unrelated;
    const url = alloc.print("{s}{d}{s}", .{ w.listener.prefix(), w.listener.port, target }) catch |err| return .{ .failed = err };
    return .{ .accepted = .{ .url = url, .refused = hasParam(query, "error") } };
}

fn param(query: []const u8, name: []const u8) ?[]const u8 {
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |p| {
        const eq = std.mem.findScalar(u8, p, '=') orelse p.len;
        if (std.mem.eql(u8, p[0..eq], name)) return if (eq < p.len) p[eq + 1 ..] else "";
    }
    return null;
}

fn hasParam(query: []const u8, name: []const u8) bool {
    return param(query, name) != null;
}

const testing = std.testing;

fn connect(port: u16) !std.Io.net.Stream {
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    return address.connect(testing.io, .{ .mode = .stream });
}

fn readReply(stream: std.Io.net.Stream, out: []u8) []const u8 {
    if (out.len == 0) return out[0..0];
    var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&fds, 5000) catch 0) == 0) return out[0..0];
    var in: [512]u8 = undefined;
    var reader = stream.reader(testing.io, &in);
    const got = reader.interface.readSliceShort(out) catch 0;
    return out[0..got];
}

fn get(port: u16, target: []const u8, out: []u8) ![]const u8 {
    const stream = try connect(port);
    defer stream.close(testing.io);
    var request: [512]u8 = undefined;
    var writer = stream.writer(testing.io, &request);
    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{target});
    try writer.interface.flush();
    return readReply(stream, out);
}

const authorize_s1 = "https://as.example/authorize?response_type=code&client_id=c&state=s1&code_challenge=x";

test "the return of this sign-in is the callback address; other requests and returns get a 404 and the wait goes on" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    try testing.expect(listener.port != 0);
    var buffer: [64]u8 = undefined;
    const uri = listener.redirectUri(&buffer);
    try testing.expect(std.mem.startsWith(u8, uri, "http://127.0.0.1:"));
    try testing.expect(std.mem.endsWith(u8, uri, "/callback"));
    listener.expect(testing.io, authorize_s1);

    const Browser = struct {
        replies: [4][16384]u8 = undefined,
        reply: [4][]const u8 = .{ "", "", "", "" },
        fn run(b: *@This(), port: u16) void {
            const targets = [_][]const u8{ "/favicon.ico", "/callback?code=c0&state=s2", "/callback?code=c0", "/callback?code=c1&state=s1" };
            for (targets, 0..) |target, i| b.reply[i] = get(port, target, &b.replies[i]) catch "";
        }
    };
    var browser: Browser = .{};
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    defer testing.allocator.free(url);
    const want = try testing.allocator.print("http://127.0.0.1:{d}/callback?code=c1&state=s1", .{listener.port});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, url);
    for (browser.reply[0..3]) |reply| try testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 404"));
    try testing.expect(std.mem.startsWith(u8, browser.reply[3], "HTTP/1.1 200 OK"));
    try testing.expect(std.mem.find(u8, browser.reply[3], "Authorization complete") != null);
}

test "a return before the sign-in's state is known is a 404" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    const Browser = struct {
        listener: *Listener,
        early: [4096]u8 = undefined,
        early_reply: []const u8 = "",
        page: [4096]u8 = undefined,
        page_reply: []const u8 = "",
        fn run(b: *@This()) void {
            b.early_reply = get(b.listener.port, "/callback?code=c1&state=s1", &b.early) catch "";
            b.listener.expect(testing.io, authorize_s1);
            b.page_reply = get(b.listener.port, "/callback?code=c1&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{ .listener = &listener };
    const thread = try std.Thread.spawn(.{}, Browser.run, .{&browser});
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    testing.allocator.free(url);
    try testing.expect(std.mem.startsWith(u8, browser.early_reply, "HTTP/1.1 404"));
    try testing.expect(std.mem.startsWith(u8, browser.page_reply, "HTTP/1.1 200 OK"));
}

test "a silent connection, like a browser's spare one, doesn't hold up the return" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    listener.expect(testing.io, authorize_s1);
    const Browser = struct {
        page: [4096]u8 = undefined,
        reply: []const u8 = "",
        fn spare(port: u16) void {
            const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return;
            const stream = address.connect(testing.io, .{ .mode = .stream }) catch return;
            defer stream.close(testing.io);
            std.Io.sleep(testing.io, .fromMilliseconds(2000), .awake) catch {};
        }
        fn run(b: *@This(), port: u16) void {
            std.Io.sleep(testing.io, .fromMilliseconds(100), .awake) catch {};
            b.reply = get(port, "/callback?code=c1&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{};
    const started_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    const spare = try std.Thread.spawn(.{}, Browser.spare, .{listener.port});
    defer spare.join();
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    const took_ms = std.Io.Clock.awake.now(testing.io).toMilliseconds() - started_ms;
    thread.join();
    testing.allocator.free(url);
    try testing.expect(std.mem.startsWith(u8, browser.reply, "HTTP/1.1 200 OK"));
    try testing.expect(took_ms < 1000);
}

test "a localhost listener, as for Slack's app, says localhost in the redirect and in the address it hands on" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    listener.localhost = true;
    var buffer: [64]u8 = undefined;
    const redirect = try testing.allocator.print("http://localhost:{d}/callback", .{listener.port});
    defer testing.allocator.free(redirect);
    try testing.expectEqualStrings(redirect, listener.redirectUri(&buffer));
    listener.expect(testing.io, authorize_s1);
    const Browser = struct {
        page: [4096]u8 = undefined,
        reply: []const u8 = "",
        fn run(b: *@This(), port: u16) void {
            b.reply = get(port, "/callback?code=c1&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{};
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    defer testing.allocator.free(url);
    const want = try testing.allocator.print("http://localhost:{d}/callback?code=c1&state=s1", .{listener.port});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, url);
    try testing.expect(std.mem.startsWith(u8, browser.reply, "HTTP/1.1 200 OK"));
}

test "a refused sign-in comes back to the failure page; someone else's refusal is a 404" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    listener.expect(testing.io, authorize_s1);
    const Browser = struct {
        stray: [4096]u8 = undefined,
        stray_reply: []const u8 = "",
        page: [16384]u8 = undefined,
        reply: []const u8 = "",
        fn run(b: *@This(), port: u16) void {
            b.stray_reply = get(port, "/callback?error=access_denied&state=s2", &b.stray) catch "";
            b.reply = get(port, "/callback?error=access_denied&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{};
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    testing.allocator.free(url);
    try testing.expect(std.mem.startsWith(u8, browser.stray_reply, "HTTP/1.1 404"));
    try testing.expect(std.mem.startsWith(u8, browser.reply, "HTTP/1.1 400"));
    try testing.expect(std.mem.find(u8, browser.reply, "Authorization failed") != null);
}

test "the redirect URI spells out every port in full" {
    var buffer: [64]u8 = undefined;
    for ([_]struct { u16, []const u8 }{
        .{ 1, "http://127.0.0.1:1/callback" },
        .{ 8080, "http://127.0.0.1:8080/callback" },
        .{ 65535, "http://127.0.0.1:65535/callback" },
    }) |case| {
        const listener: Listener = .{ .server = undefined, .port = case[0] };
        try testing.expectEqualStrings(case[1], listener.redirectUri(&buffer));
    }
    const slack_app: Listener = .{ .server = undefined, .port = 65535, .localhost = true };
    try testing.expectEqualStrings("http://localhost:65535/callback", slack_app.redirectUri(&buffer));
}
