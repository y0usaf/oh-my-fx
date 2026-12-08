const std = @import("std");
const fmt_rt = @import("fmt_rt.zig");
const url_authority = @import("url_authority.zig");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");
const tls_roots = @import("tls_roots.zig");
const net_connect = @import("net_connect.zig");
const poll_once = @import("poll_once.zig");
const ipv6_loopback = @import("ipv6_loopback.zig");
const close_latch = @import("close_latch.zig");

const HostName = std.Io.net.HostName;
const Protocol = std.http.Client.Protocol;
const Connection = std.http.Client.Connection;

pub const max_proxy_url_bytes = 2048;
pub const max_no_proxy_bytes = 4096;

pub const Route = struct {
    proxy: std.http.Client.Proxy = undefined,
    host_buf: [HostName.max_len]u8 = undefined,
    authorization_buf: [std.http.Client.basic_authorization.max_value_len]u8 = undefined,
    set: bool = false,
};

pub const Settings = struct {
    http: Route = .{},
    https: Route = .{},
    no_proxy_buf: [max_no_proxy_bytes]u8 = undefined,
    no_proxy_len: usize = 0,
    loaded: bool = false,
};

pub const Lookup = *const fn (name: []const u8) ?[]const u8;

const http_names = [_][]const u8{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" };
const https_names = [_][]const u8{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };
const no_proxy_names = [_][]const u8{ "no_proxy", "NO_PROXY" };

const trace_scope = "proxy";

const Found = struct { name: []const u8, value: []const u8 };

fn firstSet(lookup: Lookup, names: []const []const u8) ?Found {
    for (names) |name| {
        const raw = lookup(name) orelse continue;
        const value = std.mem.trim(u8, raw, " \t");
        if (value.len == 0) continue;
        return .{ .name = name, .value = value };
    }
    return null;
}

const Parsed = union(enum) {
    ok,
    unsupported_scheme: []const u8,
    invalid,
};

fn parseInto(route: *Route, value: []const u8) Parsed {
    if (value.len > max_proxy_url_bytes) return .invalid;
    var url_buf: [max_proxy_url_bytes]u8 = undefined;
    const url = if (std.mem.find(u8, value, "://") != null)
        value
    else
        fmt_rt.bufPrint(&url_buf, "http://{s}", .{value}) catch return .invalid;
    if (url_authority.bracketedAuthorityIsBad(url)) return .invalid;
    const uri = std.Uri.parse(url) catch return .invalid;
    const protocol = Protocol.fromUri(uri) orelse return .{ .unsupported_scheme = uri.scheme };
    if (url_authority.authorityPortIsBad(url)) return .invalid;
    if (protocol == .tls) return .{ .unsupported_scheme = uri.scheme };
    var host_tmp: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &host_tmp) catch return .invalid;
    @memcpy(route.host_buf[0..host.bytes.len], host.bytes);
    const authorization: ?[]const u8 = if (uri.user != null or uri.password != null)
        basicAuthorization(uri, &route.authorization_buf) orelse return .invalid
    else
        null;
    route.proxy = .{
        .protocol = protocol,
        .host = .{ .bytes = route.host_buf[0..host.bytes.len] },
        .authorization = authorization,
        .port = uri.port orelse defaultPort(protocol),
        .supports_connect = false,
    };
    return .ok;
}

const basic = std.http.Client.basic_authorization;

fn basicAuthorization(uri: std.Uri, out: *[basic.max_value_len]u8) ?[]const u8 {
    var user_buf: [basic.max_user_len]u8 = undefined;
    var password_buf: [basic.max_password_len]u8 = undefined;
    const user = (uri.user orelse std.Uri.Component.empty).toRaw(&user_buf) catch return null;
    const password = (uri.password orelse std.Uri.Component.empty).toRaw(&password_buf) catch return null;
    if (user.len > basic.max_user_len or password.len > basic.max_password_len) return null;
    var pair_buf: [basic.max_user_len + 1 + basic.max_password_len]u8 = undefined;
    const pair = fmt_rt.bufPrint(&pair_buf, "{s}:{s}", .{ user, password }) catch return null;
    return std.mem.print(out, "Basic {b64}", .{pair}) catch null;
}

