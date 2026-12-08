const std = @import("std");

const Client = std.http.Client;
const HostName = std.Io.net.HostName;

const ipv6_loopback: HostName = .{ .bytes = "::1" };

pub fn request(client: *Client, method: std.http.Method, uri: std.Uri, options: Client.RequestOptions) Client.RequestError!Client.Request {
    var with = options;
    const fresh = if (options.connection == null and isIpv6Loopback(uri))
        try client.connectTcp(ipv6_loopback, uri.port orelse 80, .plain)
    else
        null;
    if (fresh) |connection| with.connection = connection;
    return client.request(method, uri, with) catch |err| {
        if (fresh) |connection| client.connection_pool.release(connection, client.io);
        return err;
    };
}

pub fn poolCriteria(uri: std.Uri, buffer: *[HostName.max_len]u8) ?Client.ConnectionPool.Criteria {
    const protocol = Client.Protocol.fromUri(uri) orelse return null;
    const host = if (isIpv6Loopback(uri)) ipv6_loopback else HostName.fromUri(uri, buffer) catch return null;
    return .{
        .host = host,
        .port = uri.port orelse switch (protocol) {
            .plain => 80,
            .tls => 443,
        },
        .protocol = protocol,
    };
}

fn isIpv6Loopback(uri: std.Uri) bool {
    if (!std.mem.eql(u8, uri.scheme, "http")) return false;
    if (uri.user != null or uri.password != null) return false;
    const written = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return std.mem.eql(u8, written, "[::1]");
}

const testing = std.testing;
