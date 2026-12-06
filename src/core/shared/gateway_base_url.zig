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

fn tagOf(decision: Decision) std.meta.Tag(Decision) {
    return std.meta.activeTag(decision);
}

test "decide refuses a loopback value whose port is not all digits" {
    for ([_][]const u8{ "http://127.0.0.1:+8080", "http://127.0.0.1:80_80", "http://localhost:8080a", "http://127.0.0.1:-1" }) |value| {
        const decision = decide(value);
        try std.testing.expectEqual(std.meta.Tag(Decision).refused, tagOf(decision));
        try std.testing.expectEqual(Refusal.invalid_url, decision.refused);
    }
    try std.testing.expectEqual(std.meta.Tag(Decision).accepted, tagOf(decide("http://127.0.0.1:8080")));
}

test "decide refuses a loopback value with a space or a control byte, which std.http would write into the request line" {
    for ([_][]const u8{
        "http://127.0.0.1:8080/v1\r\nX-Injected: 1",
        "http://127.0.0.1:8080/v1\nX-Injected: 1",
        "http://127.0.0.1:8080/my path",
        "http://localhost:8080/v1\x7f",
        "http://[::1]:8080/\x00",
    }) |value| {
        const decision = decide(value);
        try std.testing.expectEqual(std.meta.Tag(Decision).refused, tagOf(decision));
        try std.testing.expectEqual(Refusal.invalid_url, decision.refused);
    }
    try std.testing.expectEqual(std.meta.Tag(Decision).accepted, tagOf(decide("http://127.0.0.1:8080/my%20path")));
}

test "decide treats a missing, empty, or blank value as unset" {
    try std.testing.expectEqual(std.meta.Tag(Decision).unset, tagOf(decide(null)));
    try std.testing.expectEqual(std.meta.Tag(Decision).unset, tagOf(decide("")));
    try std.testing.expectEqual(std.meta.Tag(Decision).unset, tagOf(decide(" \t\r\n")));
}

test "decide accepts a loopback http URL with a port, unchanged" {
    for ([_][]const u8{ "http://127.0.0.1:8080", "http://localhost:9", "http://[::1]:9" }) |url| {
        switch (decide(url)) {
            .accepted => |accepted| try std.testing.expectEqualStrings(url, accepted),
            else => return error.TestExpectedAccepted,
        }
    }
}

test "decide names the reason for each refused value" {
    const cases = [_]struct { value: []const u8, refusal: Refusal }{
        .{ .value = "not a url", .refusal = .invalid_url },
        .{ .value = "https://example.com/v1", .refusal = .not_http },
        .{ .value = "http://user:pw@127.0.0.1:8080", .refusal = .has_credentials },
        .{ .value = "http://127.0.0.1/v1", .refusal = .no_port },
        .{ .value = "http://example.com:8080", .refusal = .host_not_loopback },
    };
    for (cases) |case| {
        switch (decide(case.value)) {
            .refused => |refusal| try std.testing.expectEqual(case.refusal, refusal),
            else => return error.TestExpectedRefused,
        }
    }
}

test "decide names the credentials, not a bad URL, for a user and password before a host with no port" {
    const cases = [_]struct { value: []const u8, refusal: Refusal }{
        .{ .value = "http://user:pw@127.0.0.1", .refusal = .has_credentials },
        .{ .value = "https://user:pw@example.com/v1", .refusal = .not_http },
        .{ .value = "http://user:pw@[::1]", .refusal = .has_credentials },
    };
    for (cases) |case| {
        switch (decide(case.value)) {
            .refused => |refusal| std.testing.expectEqual(case.refusal, refusal) catch |err| {
                std.debug.print("value {s} refused as {t}\n", .{ case.value, refusal });
                return err;
            },
            else => return error.TestExpectedRefused,
        }
    }
}

