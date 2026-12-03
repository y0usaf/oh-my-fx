const std = @import("std");
const text_utils = @import("text_utils.zig");

pub const max_depth = 64;

pub const stringify_max_depth = 256;

pub fn exceeds(text: []const u8) bool {
    return exceedsDepth(text, max_depth);
}

pub fn exceedsDepth(text: []const u8, max: usize) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '"' => i = stringEnd(text, i + 1),
            '{', '[' => {
                if (depth == max) return true;
                depth += 1;
            },
            '}', ']' => if (depth > 0) {
                depth -= 1;
            },
            else => {},
        }
    }
    return false;
}

fn stringEnd(text: []const u8, start: usize) usize {
    var from = start;
    while (std.mem.findScalarPos(u8, text, from, '"')) |quote| {
        var backslashes: usize = 0;
        while (quote - backslashes > start and text[quote - backslashes - 1] == '\\') backslashes += 1;
        if (backslashes % 2 == 0) return quote;
        from = quote + 1;
    }
    return text.len;
}

test "json depth allows the limit and rejects one level past it" {
    const at_limit = text_utils.repeat("[", max_depth) ++ text_utils.repeat("]", max_depth);
    const past_limit = text_utils.repeat("[", max_depth + 1) ++ text_utils.repeat("]", max_depth + 1);
    try std.testing.expect(!exceeds(at_limit));
    try std.testing.expect(exceeds(past_limit));
    try std.testing.expect(exceeds("{\"a\":" ++ text_utils.repeat("{\"a\":", max_depth) ++ "0" ++ text_utils.repeat("}", max_depth + 1)));
}

test "json depth ignores brackets in strings and stray closers" {
    const quoted = "{\"text\":\"" ++ text_utils.repeat("[{", 200) ++ "\\\"\"}";
    try std.testing.expect(!exceeds(quoted));
    try std.testing.expect(!exceeds(text_utils.repeat("]}", 200) ++ "[]"));
    try std.testing.expect(!exceeds(text_utils.repeat("{}", 10_000)));
}

test "json depth takes any limit, and the default is max_depth" {
    const nested_128 = text_utils.repeat("[", 128) ++ text_utils.repeat("]", 128);
    const nested_129 = text_utils.repeat("[", 129) ++ text_utils.repeat("]", 129);
    try std.testing.expect(!exceedsDepth(nested_128, 128));
    try std.testing.expect(exceedsDepth(nested_129, 128));
    try std.testing.expect(exceedsDepth(nested_128, 127));
    try std.testing.expect(!exceedsDepth("[]", 1));
    try std.testing.expect(exceedsDepth("[[]]", 1));
    try std.testing.expect(exceedsDepth("{}", 0));
    try std.testing.expect(!exceedsDepth("\"[{\"", 0));
    for ([_][]const u8{ nested_128, nested_129, "[[[]]]", "{\"a\":[1]}" }) |text| {
        try std.testing.expectEqual(exceedsDepth(text, max_depth), exceeds(text));
    }
}

fn exceedsDepthByteByByte(text: []const u8, max: usize) bool {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (text) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') quoted = false;
        } else switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                if (depth == max) return true;
                depth += 1;
            },
            '}', ']' => if (depth > 0) {
                depth -= 1;
            },
            else => {},
        }
    }
    return false;
}

test "json depth gives the same answer as a check of each byte" {
    const cases = [_][]const u8{
        "",                      "\"",                      "\"\\",         "\"\\\"",
        "\"\\\\\"[[",            "\"\\\"[[\"[[",            "[\"]\\\\\"[[", "[\"\\\\\\\"]\"[[",
        "\"abc\\\\\\\\\"[[[",    "{\"a\":\"\\\"{\\\"\"}[[", "[[\"\"]]",     "\"\\\\\\\\",
        "[\"x\\\"\",[[\"y\"]]]", "\\\"[[",                  "]]\"[\"[[[",   "\"unterminated [[[[",
    };
    for (cases) |text| {
        for (0..4) |max| {
            try std.testing.expectEqual(exceedsDepthByteByByte(text, max), exceedsDepth(text, max));
        }
    }

    var prng = std.Random.DefaultPrng.init(0x3098);
    const random = prng.random();
    const alphabet = "[]{}\"\\ax";
    var buffer: [64]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintLessThan(usize, buffer.len + 1);
        for (buffer[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const text = buffer[0..len];
        for (0..5) |max| {
            try std.testing.expectEqual(exceedsDepthByteByByte(text, max), exceedsDepth(text, max));
        }
    }
}
