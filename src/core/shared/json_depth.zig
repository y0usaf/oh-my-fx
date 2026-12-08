const std = @import("std");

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