test "warningText redacts credentials, the query, and the fragment" {
    const alloc = std.testing.allocator;
    const text = try warningText(alloc, "http://user:pa@ss@127.0.0.1:8080/v1?token=abc#frag", .has_credentials);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "FX_GATEWAY_BASE_URL=http://[redacted]@127.0.0.1:8080/v1?[redacted]#[redacted] is ignored: it has a user name or password. fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.",
        text,
    );

    const plain = try warningText(alloc, "user:secret@host?x", .invalid_url);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "secret") == null);
    try std.testing.expect(std.mem.find(u8, plain, "[redacted]@host?[redacted]") != null);
}

const warning_tail = " fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.";

fn expectWarning(value: []const u8, refusal: Refusal, expected: []const u8, secrets: []const []const u8) !void {
    const alloc = std.testing.allocator;
    const text = try warningText(alloc, value, refusal);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected, text);
    for (secrets) |secret| try std.testing.expect(std.mem.find(u8, text, secret) == null);
}

test "warningText redacts a user name or password that holds a slash" {
    try expectWarning(
        "http://user:pa/ss@127.0.0.1:8080",
        .has_credentials,
        "FX_GATEWAY_BASE_URL=http://[redacted]@127.0.0.1:8080 is ignored: it has a user name or password." ++ warning_tail,
        &.{ "user:pa", "pa/ss", "/ss", "ss@" },
    );
}

test "warningText redacts a user name that holds a question mark" {
    try expectWarning(
        "http://user?x@127.0.0.1:8080",
        .has_credentials,
        "FX_GATEWAY_BASE_URL=http://[redacted]@127.0.0.1:8080 is ignored: it has a user name or password." ++ warning_tail,
        &.{ "user?x", "?x", "x@" },
    );
}

test "warningText redacts up to the last at sign" {
    try expectWarning(
        "http://a@b@127.0.0.1:8080",
        .has_credentials,
        "FX_GATEWAY_BASE_URL=http://[redacted]@127.0.0.1:8080 is ignored: it has a user name or password." ++ warning_tail,
        &.{ "a@b", "a@", "b@" },
    );
}

test "warningText redacts a password that holds a fragment mark, and the query after the host" {
    try expectWarning(
        "https://user:p#w@example.com/v1?key=1",
        .not_http,
        "FX_GATEWAY_BASE_URL=https://[redacted]@example.com/v1?[redacted] is ignored: it is not an http:// address." ++ warning_tail,
        &.{ "user:p", "p#w", "#w", "key=1" },
    );
}

test "warningText shows a value with no at sign as it is, with its query and fragment redacted" {
    try expectWarning(
        "https://example.com/v1?token=abc#frag",
        .not_http,
        "FX_GATEWAY_BASE_URL=https://example.com/v1?[redacted]#[redacted] is ignored: it is not an http:// address." ++ warning_tail,
        &.{ "token=abc", "frag" },
    );
}

test "warningText hides credentials and a query before a later ://, when no scheme starts the value" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { value: []const u8, shown: []const u8 }{
        .{ .value = "user:SECRET_ALPHA@example.com/v1?cb=https://other.com", .shown = "[redacted]@example.com/v1?[redacted]" },
        .{ .value = "https:/example.com/v1?token=SECRET_BETA&next=https://other.com", .shown = "https:/example.com/v1?[redacted]" },
        .{ .value = "user:SECRET_GAMMA://ss@127.0.0.1:8080", .shown = "[redacted]@127.0.0.1:8080" },
    };
    for (cases) |case| {
        const refusal = switch (decide(case.value)) {
            .refused => |refusal| refusal,
            else => return error.TestExpectedRefused,
        };
        const text = try warningText(alloc, case.value, refusal);
        defer alloc.free(text);
        std.testing.expect(std.mem.find(u8, text, "SECRET_") == null) catch |err| {
            std.debug.print("value {s} shown as {s}\n", .{ case.value, text });
            return err;
        };
        const prefix = try alloc.print("{s}={s} is ignored: ", .{ env_name, case.shown });
        defer alloc.free(prefix);
        try std.testing.expect(std.mem.startsWith(u8, text, prefix));
    }
}

