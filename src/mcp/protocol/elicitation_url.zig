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

test "the verdict of every class of URL" {
    const cases = [_]struct { url: []const u8, want: Verdict }{
        .{ .url = "https://example.test/x", .want = .ok },
        .{ .url = "http://localhost:1/x", .want = .ok },
        .{ .url = "http://127.0.0.1/x", .want = .ok },
        .{ .url = "http://[::1]/x", .want = .ok },
        .{ .url = "http://127.0.0.2/x", .want = .unsafe },
        .{ .url = "http://a.localhost/x", .want = .unsafe },
        .{ .url = "https://u@example.test/x", .want = .unreadable },
        .{ .url = "https://example.test/x ", .want = .unreadable },
        .{ .url = " https://example.test/x", .want = .unreadable },
        .{ .url = "http://example.test/x", .want = .unsafe },
        .{ .url = "ftp://example.test/x", .want = .unsafe },
        .{ .url = "not a url", .want = .unreadable },
        .{ .url = "HTTPS://EXAMPLE.TEST/x", .want = .ok },
        .{ .url = "HTTP://LOCALHOST/x", .want = .ok },
        .{ .url = "http://127.1/x", .want = .unsafe },
        .{ .url = "http://127.0.0.1.example.test/x", .want = .unsafe },
        .{ .url = "https://exa mple.test/x", .want = .unreadable },
        .{ .url = "https://example.test/x y", .want = .unreadable },
        .{ .url = "https://example.test/x\n", .want = .unreadable },
        .{ .url = "https://example.test:99999/x", .want = .unreadable },
        .{ .url = "https://example.test:/x", .want = .unreadable },
        .{ .url = "https://example.test:+80/x", .want = .unreadable },
        .{ .url = "https://example.test:8_0/x", .want = .unreadable },
        .{ .url = "https://example.test:443/x", .want = .ok },
        .{ .url = "http://[::1]:8080/x", .want = .ok },
        .{ .url = "http://[::2]/x", .want = .unsafe },
        .{ .url = "https://[::1/x", .want = .unreadable },
        .{ .url = "https:///x", .want = .unreadable },
        .{ .url = "https://:80/x", .want = .unreadable },
        .{ .url = "http://localhost./x", .want = .unsafe },
        .{ .url = "https://example.test/x#frag", .want = .ok },
        .{ .url = "https://user:pw@example.test/x", .want = .unreadable },
        .{ .url = "http://127.0.0.1@example.test/x", .want = .unreadable },
        .{ .url = "http://0.0.0.0/x", .want = .unsafe },
        .{ .url = "http://[::ffff:127.0.0.1]/x", .want = .unsafe },
        .{ .url = "https://example.test", .want = .ok },
        .{ .url = "http://LocalHost:80/x", .want = .ok },
        .{ .url = "http://127.255.255.254/x", .want = .unsafe },
        .{ .url = "https://\xc3\xa9.test/x", .want = .ok },
        .{ .url = "http://%6cocalhost/x", .want = .unsafe },
        .{ .url = "http://%6C%6F%63%61%6C%68%6F%73%74/x", .want = .unsafe },
        .{ .url = "http://127.0.0.%31/x", .want = .unsafe },
        .{ .url = "http://%5b::1%5d/x", .want = .unreadable },
        .{ .url = "http://localhost%2f@evil.test/x", .want = .unreadable },
        .{ .url = "https://%6cocalhost/x", .want = .ok },
        .{ .url = "https://[::1]\xc2\xa0", .want = .unreadable },
        .{ .url = "http://[::1]\xc2\xa0/x", .want = .unreadable },
        .{ .url = "https://[::1]\\x", .want = .unreadable },
        .{ .url = "https://[::1]:443/x\xc2\xa0", .want = .ok },
        .{ .url = "https://example.test/\xc3\xa9", .want = .ok },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.want, classify(case.url)) catch |err| {
            std.debug.print("url {s}\n", .{case.url});
            return err;
        };
    }
}

