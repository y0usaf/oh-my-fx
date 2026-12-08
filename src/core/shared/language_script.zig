const std = @import("std");
const display_width = @import("display_width.zig");

pub const Script = enum {
    latin,
    cyrillic,
    arabic,
    hebrew,
    devanagari,
    thai,
    greek,
    hangul,
    japanese,
    han,
};

pub const Profile = struct {
    script: ?Script,
    letters: usize,
    dominant_letters: usize,
};

const Counts = struct {
    latin: usize = 0,
    cyrillic: usize = 0,
    arabic: usize = 0,
    hebrew: usize = 0,
    devanagari: usize = 0,
    thai: usize = 0,
    greek: usize = 0,
    hangul: usize = 0,
    hiragana: usize = 0,
    katakana: usize = 0,
    han: usize = 0,

    fn total(self: Counts) usize {
        return self.latin + self.cyrillic + self.arabic + self.hebrew +
            self.devanagari + self.thai + self.greek + self.hangul +
            self.hiragana + self.katakana + self.han;
    }
};

pub fn profile(text: []const u8) Profile {
    return profile_with_filter(text, false, true);
}

pub const ProsePair = struct { all: Profile, non_latin: Profile };

pub fn profile_prose_pair(text: []const u8) ProsePair {
    var counts = count_text(text, true);
    const all = summarize(counts);
    counts.latin = 0;
    return .{ .all = all, .non_latin = summarize(counts) };
}

const Quote = enum {
    none,
    double,
    curly_single,
    curly_double,
};

const Place = enum { prose, code, quoted, mark };

const ProseFilter = struct {
    fence_len: usize = 0,
    quote: Quote = .none,
    delimiter_depth: usize = 0,

    pub fn backticks(self: *ProseFilter, len: usize) Place {
        if (self.fence_len == 0 and (self.quote != .none or self.delimiter_depth > 0)) return .quoted;
        if (self.fence_len == 0) {
            self.fence_len = len;
        } else if (self.fence_len == len) {
            self.fence_len = 0;
        }
        return .code;
    }

    pub fn place(self: *ProseFilter, codepoint: u21) Place {
        if (self.fence_len > 0) return .code;
        if (self.quote != .none) {
            const closes_quote = switch (self.quote) {
                .none => false,
                .double => codepoint == '"',
                .curly_single => codepoint == 0x2019,
                .curly_double => codepoint == 0x201D,
            };
            if (!closes_quote) return .quoted;
            self.quote = .none;
            return .mark;
        }
        if (self.delimiter_depth > 0) {
            if (is_open_delimiter(codepoint)) {
                self.delimiter_depth +|= 1;
            } else if (is_close_delimiter(codepoint)) {
                self.delimiter_depth -= 1;
                if (self.delimiter_depth == 0) return .mark;
            }
            return .quoted;
        }
        self.quote = switch (codepoint) {
            '"' => .double,
            0x2018 => .curly_single,
            0x201C => .curly_double,
            else => .none,
        };
        if (self.quote != .none) return .mark;
        if (is_open_delimiter(codepoint)) {
            self.delimiter_depth = 1;
            return .mark;
        }
        return .prose;
    }
};

fn profile_with_filter(text: []const u8, prose_only: bool, include_latin: bool) Profile {
    var counts = count_text(text, prose_only);
    if (!include_latin) counts.latin = 0;
    return summarize(counts);
}

fn count_text(text: []const u8, prose_only: bool) Counts {
    var counts: Counts = .{};
    var index: usize = 0;
    var filter: ProseFilter = .{};
    while (index < text.len) {
        const rune = display_width.decodeNextRune(text, index);
        if (prose_only) {
            if (rune.codepoint == '`') {
                var run_end = index + rune.len;
                while (run_end < text.len and text[run_end] == '`') : (run_end += 1) {}
                _ = filter.backticks(run_end - index);
                index = run_end;
                continue;
            }
            if (filter.place(rune.codepoint) != .prose) {
                index += rune.len;
                continue;
            }
        }
        classify_codepoint(&counts, rune.codepoint);
        index += rune.len;
    }
    return counts;
}

