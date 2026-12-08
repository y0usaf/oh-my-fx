const std = @import("std");

pub fn expectSavedSlicesWithin(inputs: []const []const u8, max_len: usize) !void {
    for (inputs) |input| {
        if (startsWithLength(input) and std.mem.readInt(u32, input[0..4], .little) <= max_len) continue;
        std.debug.print("a saved input has no length in front, or one past {d} bytes: \"{f}\"\n", .{ max_len, preview(input) });
        return error.TestUnexpectedResult;
    }
}

fn startsWithLength(input: []const u8) bool {
    return input.len >= 4 and std.mem.readInt(u32, input[0..4], .little) <= input.len - 4;
}

const max_preview_bytes: usize = 80;

fn preview(input: []const u8) Preview {
    return .{ .bytes = input[0..@min(input.len, max_preview_bytes)] };
}

const Preview = struct {
    bytes: []const u8,

    pub fn format(p: Preview, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (p.bytes) |byte| switch (byte) {
            '\\', '"' => try w.print("\\{c}", .{byte}),
            ' '...'!', '#'...'[', ']'...'~' => try w.writeByte(byte),
            else => try w.print("\\x{x:0>2}", .{byte}),
        };
    }
};
