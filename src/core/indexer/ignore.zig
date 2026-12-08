const std = @import("std");
const wildmatch = @import("wildmatch.zig");

const Allocator = std.mem.Allocator;

pub const max_pattern_file_bytes: usize = 1024 * 1024;

const Pattern = struct {
    text: []const u8,
    literal_len: usize,
    negative: bool,
    must_be_dir: bool,
    basename_only: bool,
};

pub const PatternList = struct {
    base: []const u8,
    patterns: []const Pattern,

    pub fn parse(arena: Allocator, base: []const u8, contents: []const u8) Allocator.Error!PatternList {
        std.debug.assert(base.len == 0 or base[base.len - 1] == '/');
        var patterns: std.ArrayList(Pattern) = .empty;
        var rest = contents;
        if (std.mem.startsWith(u8, rest, "\xef\xbb\xbf")) rest = rest[3..];
        var lines = std.mem.splitScalar(u8, rest, '\n');
        while (lines.next()) |raw_line| {
            var line = raw_line;
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            if (std.mem.findScalar(u8, line, 0)) |nul| line = line[0..nul];
            if (line.len == 0 or line[0] == '#') continue;
            line = trimTrailingSpaces(line);
            if (parsePattern(line)) |pattern| {
                try patterns.append(arena, .{
                    .text = try arena.dupe(u8, pattern.text),
                    .literal_len = pattern.literal_len,
                    .negative = pattern.negative,
                    .must_be_dir = pattern.must_be_dir,
                    .basename_only = pattern.basename_only,
                });
            }
        }
        return .{
            .base = try arena.dupe(u8, base),
            .patterns = try patterns.toOwnedSlice(arena),
        };
    }
};

fn trimTrailingSpaces(line: []const u8) []const u8 {
    var last_space: ?usize = null;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            ' ' => {
                if (last_space == null) last_space = i;
            },
            '\\' => {
                i += 1;
                if (i >= line.len) return line;
                last_space = null;
            },
            else => last_space = null,
        }
    }
    return if (last_space) |cut| line[0..cut] else line;
}

fn parsePattern(line: []const u8) ?Pattern {
    var text = line;
    var negative = false;
    if (text.len > 0 and text[0] == '!') {
        negative = true;
        text = text[1..];
    }
    var must_be_dir = false;
    if (text.len > 0 and text[text.len - 1] == '/') {
        must_be_dir = true;
        text = text[0 .. text.len - 1];
    }
    if (text.len == 0) return null;
    return .{
        .text = text,
        .literal_len = @min(literalLength(text), text.len),
        .negative = negative,
        .must_be_dir = must_be_dir,
        .basename_only = std.mem.findScalar(u8, text, '/') == null,
    };
}

fn literalLength(text: []const u8) usize {
    for (text, 0..) |c, i| {
        if (c == '*' or c == '?' or c == '[' or c == '\\') return i;
    }
    return text.len;
}

pub const Decision = enum {
    none,
    excluded,
    included,
};

pub fn decide(lists: []const *const PatternList, path: []const u8, is_dir: bool, fold_case: bool) Decision {
    const basename = if (std.mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
    var result: Decision = .none;
    for (lists) |list| {
        if (list.base.len > 0) {
            if (path.len <= list.base.len or !eqlFold(path[0..list.base.len], list.base, fold_case)) continue;
        }
        for (list.patterns) |*pattern| {
            if (pattern.must_be_dir and !is_dir) continue;
            const matched = if (pattern.basename_only)
                matchBasename(pattern, basename, fold_case)
            else
                matchPathname(pattern, path, list.base, fold_case);
            if (matched) result = if (pattern.negative) .included else .excluded;
        }
    }
    return result;
}

pub fn isPathExcluded(lists: []const *const PatternList, path: []const u8, is_dir: bool, fold_case: bool) bool {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, path, i, '/')) |slash| : (i = slash + 1) {
        if (decide(lists, path[0..slash], true, fold_case) == .excluded) return true;
    }
    return decide(lists, path, is_dir, fold_case) == .excluded;
}

fn matchBasename(pattern: *const Pattern, basename: []const u8, fold_case: bool) bool {
    if (pattern.literal_len == pattern.text.len) return eqlFold(pattern.text, basename, fold_case);
    return wildmatch.match(pattern.text, basename, .{ .casefold = fold_case });
}

fn matchPathname(pattern: *const Pattern, path: []const u8, base: []const u8, fold_case: bool) bool {
    var text = pattern.text;
    var literal_len = pattern.literal_len;
    if (text.len > 0 and text[0] == '/') {
        text = text[1..];
        literal_len -|= 1;
    }
    var name = path[base.len..];
    if (literal_len > 0) {
        if (literal_len > name.len) return false;
        if (!eqlFold(text[0..literal_len], name[0..literal_len], fold_case)) return false;
        text = text[literal_len..];
        name = name[literal_len..];
        if (text.len == 0 and name.len == 0) return true;
    }
    return wildmatch.match(text, name, .{ .pathname = true, .casefold = fold_case });
}

fn eqlFold(a: []const u8, b: []const u8, fold_case: bool) bool {
    return if (fold_case) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}
