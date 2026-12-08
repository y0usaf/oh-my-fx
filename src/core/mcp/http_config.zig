const std = @import("std");
const mcp_contract = @import("mcp_contract.zig");
const url_authority = @import("../shared/url_authority.zig");

pub const EndpointError = error{
    InvalidEndpoint,
    InsecureEndpoint,
    EndpointHasCredentials,
    EndpointHasFragment,
    EndpointHasSpaceOrControl,
    EndpointNoHost,
    EndpointScheme,
};

pub const HeaderError = error{
    InvalidHeaderName,
    InvalidHeaderValue,
    DuplicateHeader,
    ReservedHeader,
};

pub fn validateEndpoint(url: []const u8) EndpointError!void {
    try validateEndpointParts(url);
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return error.InvalidEndpoint;
}

fn validateEndpointParts(url: []const u8) EndpointError!void {
    const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
    if (url_authority.hasSpaceOrControl(url)) return error.EndpointHasSpaceOrControl;
    if (uri.user != null or uri.password != null) return error.EndpointHasCredentials;
    if (uri.fragment != null) return error.EndpointHasFragment;
    const host_component = uri.host orelse return error.EndpointNoHost;

    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.EndpointScheme;

    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return error.InvalidEndpoint;
    if (!(std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]")))
    {
        return error.InsecureEndpoint;
    }
}

pub fn validateOAuthResource(url: []const u8) error{InvalidOAuthResource}!void {
    validateEndpoint(url) catch return error.InvalidOAuthResource;
    const uri = std.Uri.parse(url) catch return error.InvalidOAuthResource;
    const host_component = uri.host orelse return error.InvalidOAuthResource;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    _ = host_component.toRaw(&host_buf) catch return error.InvalidOAuthResource;
    var path_buf: [4096]u8 = undefined;
    _ = uri.path.toRaw(&path_buf) catch return error.InvalidOAuthResource;
}

pub fn validateClientMetadataUrl(url: []const u8) error{InvalidClientMetadataUrl}!void {
    if (url_authority.hasSpaceOrControl(url)) return error.InvalidClientMetadataUrl;
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return error.InvalidClientMetadataUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidClientMetadataUrl;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.host == null or
        uri.user != null or uri.password != null or uri.fragment != null)
    {
        return error.InvalidClientMetadataUrl;
    }
    var path_buffer: [4096]u8 = undefined;
    const path = uri.path.toRaw(&path_buffer) catch
        return error.InvalidClientMetadataUrl;
    if (std.mem.trim(u8, path, "/").len == 0) {
        return error.InvalidClientMetadataUrl;
    }
}

pub fn validateStaticHeaders(headers: []const mcp_contract.McpHttpHeader) HeaderError!void {
    for (headers, 0..) |header, index| {
        if (!isHttpToken(header.name)) return error.InvalidHeaderName;
        if (!isValidHeaderValue(header.value)) return error.InvalidHeaderValue;
        if (isReservedHeader(header.name)) return error.ReservedHeader;

        for (headers[0..index]) |previous| {
            if (std.ascii.eqlIgnoreCase(previous.name, header.name)) {
                return error.DuplicateHeader;
            }
        }
    }
}

fn isHttpToken(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte)) continue;
        switch (byte) {
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
            else => return false,
        }
    }
    return true;
}

fn isValidHeaderValue(value: []const u8) bool {
    for (value) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return false;
    }
    return true;
}

fn isReservedHeader(name: []const u8) bool {
    const reserved = [_][]const u8{
        "accept",
        "accept-encoding",
        "connection",
        "content-length",
        "content-type",
        "host",
        "last-event-id",
        "mcp-method",
        "mcp-name",
        "mcp-protocol-version",
        "mcp-session-id",
        "transfer-encoding",
    };
    for (reserved) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    const prefix = "mcp-param-";
    return name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix);
}
