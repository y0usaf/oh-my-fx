const std = @import("std");
const base64_decode = @import("../shared/base64_decode.zig");
const secret = @import("secret.zig");

pub const Error = error{ InvalidJwt, OutOfMemory };

pub fn parse(wiping: *secret.Wiping, token: []const u8) Error!std.json.Parsed(std.json.Value) {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return error.InvalidJwt;
    const payload = parts.next() orelse return error.InvalidJwt;
    _ = parts.next() orelse return error.InvalidJwt;
    if (parts.next() != null) return error.InvalidJwt;

    const alloc = wiping.allocator();
    const decoded_len = base64_decode.calcSizeForSliceUrlSafeNoPad(payload) catch return error.InvalidJwt;
    const decoded = try alloc.alloc(u8, decoded_len);
    defer secret.zeroAndFree(alloc, decoded);
    base64_decode.decodeUrlSafeNoPad(decoded, payload) catch return error.InvalidJwt;

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, decoded, .{ .allocate = .alloc_always }) catch
        return error.InvalidJwt;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJwt;
    return parsed;
}
