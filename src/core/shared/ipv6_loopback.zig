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
const testing_listener = @import("testing_listener.zig");

test "only plain http to [::1] as written is kept under ::1; every other host is std's" {
    var buffer: [HostName.max_len]u8 = undefined;
    const loopback = poolCriteria(try std.Uri.parse("http://[::1]:4321/v1"), &buffer) orelse return error.TestExpectedCriteria;
    try testing.expectEqualStrings("::1", loopback.host.bytes);
    try testing.expectEqual(@as(u16, 4321), loopback.port);
    try testing.expectEqual(Client.Protocol.plain, loopback.protocol);
    const no_port = poolCriteria(try std.Uri.parse("http://[::1]/v1"), &buffer) orelse return error.TestExpectedCriteria;
    try testing.expectEqual(@as(u16, 80), no_port.port);
    const named = poolCriteria(try std.Uri.parse("https://example.test/v1"), &buffer) orelse return error.TestExpectedCriteria;
    try testing.expectEqualStrings("example.test", named.host.bytes);
    try testing.expectEqual(@as(u16, 443), named.port);
    for ([_][]const u8{ "https://[::1]:4321/v1", "http://[::2]:4321/v1", "http://user@[::1]:4321/v1", "http://%5B::1%5D:4321/v1", "ftp://[::1]:4321/v1", "HTTP://[::1]:4321/v1" }) |url| {
        testing.expect(poolCriteria(try std.Uri.parse(url), &buffer) == null) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
    }
}

test "a request to plain http [::1] opens on the IPv6 loopback, with the host as the URL writes it" {
    var server = try testing_listener.listenIpv6Loopback(testing.io);
    defer server.deinit(testing.io);
    var client: Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://[::1]:{d}/v1", .{server.socket.address.getPort()});
    var opened = try request(&client, .POST, try std.Uri.parse(url), .{});
    defer opened.deinit();
    try testing.expectEqualStrings("::1", opened.connection.?.host().bytes);
    try testing.expectEqual(server.socket.address.getPort(), opened.connection.?.port);
    try testing.expectError(error.InvalidHostName, request(&client, .POST, try std.Uri.parse("http://[::2]:1/v1"), .{}));
}
