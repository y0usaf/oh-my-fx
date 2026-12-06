const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const discovery = @import("../../mcp/auth/discovery.zig");

const Allocator = std.mem.Allocator;

const max_code_bytes = discovery.max_error_bytes;
const max_description_bytes = discovery.max_description_bytes;

pub const max_failure_bytes = 600;

pub const Reason = struct {
    kind: Kind = .none,
    code: ?[]const u8 = null,
    description: ?[]const u8 = null,

    pub const Kind = enum {
        none,
        login_refused,
        refresh_refused,
        more_scopes,
    };
};

pub const Held = struct {
    kind: Reason.Kind = .none,
    code_len: u8 = 0,
    code: [max_code_bytes]u8 = undefined,
    description_len: u16 = 0,
    description: [max_description_bytes]u8 = undefined,

    pub fn set(h: *Held, reason: Reason) void {
        h.* = .{ .kind = reason.kind };
        if (reason.code) |text| {
            h.code_len = @intCast(@min(text.len, h.code.len));
            @memcpy(h.code[0..h.code_len], text[0..h.code_len]);
        }
        if (reason.description) |text| {
            h.description_len = @intCast(@min(text.len, h.description.len));
            @memcpy(h.description[0..h.description_len], text[0..h.description_len]);
        }
    }

    pub fn clear(h: *Held) void {
        h.kind = .none;
        h.code_len = 0;
        h.description_len = 0;
    }

    pub fn view(h: *const Held) Reason {
        return .{
            .kind = h.kind,
            .code = if (h.code_len > 0) h.code[0..h.code_len] else null,
            .description = if (h.description_len > 0) h.description[0..h.description_len] else null,
        };
    }
};

pub fn copy(alloc: Allocator, reason: Reason) Allocator.Error!Reason {
    return .{
        .kind = reason.kind,
        .code = if (reason.code) |text| try alloc.dupe(u8, text) else null,
        .description = if (reason.description) |text| try alloc.dupe(u8, text) else null,
    };
}

const Which = enum { saved, new };

pub fn refusal(arena: Allocator, name: []const u8, reason: Reason, which: Which) Allocator.Error!?[]const u8 {
    if (reason.kind != .login_refused) return null;
    const server = try safe(arena, name, 160);
    const what = switch (which) {
        .saved => "saved",
        .new => "new",
    };
    const code = if (reason.code) |text| (if (isLogSafeCode(text)) text else "") else "";
    const description = if (reason.description) |text| try quoted(arena, text, max_description_bytes) else "";
    if (code.len > 0 and description.len > 0) return try fmt_rt.allocPrint(arena, "{s} refused the {s} login ({s}: {s})", .{ server, what, code, description });
    if (code.len > 0 or description.len > 0) return try fmt_rt.allocPrint(arena, "{s} refused the {s} login ({s})", .{ server, what, if (code.len > 0) code else description });
    return try fmt_rt.allocPrint(arena, "{s} refused the {s} login", .{ server, what });
}

pub fn attention(reason: Reason) []const u8 {
    return switch (reason.kind) {
        .login_refused => "refused the saved login",
        .none, .refresh_refused, .more_scopes => "needs login",
    };
}

pub fn errorText(arena: Allocator, name: []const u8, reason: Reason) Allocator.Error!?[]const u8 {
    const sentence = try refusal(arena, name, reason, .saved) orelse return null;
    return try fmt_rt.allocPrint(arena, "{s}.", .{sentence});
}

fn safe(arena: Allocator, raw: []const u8, max: usize) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafeInline(arena, raw, max)).bytes;
}

fn quoted(arena: Allocator, raw: []const u8, max: usize) Allocator.Error![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (c == '"' or c == '\\') try escaped.append(arena, '\\');
        try escaped.append(arena, c);
    }
    const text = try safe(arena, escaped.items, max);
    if (text.len == 0) return "";
    return try fmt_rt.allocPrint(arena, "\"{s}\"", .{text});
}

