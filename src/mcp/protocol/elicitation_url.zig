const std = @import("std");

pub const Verdict = enum {
    ok,
    unsafe,
    unreadable,
};

pub fn classify(url: []const u8) Verdict {
    if (url.len == 0) return .unreadable;
    if (hasSpaceOrControl(url)) return .unreadable;
    if (bracketedAuthorityIsBad(url)) return .unreadable;
    if (authorityPortIsBad(url)) return .unreadable;
    const uri = std.Uri.parse(url) catch return .unreadable;
    if (uri.user != null or uri.password != null) return .unreadable;
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    _ = hostOf(uri, &buffer) orelse return .unreadable;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return .ok;
    return if (isLoopbackHttp(uri)) .ok else .unsafe;
}

pub fn bracketedAuthorityIsBad(url: []const u8) bool {
    const host_port = hostPort(url) orelse return false;
    if (host_port.len == 0 or host_port[0] != '[') return false;
    const close = std.mem.findScalar(u8, host_port, ']') orelse return true;
    if (close == 1) return true;
    const tail = host_port[close + 1 ..];
    if (tail.len == 0) return false;
    return tail[0] != ':' or !isPort(tail[1..]);
}

pub fn hasSpaceOrControl(url: []const u8) bool {
    for (url) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return true;
    }
    return false;
}

pub fn portDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn isPort(digits: []const u8) bool {
    if (!portDigits(digits)) return false;
    _ = std.fmt.parseInt(u16, digits, 10) catch return false;
    return true;
}

pub fn authorityPortIsBad(url: []const u8) bool {
    const host_port = hostPort(url) orelse return false;
    if (host_port.len == 0 or host_port[0] == '[') return false;
    const colon = std.mem.findScalarLast(u8, host_port, ':') orelse return false;
    return !portDigits(host_port[colon + 1 ..]);
}

fn hostPort(url: []const u8) ?[]const u8 {
    const separator = std.mem.find(u8, url, "://") orelse return null;
    const after = url[separator + 3 ..];
    const authority = after[0 .. std.mem.findAny(u8, after, "/?#") orelse after.len];
    return if (std.mem.findScalarLast(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
}

pub fn hostOf(uri: std.Uri, buffer: *[std.Io.net.HostName.max_len]u8) ?[]const u8 {
    const component = uri.host orelse return null;
    const host = component.toRaw(buffer) catch return null;
    return if (host.len == 0) null else host;
}

fn isLoopbackHttp(uri: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    const written = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return std.ascii.eqlIgnoreCase(written, "localhost") or
        std.mem.eql(u8, written, "127.0.0.1") or
        std.mem.eql(u8, written, "[::1]");
}
