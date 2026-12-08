const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

pub const max_fields = 32;
pub const max_key_bytes = 128;
pub const max_bytes = 16 * 1024;
pub const max_depth = 16;

pub const Error = Allocator.Error || error{
    InvalidRequestFields,
    ReservedRequestField,
    LimitExceeded,
};

pub const Field = struct {
    key: []const u8,
    value_json: []const u8,
};

pub const Fragment = struct {
    fields: []const Field = &.{},

    pub fn has(self: Fragment, key: []const u8) bool {
        for (self.fields) |field| {
            if (std.mem.eql(u8, field.key, key)) return true;
        }
        return false;
    }
};

pub fn parse(alloc: Allocator, value: std.json.Value, reserved: []const []const u8) Error!Fragment {
    return parseReporting(alloc, value, reserved, null);
}

pub fn parseReporting(alloc: Allocator, value: std.json.Value, reserved: []const []const u8, refused: ?*?[]const u8) Error!Fragment {
    if (value != .object) return error.InvalidRequestFields;
    if (value.object.count() > max_fields) return error.LimitExceeded;
    const fields = try alloc.alloc(Field, value.object.count());
    var initialized: usize = 0;
    errdefer {
        for (fields[0..initialized]) |field| {
            alloc.free(field.key);
            alloc.free(field.value_json);
        }
        alloc.free(fields);
    }
    var total: usize = 0;
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        if (refused) |slot| slot.* = key;
        if (key.len == 0) return error.InvalidRequestFields;
        if (key.len > max_key_bytes) return error.LimitExceeded;
        for (reserved) |name| {
            if (std.mem.eql(u8, key, name)) return error.ReservedRequestField;
        }
        if (!withinDepth(entry.value_ptr.*, max_depth)) return error.InvalidRequestFields;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        text_utils.writeJsonCompact(entry.value_ptr.*, &out.writer) catch return error.OutOfMemory;
        total += key.len + out.written().len;
        if (total > max_bytes) return error.LimitExceeded;
        const owned_key = try alloc.dupe(u8, key);
        errdefer alloc.free(owned_key);
        fields[initialized] = .{ .key = owned_key, .value_json = try out.toOwnedSlice() };
        initialized += 1;
        if (refused) |slot| slot.* = null;
    }
    return .{ .fields = fields };
}

fn withinDepth(value: std.json.Value, remaining: usize) bool {
    switch (value) {
        .object => |object| {
            if (remaining == 0) return false;
            for (object.values()) |child| {
                if (!withinDepth(child, remaining - 1)) return false;
            }
        },
        .array => |array| {
            if (remaining == 0) return false;
            for (array.items) |child| {
                if (!withinDepth(child, remaining - 1)) return false;
            }
        },
        .null, .bool, .integer, .float, .number_string, .string => {},
    }
    return true;
}

pub fn write(writer: *std.Io.Writer, request: Fragment, level: Fragment) std.Io.Writer.Error!void {
    for (request.fields) |field| {
        if (!level.has(field.key)) try writeField(writer, field);
    }
    for (level.fields) |field| try writeField(writer, field);
}

fn writeField(writer: *std.Io.Writer, field: Field) std.Io.Writer.Error!void {
    try writer.writeByte(',');
    try text_utils.writeJsonCompact(field.key, writer);
    try writer.writeByte(':');
    try writer.writeAll(field.value_json);
}
