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
