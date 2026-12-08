const std = @import("std");
const fmt_rt = @import("fmt_rt.zig");
const text_utils = @import("text_utils.zig");
const url_authority = @import("url_authority.zig");

const Allocator = std.mem.Allocator;

pub const env_name = "FX_GATEWAY_BASE_URL";

pub const max_shown_bytes = 200;

pub const Refusal = enum {
    invalid_url,
    not_http,
    has_credentials,
    no_port,
    host_not_loopback,

    fn reason(self: Refusal) []const u8 {
        return switch (self) {
            .invalid_url => "it is not a valid URL",
            .not_http => "it is not an http:// address",
            .has_credentials => "it has a user name or password",
            .no_port => "it has no port",
            .host_not_loopback => "its host is not a loopback address",
        };
    }
};

pub const Decision = union(enum) {
    unset,
    accepted: []const u8,
    refused: Refusal,
};

pub fn decide(value: ?[]const u8) Decision {
    const raw = value orelse return .unset;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return .unset;
    if (refusalOf(raw)) |refusal| return .{ .refused = refusal };
    return .{ .accepted = raw };
}

fn refusalOf(url: []const u8) ?Refusal {
    if (url_authority.hasSpaceOrControl(url)) return .invalid_url;
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return .invalid_url;
    const uri = std.Uri.parse(url) catch return .invalid_url;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return .not_http;
    if (uri.user != null or uri.password != null) return .has_credentials;
    if (uri.port == null) return .no_port;
    const host_component = uri.host orelse return .invalid_url;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return .invalid_url;
    if (isLoopbackHost(host)) return null;
    return .host_not_loopback;
}

fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
}

pub fn warningText(alloc: Allocator, value: []const u8, refusal: Refusal) error{OutOfMemory}![]u8 {
    var redacted: std.ArrayList(u8) = .empty;
    defer redacted.deinit(alloc);
    try appendRedacted(alloc, &redacted, value);

    const shown = try alloc.print("{f}", .{text_utils.terminalSafeTextLine(redacted.items)});
    defer alloc.free(shown);

    const cut = text_utils.utf8BackwardBoundary(shown, max_shown_bytes);
    const ellipsis: []const u8 = if (cut < shown.len) "…" else "";
    return fmt_rt.allocPrint(
        alloc,
        "{s}={s}{s} is ignored: {s}. fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.",
        .{ env_name, shown[0..cut], ellipsis, refusal.reason() },
    );
}

fn appendRedacted(alloc: Allocator, out: *std.ArrayList(u8), value: []const u8) error{OutOfMemory}!void {
    const scheme_end = if (std.mem.find(u8, value, "://")) |at|
        (if (text_utils.isUriScheme(value[0..at])) at + "://".len else 0)
    else
        0;
    try out.appendSlice(alloc, value[0..scheme_end]);
    var rest_start = scheme_end;
    if (std.mem.findScalarLast(u8, value[scheme_end..], '@')) |at| {
        try out.appendSlice(alloc, "[redacted]@");
        rest_start = scheme_end + at + 1;
    }
    try appendQueryRedacted(alloc, out, value[rest_start..]);
}

fn appendQueryRedacted(alloc: Allocator, out: *std.ArrayList(u8), rest: []const u8) error{OutOfMemory}!void {
    const separator = std.mem.findAny(u8, rest, "?#") orelse {
        try out.appendSlice(alloc, rest);
        return;
    };
    try out.appendSlice(alloc, rest[0..separator]);
    if (rest[separator] == '?') {
        try out.appendSlice(alloc, "?[redacted]");
        if (std.mem.findScalar(u8, rest[separator..], '#') != null) try out.appendSlice(alloc, "#[redacted]");
    } else {
        try out.appendSlice(alloc, "#[redacted]");
    }
}
