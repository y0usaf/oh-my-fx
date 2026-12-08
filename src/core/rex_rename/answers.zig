const std = @import("std");
const plan = @import("plan.zig");

pub const max_status_bytes = 64 * 1024;
pub const max_inspect_bytes = 1024 * 1024;

pub fn sessionNamingOn(scratch: std.mem.Allocator, status_json: []const u8) bool {
    const root = parseObject(scratch, status_json) orelse return false;
    const harnesses = root.get("harnesses") orelse return false;
    if (harnesses != .array) return false;
    for (harnesses.array.items) |harness| {
        if (harness != .object) continue;
        const naming = harness.object.get("session_naming") orelse continue;
        if (naming == .bool and naming.bool) return true;
    }
    return false;
}

pub fn sessionLabel(scratch: std.mem.Allocator, inspect_json: []const u8, out: *[plan.max_label_bytes]u8) ?[]const u8 {
    const root = parseObject(scratch, inspect_json) orelse return null;
    const label = root.get("label") orelse return null;
    if (label != .string) return null;
    const text = label.string;
    if (text.len > out.len) return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}

fn parseObject(scratch: std.mem.Allocator, bytes: []const u8) ?std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{}) catch return null;
    return if (value == .object) value.object else null;
}