fn summarize(counts: Counts) Profile {
    const letters = counts.total();
    if (counts.hiragana + counts.katakana > 0) return .{
        .script = .japanese,
        .letters = letters,
        .dominant_letters = counts.hiragana + counts.katakana + counts.han,
    };
    if (counts.hangul > 0) return .{
        .script = .hangul,
        .letters = letters,
        .dominant_letters = counts.hangul,
    };

    const candidates = [_]struct { script: Script, count: usize }{
        .{ .script = .han, .count = counts.han },
        .{ .script = .arabic, .count = counts.arabic },
        .{ .script = .hebrew, .count = counts.hebrew },
        .{ .script = .cyrillic, .count = counts.cyrillic },
        .{ .script = .greek, .count = counts.greek },
        .{ .script = .devanagari, .count = counts.devanagari },
        .{ .script = .thai, .count = counts.thai },
        .{ .script = .latin, .count = counts.latin },
    };
    var best_script: ?Script = null;
    var best_count: usize = 0;
    var tied = false;
    for (candidates) |candidate| {
        if (candidate.count == 0) continue;
        if (candidate.count > best_count) {
            best_script = candidate.script;
            best_count = candidate.count;
            tied = false;
        } else if (candidate.count == best_count) {
            tied = true;
        }
    }
    return .{
        .script = if (tied) null else best_script,
        .letters = letters,
        .dominant_letters = best_count,
    };
}

fn is_open_delimiter(codepoint: u21) bool {
    return codepoint == '(' or codepoint == '[' or codepoint == '{' or
        codepoint == 0xFF08 or codepoint == 0x3010 or codepoint == 0x300C;
}

fn is_close_delimiter(codepoint: u21) bool {
    return codepoint == ')' or codepoint == ']' or codepoint == '}' or
        codepoint == 0xFF09 or codepoint == 0x3011 or codepoint == 0x300D;
}

fn classify_codepoint(counts: *Counts, codepoint: u21) void {
    if (is_latin_codepoint(codepoint)) {
        counts.latin += 1;
    } else if (is_cyrillic_codepoint(codepoint)) {
        counts.cyrillic += 1;
    } else if (is_arabic_codepoint(codepoint)) {
        counts.arabic += 1;
    } else if (is_hebrew_codepoint(codepoint)) {
        counts.hebrew += 1;
    } else if (is_devanagari_codepoint(codepoint)) {
        counts.devanagari += 1;
    } else if (is_thai_codepoint(codepoint)) {
        counts.thai += 1;
    } else if (is_greek_codepoint(codepoint)) {
        counts.greek += 1;
    } else if (is_hangul_codepoint(codepoint)) {
        counts.hangul += 1;
    } else if (codepoint >= 0x3040 and codepoint <= 0x309F) {
        counts.hiragana += 1;
    } else if ((codepoint >= 0x30A0 and codepoint <= 0x30FF) or
        (codepoint >= 0x31F0 and codepoint <= 0x31FF) or
        (codepoint >= 0xFF66 and codepoint <= 0xFF9F))
    {
        counts.katakana += 1;
    } else if (is_han_codepoint(codepoint)) {
        counts.han += 1;
    }
}

fn is_latin_codepoint(codepoint: u21) bool {
    return (codepoint >= 'A' and codepoint <= 'Z') or
        (codepoint >= 'a' and codepoint <= 'z') or
        (codepoint >= 0x00C0 and codepoint <= 0x024F and codepoint != 0x00D7 and codepoint != 0x00F7) or
        (codepoint >= 0x1E00 and codepoint <= 0x1EFF);
}