test "an authority that starts with [ is unreadable unless it is an IPv6 literal and at most a port" {
    const unreadable = [_][]const u8{
        "https://[]/x",          "https://[]:443/x",            "https://[]:0/x",     "https://[]?a=1",       "https://[]#a",
        "https://[]",            "https://[]:]",                "https://[::1]:foo]", "https://[::1]:80]",    "https://[::1]:80]/x",
        "http://[]/x",           "http://[::1]:80]/x",          "http://[]",          "https://[::1]:/x",     "http://[::1]:/x",
        "https://[::1]:65536/x", "https://[::1]:99999999999/x", "https://[::1]:-1/x", "https://[::1]:0x50/x", "https://[::1]:\xd9\xa8/x",
        "https://[::1]]/x",      "https://[::1]]:80/x",         "https://[[::1]]/x",  "https://[",            "https://[/x",
        "https://[::1",          "https://[::1:80/x",           "https://[::1]x/x",   "https://[::1]:80x/x",  "https://[::1]:80:80/x",
        "https://[::1]::1]",     "https://[]]/x",
    };
    for (unreadable) |url| {
        std.testing.expectEqual(Verdict.unreadable, classify(url)) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
    }
    const ok = [_][]const u8{
        "https://[::1]/x",   "https://[::1]:443/x", "https://[::1]:0/x", "https://[::1]:65535/x", "https://[::1]",
        "https://[::1]?a=1", "https://[::1]#a",     "http://[::1]:80/x", "https://[fe80::1]:1/x", "https://[::2]/x",
    };
    for (ok) |url| {
        std.testing.expectEqual(Verdict.ok, classify(url)) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
    }
    try std.testing.expectEqual(Verdict.unsafe, classify("http://[::2]:80/x"));
}

test "an empty string, whitespace alone and a missing host are unreadable, and every edge whitespace byte makes a URL so" {
    for ([_][]const u8{ "", " ", "\t", "https://", "http://:1/x" }) |url| {
        try std.testing.expectEqual(Verdict.unreadable, classify(url));
    }
    for ([_]u8{ ' ', '\t', '\r', '\n' }) |byte| {
        var before: [32]u8 = undefined;
        const lead = try std.mem.print(&before, "{c}https://example.test/x", .{byte});
        try std.testing.expectEqual(Verdict.unreadable, classify(lead));
        var after: [32]u8 = undefined;
        const trail = try std.mem.print(&after, "https://example.test/x{c}", .{byte});
        try std.testing.expectEqual(Verdict.unreadable, classify(trail));
    }
}

test "a space or control character anywhere in a URL makes it unreadable, and every other byte is left to the rest of the rule" {
    for (0..0x80) |b| {
        const byte: u8 = @intCast(b);
        var host: [48]u8 = undefined;
        var path: [48]u8 = undefined;
        const in_host = try std.mem.print(&host, "https://exa{c}mple.test/x", .{byte});
        const in_path = try std.mem.print(&path, "http://[::1]:4321/mcp{c}X-Injected:1", .{byte});
        const refused = byte <= 0x20 or byte == 0x7f;
        try std.testing.expectEqual(refused, hasSpaceOrControl(in_path));
        if (refused) {
            try std.testing.expectEqual(Verdict.unreadable, classify(in_host));
            try std.testing.expectEqual(Verdict.unreadable, classify(in_path));
        } else if (std.mem.findScalar(u8, "/?#%", byte) == null) {
            try std.testing.expectEqual(Verdict.ok, classify(in_path));
        }
    }
    try std.testing.expectEqual(Verdict.unreadable, classify("http://[::1]:4321/mcp\r\nX-Injected:1"));
    try std.testing.expect(!hasSpaceOrControl("https://example.test/\xc3\xa9\xc2\xa0"));
}

test "the host a person is shown is the one the verdict read" {
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const uri = try std.Uri.parse("http://[::1]:4321/callback");
    try std.testing.expectEqualStrings("[::1]", hostOf(uri, &buffer).?);
    const named = try std.Uri.parse("https://Example.test/x");
    try std.testing.expectEqualStrings("Example.test", hostOf(named, &buffer).?);
}
