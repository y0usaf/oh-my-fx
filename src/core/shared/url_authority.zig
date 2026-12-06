const std = @import("std");

pub fn hasSpaceOrControl(url: []const u8) bool {
    for (url) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return true;
    }
    return false;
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

pub fn authorityPortIsBad(url: []const u8) bool {
    const host_port = hostPort(url) orelse return false;
    if (host_port.len == 0 or host_port[0] == '[') return false;
    const colon = std.mem.findScalarLast(u8, host_port, ':') orelse return false;
    return !digitPort(host_port[colon + 1 ..]);
}

fn hostPort(url: []const u8) ?[]const u8 {
    const separator = std.mem.find(u8, url, "://") orelse return null;
    const after = url[separator + 3 ..];
    const authority = after[0 .. std.mem.findAny(u8, after, "/?#") orelse after.len];
    const host_port = if (std.mem.findScalarLast(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
    return host_port;
}

fn digitPort(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn isPort(digits: []const u8) bool {
    if (!digitPort(digits)) return false;
    _ = std.fmt.parseInt(u16, digits, 10) catch return false;
    return true;
}

pub const bad_forms = [_][]const u8{
    "https://[]/x",                "https://[]:443/x",      "https://[]:0/x",           "https://[]?a=1",
    "https://[]#a",                "https://[]",            "https://[]:]",             "https://[::1]:foo]",
    "https://[::1]:80]",           "https://[::1]:80]/x",   "http://[]/x",              "http://[::1]:80]/x",
    "http://[]",                   "https://[::1]:/x",      "http://[::1]:/x",          "https://[::1]:65536/x",
    "https://[::1]:99999999999/x", "https://[::1]:-1/x",    "https://[::1]:0x50/x",     "https://[::1]:\xd9\xa8/x",
    "https://[::1]]/x",            "https://[::1]]:80/x",   "https://[[::1]]/x",        "https://[",
    "https://[/x",                 "https://[::1",          "https://[::1:80/x",        "https://[::1]x/x",
    "https://[::1]:80x/x",         "https://[::1]:80:80/x", "https://[]]/x",            "http://[::1]evil.test:8080/x",
    "http://[::1]\xc2\xa0:8080/x", "https://[::1]::1]",     "https://user@[::1]:+80/x", "https://[::1]:+80/x",
    "https://[::1]:8_0/x",
};

pub const good_forms = [_][]const u8{
    "https://[::1]/x",         "https://[::1]:443/x",         "https://[::1]:0/x",            "https://[::1]:65535/x",
    "https://[::1]",           "https://[::1]?a=1",           "https://[::1]#a",              "http://[::1]:80/x",
    "https://[fe80::1]:1/x",   "https://[::2]/x",             "http://[::1]:4321/mcp",        "https://example.test/x",
    "http://localhost:8080/x", "http://127.0.0.1:1234/token", "https://example.test:99999/x", "not a url",
    "",                        "https://u@example.test/x",    "https:///x",                   "http://:80/x",
    "https://exa]mple.test/x",
};

test "a port of a host that is not bracketed is digits" {
    const bad = [_][]const u8{
        "https://example.test:+80/x",  "https://example.test:8_0/x", "https://example.test:/x",
        "https://example.test:80x/x",  "https://example.test:-1/x",  "https://example.test:0x50/x",
        "https://example.test:443]/x",
    };
    for (bad) |url| try std.testing.expect(authorityPortIsBad(url));
    const good = [_][]const u8{
        "https://example.test/x",           "https://example.test:80/x",         "https://example.test:443/x",
        "https://example.test:65536/x",     "http://127.0.0.1:8080/x",           "https://[::1]:+80/x",
        "https://u@example.test/x",         "not a url",                         "",
        "https://user:pass@example.test/x", "ftp://user:pass@example.test/file", "https://user@[::1]/x",
        "http://user:secret@proxy.corp",    "https://[::1]@evil.test/x",
    };
    for (good) |url| try std.testing.expect(!authorityPortIsBad(url));
}

test "the space and control rule holds each byte up to 0x20 and 0x7f, and no other byte" {
    for (0..0x100) |b| {
        const byte: u8 = @intCast(b);
        var buffer: [32]u8 = undefined;
        const url = try std.mem.print(&buffer, "https://x.test/a{c}b", .{byte});
        std.testing.expectEqual(byte <= 0x20 or byte == 0x7f, hasSpaceOrControl(url)) catch |err| {
            std.debug.print("byte 0x{x:0>2}\n", .{byte});
            return err;
        };
    }
    for ([_][]const u8{ "", "https://x.test/a%20b", "https://x.test/a%0Ab", "https://x.test/\xc3\xa9\xc2\xa0" }) |url| {
        try std.testing.expect(!hasSpaceOrControl(url));
    }
}

test "the rule refuses a bracketed authority that is no IPv6 literal with at most a port, and nothing else" {
    for (bad_forms) |url| {
        std.testing.expect(bracketedAuthorityIsBad(url)) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
    }
    for (good_forms) |url| {
        std.testing.expect(!bracketedAuthorityIsBad(url)) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
    }
}