pub fn prose_word_matches(text: []const u8, matches: *const fn ([]const u8) bool) bool {
    var filter: ProseFilter = .{};
    var word: Word = .{};
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '`') {
            var run_end = index + 1;
            while (run_end < text.len and text[run_end] == '`') : (run_end += 1) {}
            _ = filter.backticks(run_end - index);
            if (end_word(text, &word, index, matches)) return true;
            index = run_end;
            continue;
        }
        const rune = display_width.decodeNextRune(text, index);
        if (filter.place(rune.codepoint) == .prose and is_token_character(rune.codepoint)) {
            if (word.start == null) word.start = index;
            if (joins_word(rune.codepoint)) word.joined = true;
        } else if (end_word(text, &word, index, matches)) {
            return true;
        }
        index += rune.len;
    }
    return end_word(text, &word, text.len, matches);
}

const Word = struct {
    start: ?usize = null,
    joined: bool = false,
};

fn end_word(text: []const u8, word: *Word, end: usize, matches: *const fn ([]const u8) bool) bool {
    const start = word.start orelse return false;
    const joined = word.joined;
    word.* = .{};
    if (joined) return false;
    const trimmed = std.mem.trim(u8, text[start..end], "'");
    return trimmed.len > 0 and matches(trimmed);
}

fn is_token_character(codepoint: u21) bool {
    return codepoint == '\'' or joins_word(codepoint) or
        (codepoint < 0x80 and std.ascii.isAlphabetic(@intCast(codepoint)));
}

fn joins_word(codepoint: u21) bool {
    return codepoint < 0x80 and (std.ascii.isDigit(@intCast(codepoint)) or
        codepoint == '-' or codepoint == '_' or codepoint == '/');
}

fn is_cyrillic_codepoint(codepoint: u21) bool {
    return (codepoint >= 0x0400 and codepoint <= 0x052F) or
        (codepoint >= 0x2DE0 and codepoint <= 0x2DFF) or
        (codepoint >= 0xA640 and codepoint <= 0xA69F);
}

fn is_arabic_codepoint(codepoint: u21) bool {
    return (codepoint >= 0x0600 and codepoint <= 0x06FF) or
        (codepoint >= 0x0750 and codepoint <= 0x077F) or
        (codepoint >= 0x08A0 and codepoint <= 0x08FF) or
        (codepoint >= 0xFB50 and codepoint <= 0xFDFF) or
        (codepoint >= 0xFE70 and codepoint <= 0xFEFF);
}

fn is_hebrew_codepoint(codepoint: u21) bool {
    return codepoint >= 0x0590 and codepoint <= 0x05FF;
}

fn is_devanagari_codepoint(codepoint: u21) bool {
    return (codepoint >= 0x0900 and codepoint <= 0x097F) or
        (codepoint >= 0xA8E0 and codepoint <= 0xA8FF);
}

fn is_thai_codepoint(codepoint: u21) bool {
    return codepoint >= 0x0E00 and codepoint <= 0x0E7F;
}

fn is_greek_codepoint(codepoint: u21) bool {
    return (codepoint >= 0x0370 and codepoint <= 0x03FF) or
        (codepoint >= 0x1F00 and codepoint <= 0x1FFF);
}

fn is_hangul_codepoint(codepoint: u21) bool {
    return (codepoint >= 0x1100 and codepoint <= 0x11FF) or
        (codepoint >= 0x3130 and codepoint <= 0x318F) or
        (codepoint >= 0xA960 and codepoint <= 0xA97F) or
        (codepoint >= 0xAC00 and codepoint <= 0xD7AF) or
        (codepoint >= 0xD7B0 and codepoint <= 0xD7FF);
}

fn is_han_codepoint(codepoint: u21) bool {
    return (codepoint >= 0x3400 and codepoint <= 0x4DBF) or
        (codepoint >= 0x4E00 and codepoint <= 0x9FFF) or
        (codepoint >= 0xF900 and codepoint <= 0xFAFF) or
        (codepoint >= 0x20000 and codepoint <= 0x2A6DF) or
        (codepoint >= 0x2A700 and codepoint <= 0x2B73F) or
        (codepoint >= 0x2B740 and codepoint <= 0x2B81F) or
        (codepoint >= 0x2B820 and codepoint <= 0x2CEAF);
}
