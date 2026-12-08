const std = @import("std");
const display_width = @import("../shared/display_width.zig");

pub const max_label_chars = 128;
pub const max_label_bytes = max_label_chars * 4;

pub const Decision = enum {
    rename,
    already_named,
    named_by_someone_else,
};

fn isRexMadeUpLabel(label: []const u8) bool {
    const hyphen = std.mem.findScalar(u8, label, '-') orelse return false;
    return isLowercaseWord(label[0..hyphen]) and isLowercaseWord(label[hyphen + 1 ..]);
}

fn isLowercaseWord(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (byte < 'a' or byte > 'z') return false;
    }
    return true;
}

pub fn labelFromTitle(title: []const u8, out: *[max_label_bytes]u8) ?[]const u8 {
    var written: usize = 0;
    var chars: usize = 0;
    var index: usize = 0;
    while (index < title.len and chars < max_label_chars) {
        const sequence = nextSequence(title, index) orelse {
            index += 1;
            continue;
        };
        index += sequence.len;
        const kept: []const u8 = switch (classify(sequence)) {
            .text => sequence,
            .space => " ",
            .dropped => continue,
        };
        @memcpy(out[written .. written + kept.len], kept);
        written += kept.len;
        chars += 1;
    }
    const label = std.mem.trim(u8, out[0..written], " ");
    return if (label.len == 0) null else label;
}

const Kind = enum { text, space, dropped };

fn nextSequence(title: []const u8, index: usize) ?[]const u8 {
    const len = std.unicode.utf8ByteSequenceLength(title[index]) catch return null;
    if (len > title.len - index) return null;
    const sequence = title[index .. index + len];
    _ = display_width.decodeUtf8Sequence(sequence) catch return null;
    return sequence;
}

fn classify(sequence: []const u8) Kind {
    const codepoint = display_width.decodeUtf8Sequence(sequence) catch return .dropped;
    if (codepoint == '\n' or codepoint == '\r' or codepoint == '\t') return .space;
    if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) return .dropped;
    return .text;
}

pub fn decide(current: []const u8, wanted: []const u8, last_applied: ?[]const u8) Decision {
    if (std.mem.eql(u8, current, wanted)) return .already_named;
    if (isRexMadeUpLabel(current)) return .rename;
    if (last_applied) |label| {
        if (std.mem.eql(u8, current, label)) return .rename;
    }
    return .named_by_someone_else;
}