fn defaultPort(protocol: Protocol) u16 {
    return switch (protocol) {
        .plain => 80,
        .tls => 443,
    };
}

fn loadRoute(route: *Route, lookup: Lookup, names: []const []const u8) void {
    route.set = false;
    const found = firstSet(lookup, names) orelse return;
    switch (parseInto(route, found.value)) {
        .ok => route.set = true,
        .unsupported_scheme => |scheme| debug_trace.logf(trace_scope, "event=proxy_ignored variable={s} reason=unsupported_scheme scheme={s}", .{ found.name, scheme }),
        .invalid => debug_trace.logf(trace_scope, "event=proxy_ignored variable={s} reason=invalid_url", .{found.name}),
    }
}

fn wholeEntriesLen(list: []const u8, limit: usize) usize {
    if (list.len <= limit) return list.len;
    return std.mem.findScalarLast(u8, list[0 .. limit + 1], ',') orelse 0;
}

pub fn loadFrom(target: *Settings, lookup: Lookup) void {
    loadRoute(&target.http, lookup, &http_names);
    loadRoute(&target.https, lookup, &https_names);
    target.no_proxy_len = 0;
    if (firstSet(lookup, &no_proxy_names)) |found| {
        const kept = wholeEntriesLen(found.value, target.no_proxy_buf.len);
        @memcpy(target.no_proxy_buf[0..kept], found.value[0..kept]);
        target.no_proxy_len = kept;
        if (kept < found.value.len) {
            debug_trace.logf(trace_scope, "event=no_proxy_truncated variable={s} kept_bytes={d}", .{ found.name, kept });
        }
    }
    target.loaded = true;
}

pub fn ignoredProxyNote(alloc: std.mem.Allocator, lookup: Lookup) std.mem.Allocator.Error!?[]u8 {
    var first: ?Found = null;
    var scheme: ?[]const u8 = null;
    for ([_][]const []const u8{ &https_names, &http_names }) |names| {
        const found = firstSet(lookup, names) orelse continue;
        if (first) |seen| if (std.mem.eql(u8, seen.name, found.name)) continue;
        var route: Route = .{};
        switch (parseInto(&route, found.value)) {
            .ok => continue,
            .unsupported_scheme => |s| scheme = s,
            .invalid => scheme = null,
        }
        first = found;
        break;
    }
    const found = first orelse return null;
    if (scheme) |s| return try fmt_rt.allocPrint(
        alloc,
        "{s} names a {s} proxy, which fx does not support, so fx connects directly. Use an http:// proxy URL.",
        .{ found.name, s },
    );
    return try fmt_rt.allocPrint(
        alloc,
        "{s} is not a valid proxy URL, so fx connects directly.",
        .{found.name},
    );
}

var settings_lock: std.Io.Mutex = .init;
var settings: Settings = .{};

pub fn current() *Settings {
    const io = io_mod.getIo();
    settings_lock.lockUncancelable(io);
    defer settings_lock.unlock(io);
    if (!settings.loaded) loadFrom(&settings, io_mod.getenv);
    return &settings;
}

pub fn newClient(alloc: std.mem.Allocator) std.http.Client {
    const s = current();
    return .{
        .allocator = alloc,
        .io = io_mod.getIo(),
        .http_proxy = if (s.http.set) &s.http.proxy else null,
    };
}

pub const Proxies = struct {
    http: ?*std.http.Client.Proxy,
    https: ?*std.http.Client.Proxy = null,
};

pub fn proxies() Proxies {
    const s = current();
    return .{ .http = if (s.http.set) &s.http.proxy else null };
}

pub fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn ipv4Loopback(host: []const u8) bool {
    var parts = std.mem.splitScalar(u8, host, '.');
    const first = parts.next() orelse return false;
    if (!std.mem.eql(u8, first, "127")) return false;
    var count: usize = 1;
    while (parts.next()) |part| : (count += 1) {
        if (!allDigits(part)) return false;
        _ = std.fmt.parseInt(u8, part, 10) catch return false;
    }
    return count == 4;
}

