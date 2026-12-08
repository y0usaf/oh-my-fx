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
