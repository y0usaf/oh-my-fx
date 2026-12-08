const std = @import("std");

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;

    const first = std.ascii.toLower(needle[0]);
    const rest = needle[1..];
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.toLower(haystack[start]) != first) continue;
        if (std.ascii.eqlIgnoreCase(haystack[start + 1 ..][0..rest.len], rest)) return true;
    }
    return false;
}

pub fn hasWordIgnoreCase(text: []const u8, word: []const u8) bool {
    std.debug.assert(word.len > 0);
    if (word.len > text.len) return false;
    const first = std.ascii.toLower(word[0]);
    const rest = word[1..];
    for (0..text.len - word.len + 1) |at| {
        if (std.ascii.toLower(text[at]) != first) continue;
        if (!std.ascii.eqlIgnoreCase(text[at + 1 ..][0..rest.len], rest)) continue;
        const end = at + word.len;
        const starts_word = at == 0 or !std.ascii.isAlphanumeric(text[at - 1]);
        const ends_word = end == text.len or !std.ascii.isAlphanumeric(text[end]);
        if (starts_word and ends_word) return true;
    }
    return false;
}

pub fn hasMajorVersionAtLeast(text: []const u8, family: []const u8, min_major: u32) bool {
    std.debug.assert(family.len > 0);
    if (family.len > text.len) return false;
    const first = std.ascii.toLower(family[0]);
    const rest = family[1..];
    for (0..text.len - family.len + 1) |at| {
        if (std.ascii.toLower(text[at]) != first) continue;
        if (!std.ascii.eqlIgnoreCase(text[at + 1 ..][0..rest.len], rest)) continue;
        const start = at + family.len;
        var end = start;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        const major = std.fmt.parseUnsigned(u32, text[start..end], 10) catch continue;
        if (major >= min_major) return true;
    }
    return false;
}