pub fn isLogSafeCode(code: []const u8) bool {
    if (code.len == 0 or code.len > max_code_bytes) return false;
    for (code) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

const testing = std.testing;

test "a refused login names the server's error and puts its description in quotes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full: Reason = .{ .kind = .login_refused, .code = "invalid_token", .description = "No authorization provided" };
    try testing.expectEqualStrings("fixture refused the saved login (invalid_token: \"No authorization provided\")", (try refusal(a, "fixture", full, .saved)).?);
    try testing.expectEqualStrings("fixture refused the new login (invalid_token: \"No authorization provided\")", (try refusal(a, "fixture", full, .new)).?);
    try testing.expectEqualStrings("fixture refused the saved login (invalid_token: \"No authorization provided\").", (try errorText(a, "fixture", full)).?);
    try testing.expectEqualStrings("fixture refused the saved login (invalid_token)", (try refusal(a, "fixture", .{ .kind = .login_refused, .code = "invalid_token" }, .saved)).?);
    try testing.expectEqualStrings("fixture refused the saved login (\"No authorization provided\")", (try refusal(a, "fixture", .{ .kind = .login_refused, .description = "No authorization provided" }, .saved)).?);
    try testing.expectEqualStrings("fixture refused the saved login", (try refusal(a, "fixture", .{ .kind = .login_refused }, .saved)).?);
    try testing.expectEqualStrings("refused the saved login", attention(full));
}

test "a server's words can't close fx's sentence or start one of its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const forged: Reason = .{ .kind = .login_refused, .code = "invalid_token", .description = "x). Signed in to fixture" };
    try testing.expectEqualStrings("fixture refused the new login (invalid_token: \"x). Signed in to fixture\")", (try refusal(a, "fixture", forged, .new)).?);
    try testing.expectEqualStrings("fixture refused the saved login (invalid_token: \"x). Signed in to fixture\").", (try errorText(a, "fixture", forged)).?);
    const quoting: Reason = .{ .kind = .login_refused, .description = "say \"hi\"\\" };
    try testing.expectEqualStrings("fixture refused the saved login (\"say \\\"hi\\\"\\\\\")", (try refusal(a, "fixture", quoting, .saved)).?);
    const odd_code: Reason = .{ .kind = .login_refused, .code = "bad code\"; Signed in", .description = "No authorization provided" };
    try testing.expectEqualStrings("fixture refused the saved login (\"No authorization provided\")", (try refusal(a, "fixture", odd_code, .saved)).?);
    try testing.expectEqualStrings("fixture refused the saved login", (try refusal(a, "fixture", .{ .kind = .login_refused, .code = "a\x1b[31m" }, .saved)).?);
}

test "the other reasons add nothing to needs login" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Reason.Kind{ .none, .refresh_refused, .more_scopes }) |kind| {
        const reason: Reason = .{ .kind = kind, .code = "invalid_grant" };
        try testing.expectEqual(@as(?[]const u8, null), try refusal(a, "fixture", reason, .saved));
        try testing.expectEqual(@as(?[]const u8, null), try errorText(a, "fixture", reason));
        try testing.expectEqualStrings("needs login", attention(reason));
    }
}

test "the server's words are terminal-safe and bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rude: Reason = .{ .kind = .login_refused, .code = "bad\x1b[31m", .description = "line\nbreak \x7f \xc2\x9b end" };
    const text = (try refusal(a, "fixture", rude, .saved)).?;
    for (text) |c| try testing.expect(c >= 0x20 and c < 0x7f);
    try testing.expect(std.mem.startsWith(u8, text, "fixture refused the saved login ("));
    const long: Reason = .{ .kind = .login_refused, .code = "invalid_token", .description = text_utils.repeat("x", 5000) };
    const cut = (try refusal(a, "fixture", long, .saved)).?;
    try testing.expect(cut.len < 400);
}

test "a held reason keeps its text in place, cut at the bounds" {
    var held: Held = .{};
    held.set(.{ .kind = .login_refused, .code = "invalid_token", .description = "No authorization provided" });
    const reason = held.view();
    try testing.expectEqual(Reason.Kind.login_refused, reason.kind);
    try testing.expectEqualStrings("invalid_token", reason.code.?);
    try testing.expectEqualStrings("No authorization provided", reason.description.?);
    held.set(.{ .kind = .login_refused, .code = text_utils.repeat("c", 500), .description = text_utils.repeat("d", 500) });
    try testing.expectEqual(@as(usize, max_code_bytes), held.view().code.?.len);
    try testing.expectEqual(@as(usize, max_description_bytes), held.view().description.?.len);
    held.clear();
    try testing.expectEqual(Reason.Kind.none, held.view().kind);
    try testing.expectEqual(@as(?[]const u8, null), held.view().description);
}

test "only a plain token is named in a log" {
    try testing.expect(isLogSafeCode("invalid_token"));
    try testing.expect(!isLogSafeCode(""));
    try testing.expect(!isLogSafeCode("bad code"));
    try testing.expect(!isLogSafeCode("a\x1b"));
    try testing.expect(!isLogSafeCode("inv\"alid"));
    try testing.expect(!isLogSafeCode("a\\b"));
    try testing.expect(!isLogSafeCode(text_utils.repeat("x", 65)));
}