test "warningText keeps a real scheme, whatever its letters, digits, plus, minus, or dots" {
    try expectWarning(
        "Svn+SSH.v-2://user:pw@example.com/x?k=1",
        .not_http,
        "FX_GATEWAY_BASE_URL=Svn+SSH.v-2://[redacted]@example.com/x?[redacted] is ignored: it is not an http:// address." ++ warning_tail,
        &.{ "user:pw", "k=1" },
    );
}

test "warningText escapes control and invalid bytes, and stays on one line" {
    const alloc = std.testing.allocator;
    const text = try warningText(alloc, "https://example.com/\x1b[31m\nx\xff", .not_http);
    defer alloc.free(text);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, text, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.find(u8, text, "example.com/") != null);
}

test "warningText caps a long value at 200 bytes on a character boundary" {
    const alloc = std.testing.allocator;
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(alloc);
    try value.appendSlice(alloc, "http://");
    for (0..500) |_| try value.appendSlice(alloc, "é");

    const text = try warningText(alloc, value.items, .host_not_loopback);
    defer alloc.free(text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    const start = "FX_GATEWAY_BASE_URL=".len;
    const end = std.mem.find(u8, text, " is ignored:") orelse return error.TestExpectedReason;
    const shown = text[start..end];
    try std.testing.expectEqual(@as(usize, 199 + "…".len), shown.len);
    try std.testing.expect(std.mem.endsWith(u8, shown, "…"));
}

test "decide and warningText keep their rules on fuzzed bytes" {
    const tails: []const []const @import("fuzz_seed").Read = &.{ &.{}, &.{.{ .int = 7 }}, &.{.{ .int = 15 }} };
    const seeds = @import("fuzz_seed").slicesThen(.{
        "",
        "http://127.0.0.1:8080",
        "http://user:pw@127.0.0.1",
        "http://user:pw@127.0.0.1:8080",
        "user:pw@host?next=https://x",
        "https:/example.com/v1?token=abc&next=https://other.com",
        "http://127.0.0.1:8080/v1\r\nX-Injected: 1",
        "Svn+SSH.v-2://u@h/x?k#f",
    }, tails);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzGatewayBaseUrl, &seeds);
    try std.testing.fuzz({}, fuzzGatewayBaseUrl, .{ .corpus = &(seeds ++ @import("fuzz_corpus").gateway_base_url.*) });
}

test "every saved input of the gateway_base_url fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").gateway_base_url);
}

const fuzz_secret = "Q7SECRETQ7";

fn fuzzGatewayBaseUrl(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];

    switch (decide(raw)) {
        .accepted => |value| {
            try std.testing.expectEqualStrings(raw, value);
            try std.testing.expect(!url_authority.hasSpaceOrControl(value));
            try std.testing.expect(std.ascii.startsWithIgnoreCase(value, "http://"));
            const uri = try std.Uri.parse(value);
            try std.testing.expect(uri.user == null);
            try std.testing.expect(uri.password == null);
            try std.testing.expect(uri.port != null);
            var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
            const host = try (uri.host orelse return error.TestUnexpectedResult).toRaw(&host_buf);
            try std.testing.expect(isLoopbackHost(host));
        },
        .refused => |refusal| {
            const text = try warningText(alloc, raw, refusal);
            defer alloc.free(text);
            try expectOneSafeLine(text);
        },
        .unset => {},
    }

    if (std.mem.find(u8, raw, fuzz_secret) != null) return;
    const split = smith.index(raw.len + 1);
    const with_secret = try std.mem.concat(alloc, u8, &.{ raw[0..split], fuzz_secret, "@", raw[split..] });
    defer alloc.free(with_secret);
    const text = try warningText(alloc, with_secret, .invalid_url);
    defer alloc.free(text);
    try expectOneSafeLine(text);
    try std.testing.expect(std.mem.find(u8, text, fuzz_secret) == null);
}

fn expectOneSafeLine(text: []const u8) !void {
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    for (text) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
}
