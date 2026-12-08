const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const hex_len: usize = Sha256.digest_length * 2;

pub fn hexDigest(bytes: []const u8) [hex_len]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn isHexDigest(text: []const u8) bool {
    if (text.len != hex_len) return false;
    for (text) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

pub fn matches(expected: []const u8, bytes: []const u8) bool {
    if (!isHexDigest(expected)) return false;
    const actual = hexDigest(bytes);
    return std.crypto.timing_safe.eql([hex_len]u8, actual, expected[0..hex_len].*);
}