pub fn isLoopback(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "::1") or
        ipv4Loopback(host);
}

pub fn bypasses(no_proxy: ?[]const u8, host_text: []const u8) bool {
    const host = std.mem.trim(u8, host_text, "[]");
    if (isLoopback(host)) return true;
    const list = no_proxy orelse return false;
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (std.mem.findAny(u8, entry, "/:") != null) continue;
        const domain = std.mem.trimStart(u8, entry, ".");
        if (domain.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, domain)) return true;
        if (host.len > domain.len and host[host.len - domain.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain)) return true;
    }
    return false;
}

fn noProxy(s: *const Settings) ?[]const u8 {
    if (s.no_proxy_len == 0) return null;
    return s.no_proxy_buf[0..s.no_proxy_len];
}

fn plainNeedsDirect(client: *const std.http.Client, host: []const u8) bool {
    return client.http_proxy != null and bypasses(noProxy(current()), host);
}

fn tunnelRoute(host: []const u8) ?*const Route {
    const s = current();
    if (!s.https.set or bypasses(noProxy(s), host)) return null;
    return &s.https;
}

fn connectPlainDirect(client: *std.http.Client, host: HostName, port: u16) std.http.Client.ConnectTcpError!*Connection {
    return client.connectTcp(host, port, .plain);
}

pub const TunnelError = error{
    ProxyAuthenticationRequired,
    ProxyConnectFailed,
};

pub const OpenError = std.http.Client.RequestError || TunnelError;
pub const ConnectError = std.http.Client.ConnectError || TunnelError;

pub fn connect(client: *std.http.Client, host: HostName, port: u16, protocol: Protocol) ConnectError!*Connection {
    close_latch.holdWhileClosing("connection");
    switch (protocol) {
        .plain => if (plainNeedsDirect(client, host.bytes)) return connectPlainDirect(client, host, port),
        .tls => if (tunnelRoute(host.bytes)) |route| return tunnel(client, route, host, port),
    }
    return client.connect(host, port, protocol);
}

pub fn open(
    client: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
) OpenError!std.http.Client.Request {
    close_latch.holdWhileClosing("request");
    if (options.connection != null) return ipv6_loopback.request(client, method, uri, options);
    const protocol = Protocol.fromUri(uri) orelse return ipv6_loopback.request(client, method, uri, options);
    var host_buf: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &host_buf) catch return ipv6_loopback.request(client, method, uri, options);
    const port = uri.port orelse defaultPort(protocol);
    const connection = switch (protocol) {
        .plain => if (plainNeedsDirect(client, host.bytes)) try connectPlainDirect(client, host, port) else null,
        .tls => if (tunnelRoute(host.bytes)) |route| try tunnel(client, route, host, port) else null,
    } orelse return ipv6_loopback.request(client, method, uri, options);
    var through = options;
    through.connection = connection;
    return client.request(method, uri, through) catch |err| {
        client.connection_pool.release(connection, client.io);
        return err;
    };
}

fn ensureRoots(client: *std.http.Client, host: HostName) std.http.Client.RequestError!void {
    const uri: std.Uri = .{ .scheme = "https", .host = .{ .raw = host.bytes } };
    tls_roots.prepareClient(client, uri) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.CertificateBundleLoadFailure, error.SslCertFileUnusable => error.CertificateBundleLoadFailure,
    };
}

const max_reply_head_bytes = 8192;

fn tunnel(client: *std.http.Client, route: *const Route, host: HostName, port: u16) ConnectError!*Connection {
    return tunnelWithin(client, route, host, port, connect_reply_timeout);
}

const connect_reply_timeout: std.Io.Duration = .fromSeconds(30);

