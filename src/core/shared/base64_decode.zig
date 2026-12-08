const std = @import("std");

const Error = std.base64.Error;

const Variant = enum {
    standard,
    url_safe_no_pad,
    standard_ignore_ws,
};

fn decodeChar(c: u8, url_safe: bool) ?u6 {
    if (c >= 'A' and c <= 'Z') return @intCast(c - 'A');
    if (c >= 'a' and c <= 'z') return @intCast(c - 'a' + 26);
    if (c >= '0' and c <= '9') return @intCast(c - '0' + 52);
    if (url_safe) {
        if (c == '-') return 62;
        if (c == '_') return 63;
    } else {
        if (c == '+') return 62;
        if (c == '/') return 63;
    }
    return null;
}

fn isIgnoredWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

pub const standard = struct {
    pub const calcSizeForSlice = calcSizeStandard;
    pub const decode = decodeStandard;
};

pub const url_safe_no_pad = struct {
    pub const calcSizeForSlice = calcSizeForSliceUrlSafeNoPad;
    pub const decode = decodeUrlSafeNoPad;
};

fn calcSizeStandard(source: []const u8) Error!usize {
    const base_len = source.len;
    if (base_len == 0) return 0;
    if (base_len % 4 != 0) return error.InvalidPadding;
    var result = (base_len / 4) * 3;
    if (source[base_len - 1] == '=') result -= 1;
    if (source[base_len - 2] == '=') result -= 1;
    return result;
}

pub fn calcSizeForSliceUrlSafeNoPad(source: []const u8) Error!usize {
    const rem = source.len % 4;
    if (rem == 1) return error.InvalidPadding;
    return (source.len / 4) * 3 + (rem * 3) / 4;
}

fn decodeStandard(dest: []u8, source: []const u8) Error!void {
    _ = try decodeCore(dest, source, .standard);
}

pub fn decodeUrlSafeNoPad(dest: []u8, source: []const u8) Error!void {
    _ = try decodeCore(dest, source, .url_safe_no_pad);
}

pub fn decodeIgnoringWs(dest: []u8, source: []const u8) Error!usize {
    return decodeCore(dest, source, .standard_ignore_ws);
}

pub fn calcSizeUpperBoundIgnoringWs(source_len: usize) usize {
    return (source_len / 4) * 3;
}

noinline fn decodeCore(dest: []u8, source: []const u8, variant: Variant) Error!usize {
    const url_safe = variant == .url_safe_no_pad;
    const padded = variant != .url_safe_no_pad;
    const ignore_ws = variant == .standard_ignore_ws;

    if (!ignore_ws) {
        const expected = if (padded) try calcSizeStandard(source) else try calcSizeForSliceUrlSafeNoPad(source);
        if (dest.len < expected) return error.NoSpaceLeft;
    }

    var acc: u12 = 0;
    var acc_len: u4 = 0;
    var dest_idx: usize = 0;
    var leftover_idx: ?usize = null;

    for (source, 0..) |c, src_idx| {
        if (ignore_ws and isIgnoredWs(c)) continue;
        const d = decodeChar(c, url_safe) orelse {
            if (!padded or c != '=' or (!ignore_ws and src_idx + 4 < source.len)) {
                return error.InvalidCharacter;
            }
            leftover_idx = src_idx;
            break;
        };
        acc = (acc << 6) + d;
        acc_len += 6;
        if (acc_len >= 8) {
            if (dest_idx == dest.len) return error.NoSpaceLeft;
            acc_len -= 8;
            dest[dest_idx] = @as(u8, @truncate(acc >> acc_len));
            dest_idx += 1;
        }
    }

    if (acc_len > 4 or (acc & ((@as(u12, 1) << acc_len) - 1)) != 0) {
        return error.InvalidPadding;
    }

    const padding_len = acc_len / 2;
    if (leftover_idx == null) {
        if (padded and padding_len != 0) return error.InvalidPadding;
        return dest_idx;
    }

    const leftover = source[leftover_idx.?..];
    var padding_chars: usize = 0;
    for (leftover) |c| {
        if (ignore_ws and isIgnoredWs(c)) continue;
        if (c != '=') {
            return if (c == 0xff) error.InvalidCharacter else error.InvalidPadding;
        }
        padding_chars += 1;
    }
    if (padding_chars != padding_len) return error.InvalidPadding;
    return dest_idx;
}
