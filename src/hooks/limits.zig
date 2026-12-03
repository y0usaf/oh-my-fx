const std = @import("std");

pub const default_timeout_ms: u32 = 60_000;
pub const max_timeout_ms: u32 = 600_000;
pub const text_chars: usize = 10_000;
pub const stop_continuations_per_turn: u8 = 3;
pub const subagent_stop_continuations: u8 = 3;
pub const stdout_bytes: usize = 1024 * 1024;
pub const stderr_bytes: usize = 64 * 1024;
pub const hook_id_bytes: usize = 128;
pub const matcher_bytes: usize = 1024;
pub const hooks_per_file: usize = 256;

const Cut = struct { text: []const u8, was_cut: bool };

pub fn cutChars(text: []const u8, max_chars: usize) Cut {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (count == max_chars) return .{ .text = text[0..i], .was_cut = true };
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const len = if (i + seq_len > text.len) 1 else seq_len;
        count += 1;
        i += len;
    }
    return .{ .text = text, .was_cut = false };
}

test "cutChars keeps short text whole" {
    const wide = cutChars("hello", 10);
    try std.testing.expectEqualStrings("hello", wide.text);
    try std.testing.expect(!wide.was_cut);

    const cut = cutChars("hello", 3);
    try std.testing.expectEqualStrings("hel", cut.text);
    try std.testing.expect(cut.was_cut);

    const exact = cutChars("hello", 5);
    try std.testing.expectEqualStrings("hello", exact.text);
    try std.testing.expect(!exact.was_cut);
}

test "cutChars cuts on a UTF-8 boundary" {
    const cut = cutChars("héllo", 2);
    try std.testing.expectEqual(@as(usize, 3), cut.text.len);
    try std.testing.expectEqualStrings("hé", cut.text);
    try std.testing.expect(cut.was_cut);
}

test "cutChars counts a three-byte sequence as one character" {
    const cut = cutChars("日本語", 2);
    try std.testing.expectEqual(@as(usize, 6), cut.text.len);
    try std.testing.expectEqualStrings("日本", cut.text);
    try std.testing.expect(cut.was_cut);
}

test "cutChars with zero characters" {
    const one = cutChars("a", 0);
    try std.testing.expectEqualStrings("", one.text);
    try std.testing.expect(one.was_cut);

    const empty = cutChars("", 0);
    try std.testing.expectEqualStrings("", empty.text);
    try std.testing.expect(!empty.was_cut);
}

test "cutChars treats an invalid byte as one character" {
    const cut = cutChars("\xffab", 1);
    try std.testing.expectEqual(@as(usize, 1), cut.text.len);
    try std.testing.expectEqualStrings("\xff", cut.text);
    try std.testing.expect(cut.was_cut);
}

test "cutChars keeps a truncated sequence at the end" {
    const whole = cutChars("a\xe6", 5);
    try std.testing.expectEqual(@as(usize, 2), whole.text.len);
    try std.testing.expectEqualStrings("a\xe6", whole.text);
    try std.testing.expect(!whole.was_cut);
}
