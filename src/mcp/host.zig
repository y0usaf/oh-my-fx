const std = @import("std");
const http = @import("io/http.zig");

pub const Proxy = struct {
    http: ?*std.http.Client.Proxy = null,
    https: ?*std.http.Client.Proxy = null,
    request: *const fn (client: *std.http.Client, method: std.http.Method, uri: std.Uri, options: std.http.Client.RequestOptions) RequestError!std.http.Client.Request = directRequest,
};

pub const RequestError = std.http.Client.RequestError || error{ ProxyAuthenticationRequired, ProxyConnectFailed };

fn directRequest(client: *std.http.Client, method: std.http.Method, uri: std.Uri, options: std.http.Client.RequestOptions) RequestError!std.http.Client.Request {
    return client.request(method, uri, options);
}

pub const Host = struct {
    context: *anyopaque,
    prepare_tls: ?http.PrepareTls = null,
    proxy: Proxy = .{},
    allow: *const fn (context: *anyopaque, server: []const u8, tool: []const u8, arguments: ?[]const u8) bool,
    log: *const fn (context: *anyopaque, server: []const u8, line: []const u8) void,
    slot_destroyed: ?*const fn (context: *anyopaque, host_tag: u64) void = null,
};