fn tunnelWithin(client: *std.http.Client, route: *const Route, host: HostName, port: u16, reply_timeout: std.Io.Duration) ConnectError!*Connection {
    const io = client.io;
    if (try client.connection_pool.findConnection(io, .{ .host = host, .port = port, .protocol = .tls })) |pooled| return pooled;
    if (comptime !net_connect.tunnels_supported) {
        debug_trace.logf(trace_scope, "event=tunnel result=unsupported_platform", .{});
        return error.ProxyConnectFailed;
    }
    try ensureRoots(client, host);

    const proxy = &route.proxy;
    const stream = try proxy.host.connect(io, proxy.port, .{ .mode = .stream });
    var handed_off = false;
    defer if (!handed_off) stream.close(io);

    const status = exchangeConnect(io, stream, host.bytes, port, proxy.authorization, reply_timeout) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.SendFailed => {
            traceTunnel(proxy, host, port, "send_failed", null);
            return error.ProxyConnectFailed;
        },
        error.MalformedReply => {
            traceTunnel(proxy, host, port, "malformed_reply", null);
            return error.ProxyConnectFailed;
        },
        else => {
            traceTunnel(proxy, host, port, @errorName(err), null);
            return error.ProxyConnectFailed;
        },
    };
    switch (status) {
        200...299 => {},
        407 => {
            traceTunnel(proxy, host, port, "auth_required", status);
            return error.ProxyAuthenticationRequired;
        },
        else => {
            traceTunnel(proxy, host, port, "refused", status);
            return error.ProxyConnectFailed;
        },
    }

    const token = net_connect.putTunnel(io, stream.socket) catch {
        traceTunnel(proxy, host, port, "too_many_tunnels", status);
        return error.ProxyConnectFailed;
    };
    handed_off = true;
    defer net_connect.dropTunnel(io, token);
    const connection = client.connectTcpOptions(.{
        .host = .{ .bytes = net_connect.tunnel_host },
        .port = token,
        .protocol = .tls,
        .proxied_host = host,
        .proxied_port = port,
    }) catch |err| {
        traceTunnel(proxy, host, port, @errorName(err), status);
        return err;
    };
    traceTunnel(proxy, host, port, "ok", status);
    return connection;
}

fn traceTunnel(proxy: *const std.http.Client.Proxy, host: HostName, port: u16, result: []const u8, status: ?u16) void {
    debug_trace.logf(trace_scope, "event=tunnel result={s} status={?d} proxy={s}:{d} target={s}:{d}", .{
        result, status, proxy.host.bytes, proxy.port, host.bytes, port,
    });
}

fn writeConnect(w: *std.Io.Writer, host: []const u8, port: u16, authorization: ?[]const u8) std.Io.Writer.Error!void {
    const bracket = std.mem.findScalar(u8, host, ':') != null;
    const open_b: []const u8 = if (bracket) "[" else "";
    const close_b: []const u8 = if (bracket) "]" else "";
    try fmt_rt.print(w, "CONNECT {s}{s}{s}:{d} HTTP/1.1\r\nHost: {s}{s}{s}:{d}\r\n", .{ open_b, host, close_b, port, open_b, host, close_b, port });
    if (authorization) |value| try fmt_rt.print(w, "Proxy-Authorization: {s}\r\n", .{value});
    try w.writeAll("\r\n");
    try w.flush();
}

const ExchangeError = error{ SendFailed, MalformedReply } || ReadHeadError;

fn exchangeConnect(
    io: std.Io,
    stream: std.Io.net.Stream,
    host: []const u8,
    port: u16,
    authorization: ?[]const u8,
    timeout: std.Io.Duration,
) ExchangeError!u16 {
    const wait: ByteWait = .{ .io = io, .fd = stream.socket.handle, .started = .now(io, .awake), .timeout = timeout };
    var write_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    writeConnect(&writer.interface, host, port, authorization) catch {
        if (writer.err) |err| if (err == error.Canceled) return error.Canceled;
        return error.SendFailed;
    };
    var read_buf: [1]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var head_buf: [max_reply_head_bytes]u8 = undefined;
    const head = readReplyHead(&reader.interface, &head_buf, wait) catch |err| {
        if (reader.err) |read_err| if (read_err == error.Canceled) return error.Canceled;
        return err;
    };
    return replyStatus(head) orelse error.MalformedReply;
}

