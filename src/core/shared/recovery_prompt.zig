const std = @import("std");

const Allocator = std.mem.Allocator;

const open = "<fx_recovery_prompt>\n";
const close = "\n</fx_recovery_prompt>";

pub fn saved(alloc: Allocator, prompt: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, &.{ open, prompt, close });
}

pub fn fromSaved(text: []const u8) ?[]const u8 {
    if (text.len < open.len + close.len) return null;
    if (!std.mem.startsWith(u8, text, open) or !std.mem.endsWith(u8, text, close)) return null;
    return text[open.len .. text.len - close.len];
}
