const std = @import("std");
const Allocator = std.mem.Allocator;
const text_utils = @import("../core/shared/text_utils.zig");

pub const CommandOutputText = struct {
    pending: [text_utils.max_incomplete_utf8_tail]u8 = undefined,
    pending_len: u8 = 0,

    pub fn append(self: *CommandOutputText, alloc: Allocator, chunk: []const u8) ![]u8 {
        const joined: ?[]u8 = if (self.pending_len > 0)
            try std.mem.concat(alloc, u8, &.{ self.pending[0..self.pending_len], chunk })
        else
            null;
        defer if (joined) |bytes| alloc.free(bytes);
        const raw: []const u8 = joined orelse chunk;
        const end = raw.len - text_utils.incompleteUtf8Tail(raw);
        const text = try text_utils.dupeValidUtf8(alloc, raw[0..end]);
        self.pending_len = @intCast(raw.len - end);
        @memcpy(self.pending[0..self.pending_len], raw[end..]);
        return text;
    }

    pub fn finish(self: *CommandOutputText, alloc: Allocator) ![]u8 {
        const text = try text_utils.dupeValidUtf8(alloc, self.pending[0..self.pending_len]);
        self.pending_len = 0;
        return text;
    }
};