const ByteWait = struct {
    io: std.Io,
    fd: std.posix.fd_t,
    started: std.Io.Clock.Timestamp,
    timeout: std.Io.Duration,

    const Error = error{ ReplyTimedOut, ReadFailed } || std.Io.Cancelable;

    fn wait(w: ByteWait) Error!void {
        const timeout_ms = w.timeout.toMilliseconds();
        while (true) {
            try w.io.checkCancel();
            const waited_ms = w.started.untilNow(w.io).raw.toMilliseconds();
            if (waited_ms >= timeout_ms) return error.ReplyTimedOut;
            const slice_ms = @min(net_connect.cancel_check_ms, timeout_ms - waited_ms);
            var fds = [_]std.posix.pollfd{.{ .fd = w.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            switch (poll_once.pollOnce(&fds, slice_ms) catch return error.ReadFailed) {
                .ready => return,
                .timed_out, .interrupted => {},
            }
        }
    }
};

const ReadHeadError = error{ ReplyHeadTooLong, ProxyClosed, ReadFailed } || ByteWait.Error;

fn readReplyHead(r: *std.Io.Reader, buf: []u8, wait: ?ByteWait) ReadHeadError![]const u8 {
    var len: usize = 0;
    while (true) {
        if (len == buf.len) return error.ReplyHeadTooLong;
        if (r.bufferedLen() == 0) if (wait) |w| try w.wait();
        buf[len] = r.takeByte() catch |err| return switch (err) {
            error.EndOfStream => error.ProxyClosed,
            error.ReadFailed => error.ReadFailed,
        };
        len += 1;
        if (len >= 4 and std.mem.eql(u8, buf[len - 4 .. len], "\r\n\r\n")) return buf[0..len];
    }
}

fn replyStatus(head: []const u8) ?u16 {
    const line_end = std.mem.find(u8, head, "\r\n") orelse return null;
    const line = head[0..line_end];
    if (line.len < 12) return null;
    if (!std.mem.eql(u8, line[0..7], "HTTP/1.")) return null;
    if (!std.ascii.isDigit(line[7])) return null;
    if (line[8] != ' ') return null;
    if (line.len > 12 and line[12] != ' ') return null;
    const code = line[9..12];
    if (code.len != 3) return null;
    for (code) |byte| if (!std.ascii.isDigit(byte)) return null;
    const status = std.fmt.parseInt(u16, code, 10) catch return null;
    return if (status >= 100) status else null;
}

const DripProxy = struct {
    server: std.Io.net.Server,
    serving: ?std.Io.Future(@typeInfo(@TypeOf(serveDrip)).@"fn".return_type.?) = null,
    drip_ms: u32,

    fn serveDrip(server: *std.Io.net.Server, drip_ms: u32) !void {
        const stream = try server.accept(std.testing.io);
        defer stream.close(std.testing.io);
        var in: [512]u8 = undefined;
        var r = stream.reader(std.testing.io, &in);
        while (true) {
            const line = try r.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        var out: [1]u8 = undefined;
        var w = stream.writer(std.testing.io, &out);
        for ("HTTP/1.1 200 Connection established\r\n\r\n") |byte| {
            try w.interface.writeAll(&.{byte});
            try w.interface.flush();
            try std.testing.io.sleep(.fromMilliseconds(drip_ms), .awake);
        }
    }

    fn start(d: *DripProxy, drip_ms: u32) !void {
        var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        d.* = .{ .server = try address.listen(std.testing.io, .{ .reuse_address = true }), .drip_ms = drip_ms };
        d.serving = try std.testing.io.concurrent(serveDrip, .{ &d.server, drip_ms });
    }

    fn stop(d: *DripProxy) void {
        if (d.serving) |*f| f.cancel(std.testing.io) catch {};
        d.server.deinit(std.testing.io);
    }
};
