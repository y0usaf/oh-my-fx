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
