const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const transport = @import("transport.zig");

const Allocator = std.mem.Allocator;

pub const ParseError = Allocator.Error || error{BadReply};

pub fn parseRoot(arena: Allocator, bytes: []const u8) ParseError!std.json.Value {
    if (bytes.len > transport.max_response_bytes) return error.BadReply;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadReply,
    };
}

pub fn objectOf(value: std.json.Value) ParseError!std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => error.BadReply,
    };
}

pub fn requiredText(arena: Allocator, value: ?std.json.Value, max: usize) ParseError![]const u8 {
    var ignored: Problem = .{};
    return textField(arena, value, "", max, &ignored);
}

pub const Problem = struct {
    field: []const u8 = "",
    reason: Reason = .shape,

    pub const Reason = enum { not_json, not_object, missing, not_integer, not_text, empty, too_long, out_of_range, dot_segment, shape };

    pub fn fail(self: *Problem, field: []const u8, reason: Reason) ParseError {
        self.* = .{ .field = field, .reason = reason };
        return error.BadReply;
    }

    pub fn describe(self: Problem, alloc: Allocator) Allocator.Error![]u8 {
        return switch (self.reason) {
            .not_json => alloc.dupe(u8, "the body is not JSON"),
            .not_object => fmt_rt.allocPrint(alloc, "{s} is not an object", .{self.field}),
            .missing => fmt_rt.allocPrint(alloc, "{s} is missing", .{self.field}),
            .not_integer => fmt_rt.allocPrint(alloc, "{s} is not an integer", .{self.field}),
            .not_text => fmt_rt.allocPrint(alloc, "{s} is not a string", .{self.field}),
            .empty => fmt_rt.allocPrint(alloc, "{s} is empty", .{self.field}),
            .too_long => fmt_rt.allocPrint(alloc, "{s} is too long", .{self.field}),
            .out_of_range => fmt_rt.allocPrint(alloc, "{s} is out of range", .{self.field}),
            .dot_segment => fmt_rt.allocPrint(alloc, "{s} is . or ..", .{self.field}),
            .shape => alloc.dupe(u8, "the body does not have the expected shape"),
        };
    }
};

pub fn rootOf(arena: Allocator, bytes: []const u8, problem: *Problem) ParseError!std.json.ObjectMap {
    const root = parseRoot(arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadReply => problem.fail("the body", .not_json),
    };
    return switch (root) {
        .object => |object| object,
        else => problem.fail("the body", .not_object),
    };
}

pub fn objectField(value: ?std.json.Value, field: []const u8, problem: *Problem) ParseError!std.json.ObjectMap {
    const found = value orelse return problem.fail(field, .missing);
    return switch (found) {
        .object => |object| object,
        else => problem.fail(field, .not_object),
    };
}

pub fn integerField(value: ?std.json.Value, field: []const u8, problem: *Problem) ParseError!i64 {
    const found = value orelse return problem.fail(field, .missing);
    return switch (found) {
        .integer => |integer| integer,
        else => problem.fail(field, .not_integer),
    };
}

pub fn textField(arena: Allocator, value: ?std.json.Value, field: []const u8, max: usize, problem: *Problem) ParseError![]const u8 {
    const found = value orelse return problem.fail(field, .missing);
    const text = switch (found) {
        .string => |string| string,
        else => return problem.fail(field, .not_text),
    };
    if (text.len == 0) return problem.fail(field, .empty);
    if (text.len > max) return problem.fail(field, .too_long);
    return arena.dupe(u8, text);
}
