const std = @import("std");
const shared_theme = @import("theme.zig");

const Allocator = std.mem.Allocator;
const Theme = shared_theme.Theme;

pub const Token = struct {
    from: []const u8,
    to: []const u8,
};

pub const max_tokens = shared_theme.style_slot_count;

const dark_to_light_builtin = [_]Token{
    .{ .from = "\x1b[1;38;5;255m", .to = "\x1b[1;38;5;235m" },
    .{ .from = "\x1b[38;5;255m", .to = "\x1b[38;5;235m" },
    .{ .from = "\x1b[1;38;5;252m", .to = "\x1b[1;38;5;238m" },
    .{ .from = "\x1b[38;5;252m", .to = "\x1b[38;5;238m" },
    .{ .from = "\x1b[38;5;250m", .to = "\x1b[38;5;241m" },
    .{ .from = "\x1b[38;5;245m", .to = "\x1b[38;5;247m" },
    .{ .from = shared_theme.fx_dark.link_style, .to = shared_theme.fx_light.link_style },
};

const light_to_dark_builtin = [_]Token{
    .{ .from = "\x1b[1;38;5;235m", .to = "\x1b[1;38;5;255m" },
    .{ .from = "\x1b[38;5;235m", .to = "\x1b[38;5;255m" },
    .{ .from = "\x1b[1;38;5;238m", .to = "\x1b[1;38;5;252m" },
    .{ .from = "\x1b[38;5;238m", .to = "\x1b[38;5;252m" },
    .{ .from = "\x1b[38;5;241m", .to = "\x1b[38;5;250m" },
    .{ .from = "\x1b[38;5;247m", .to = "\x1b[38;5;245m" },
    .{ .from = shared_theme.fx_light.link_style, .to = shared_theme.fx_dark.link_style },
};

fn isBuiltin(theme: Theme) bool {
    const base = shared_theme.builtin(theme.light);
    if (!std.mem.eql(u8, theme.name, base.name)) return false;
    for (0..shared_theme.style_slot_count) |index| {
        if (!std.mem.eql(u8, shared_theme.styleSlot(theme, index), shared_theme.styleSlot(base, index))) return false;
    }
    return true;
}

pub fn tokens(from: Theme, to: Theme, buf: *[max_tokens]Token) []const Token {
    if (isBuiltin(from) and isBuiltin(to)) {
        if (from.light == to.light) return &.{};
        return if (to.light) dark_to_light_builtin[0..] else light_to_dark_builtin[0..];
    }

    var n: usize = 0;
    for (0..max_tokens) |index| {
        n = appendPair(buf, n, shared_theme.styleSlot(from, index), shared_theme.styleSlot(to, index));
    }
    sortLongestFirst(buf[0..n]);
    return buf[0..n];
}

fn appendPair(buf: *[max_tokens]Token, n: usize, from: []const u8, to: []const u8) usize {
    if (from.len == 0 or std.mem.eql(u8, from, to) or n >= buf.len) return n;
    for (buf[0..n]) |existing| {
        if (std.mem.eql(u8, existing.from, from)) return n;
    }
    buf[n] = .{ .from = from, .to = to };
    return n + 1;
}

fn sortLongestFirst(map: []Token) void {
    if (map.len < 2) return;
    for (map[1..], 1..) |token, index| {
        var insert_at = index;
        while (insert_at > 0 and token.from.len > map[insert_at - 1].from.len) : (insert_at -= 1) {
            map[insert_at] = map[insert_at - 1];
        }
        map[insert_at] = token;
    }
}

pub fn rewrite(alloc: Allocator, bytes: []const u8, map: []const Token) !?[]u8 {
    if (map.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var changed = false;
    var index: usize = 0;
    while (index < bytes.len) {
        if (bytes[index] == 0x1b) {
            for (map) |token| {
                if (!std.mem.startsWith(u8, bytes[index..], token.from)) continue;
                try out.writer.writeAll(token.to);
                index += token.from.len;
                changed = true;
                break;
            } else {
                try out.writer.writeByte(bytes[index]);
                index += 1;
            }
            continue;
        }
        const next = std.mem.findScalarPos(u8, bytes, index, 0x1b) orelse bytes.len;
        try out.writer.writeAll(bytes[index..next]);
        index = next;
    }

    if (!changed) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

pub fn mapped(escape: []const u8, map: []const Token) ?[]const u8 {
    for (map) |token| {
        if (std.mem.eql(u8, token.from, escape)) return token.to;
    }
    return null;
}
