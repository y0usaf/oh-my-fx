const std = @import("std");

pub fn contentForDisplay(body: []const u8) []const u8 {
    var rest = body;
    if (std.mem.startsWith(u8, rest, "<path>")) {
        const path_close = std.mem.find(u8, rest, "</path>") orelse return body;
        rest = std.mem.trimStart(u8, rest[path_close + "</path>".len ..], "\r\n");
    }
    if (!std.mem.startsWith(u8, rest, "<content>")) return body;
    rest = std.mem.trimStart(u8, rest["<content>".len..], "\r\n");
    if (!std.mem.endsWith(u8, rest, "</content>")) return body;
    return std.mem.trimEnd(u8, rest[0 .. rest.len - "</content>".len], "\r\n");
}

const read_path_end = "</path>\n<content>";

pub fn readPathOfResult(output: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, output, "<path>")) return null;
    const end = std.mem.find(u8, output, read_path_end) orelse return null;
    if (std.mem.find(u8, output[end + 1 ..], read_path_end) != null) return null;
    const path = output["<path>".len..end];
    return if (path.len == 0) null else path;
}
