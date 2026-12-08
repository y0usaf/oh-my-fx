const std = @import("std");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const notice_topic = "served model";

pub fn fromReply(alloc: Allocator, requested: []const u8, reply: ?[]const u8) Allocator.Error!?[]u8 {
    const raw = reply orelse return null;
    if (!differs(requested, raw)) return null;
    const encoded = try text_utils.encodeTerminalSafe(alloc, raw, types.model_call_text_max_bytes);
    return encoded.bytes;
}

pub fn differs(requested: []const u8, served: []const u8) bool {
    if (served.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(requested, served)) return false;
    const prefix_len = requested.len + 1;
    if (served.len > prefix_len and served[requested.len] == '-' and
        std.ascii.eqlIgnoreCase(requested, served[0..requested.len]) and
        isSnapshotSuffix(served[prefix_len..])) return false;
    return true;
}

fn isSnapshotSuffix(text: []const u8) bool {
    var digits: usize = 0;
    for (text) |byte| {
        if (std.ascii.isDigit(byte)) {
            digits += 1;
        } else if (byte != '-') return false;
    }
    return digits > 0;
}

pub fn notice(alloc: Allocator, requested: []const u8, served: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("requested model \"{f}\", but the server answered with \"{s}\"", .{ text_utils.terminalSafe(requested), served });
    return try out.toOwnedSlice();
}
