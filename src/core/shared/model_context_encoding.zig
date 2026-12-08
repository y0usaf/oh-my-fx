const std = @import("std");
const text_utils = @import("text_utils.zig");

pub fn writeScalar(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    var index: usize = 0;
    while (index < value.len) {
        if (std.mem.startsWith(u8, value[index..], "\xc2\x85")) {
            try writer.writeAll("&#x85;");
            index += 2;
            continue;
        }
        if (std.mem.startsWith(u8, value[index..], "\xe2\x80\xa8")) {
            try writer.writeAll("&#x2028;");
            index += 3;
            continue;
        }
        if (std.mem.startsWith(u8, value[index..], "\xe2\x80\xa9")) {
            try writer.writeAll("&#x2029;");
            index += 3;
            continue;
        }

        const byte = value[index];
        switch (byte) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            0x00...0x1f, 0x7f => try writer.print("&#x{x:0>2};", .{byte}),
            else => try writer.writeByte(byte),
        }
        index += 1;
    }
}

pub fn scalar(value: []const u8) Scalar {
    return .{ .value = value };
}

pub const Scalar = struct {
    value: []const u8,

    pub fn format(self: Scalar, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writeScalar(writer, self.value);
    }
};

pub const ModelAndDisplay = struct {
    model: []u8,
    display: ?[]u8 = null,

    pub fn deinit(self: ModelAndDisplay, alloc: std.mem.Allocator) void {
        alloc.free(self.model);
        if (self.display) |value| alloc.free(value);
    }
};

const PlainScalar = struct {
    value: []const u8,

    pub fn format(self: PlainScalar, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{f}", .{text_utils.terminalSafe(self.value)});
    }
};

fn PlainArgsType(comptime Args: type) type {
    const info = @typeInfo(Args).@"struct";
    var field_types: [info.field_types.len]type = undefined;
    for (info.field_types, 0..) |field_type, i| {
        field_types[i] = if (field_type == Scalar) PlainScalar else field_type;
    }
    return @Tuple(&field_types);
}

fn plainArgs(args: anytype) PlainArgsType(@TypeOf(args)) {
    const info = @typeInfo(@TypeOf(args)).@"struct";
    var out: PlainArgsType(@TypeOf(args)) = undefined;
    inline for (info.field_names, info.field_types, 0..) |name, field_type, i| {
        const value = @field(args, name);
        out[i] = if (field_type == Scalar) .{ .value = value.value } else value;
    }
    return out;
}

pub fn formatModelAndDisplay(
    alloc: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) std.mem.Allocator.Error!ModelAndDisplay {
    const model = try alloc.print(fmt, args);
    errdefer alloc.free(model);
    const display = try alloc.print(fmt, plainArgs(args));
    if (std.mem.eql(u8, display, model)) {
        alloc.free(display);
        return .{ .model = model, .display = null };
    }
    return .{ .model = model, .display = display };
}

pub fn scalarAlloc(alloc: std.mem.Allocator, value: []const u8) ![]u8 {
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeScalar(&encoded.writer, value);
    return try encoded.toOwnedSlice();
}

pub fn writeJsonScalar(alloc: std.mem.Allocator, writer: *std.Io.Writer, value: []const u8) !void {
    const encoded = try scalarAlloc(alloc, value);
    defer alloc.free(encoded);
    try text_utils.writeJsonCompact(encoded, writer);
}

pub fn decodeScalarAlloc(alloc: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < value.len) {
        if (value[index] == '&') {
            if (decodeEntity(value[index..])) |entity| {
                try out.appendSlice(alloc, entity.text);
                index += entity.len;
                continue;
            }
        }
        try out.append(alloc, value[index]);
        index += 1;
    }
    return out.toOwnedSlice(alloc);
}

const DecodedEntity = struct {
    text: []const u8,
    len: usize,
};

fn decodeEntity(text: []const u8) ?DecodedEntity {
    const named = [_]struct { entity: []const u8, text: []const u8 }{
        .{ .entity = "&amp;", .text = "&" },
        .{ .entity = "&lt;", .text = "<" },
        .{ .entity = "&gt;", .text = ">" },
        .{ .entity = "&quot;", .text = "\"" },
    };
    for (named) |item| {
        if (std.mem.startsWith(u8, text, item.entity)) return .{ .text = item.text, .len = item.entity.len };
    }
    if (!std.mem.startsWith(u8, text, "&#x")) return null;
    const end = std.mem.findScalar(u8, text[0..@min(text.len, 9)], ';') orelse return null;
    const digits = text[3..end];
    const decoded: []const u8 = if (std.mem.eql(u8, digits, "85"))
        "\xc2\x85"
    else if (std.mem.eql(u8, digits, "2028"))
        "\xe2\x80\xa8"
    else if (std.mem.eql(u8, digits, "2029"))
        "\xe2\x80\xa9"
    else if (digits.len == 2) blk: {
        const code = std.fmt.parseInt(u8, digits, 16) catch return null;
        if (code > 0x1f and code != 0x7f) return null;
        break :blk control_bytes[code .. code + 1];
    } else return null;
    return .{ .text = decoded, .len = end + 1 };
}

const control_bytes: [0x80]u8 = blk: {
    var bytes: [0x80]u8 = undefined;
    for (&bytes, 0..) |*byte, value| byte.* = @intCast(value);
    break :blk bytes;
};

pub const scoped_rules_tag = "scoped-rules";
pub const context_update_tag = "fx-context-update";
pub const skill_used_tag = "fx-skill-used";
const carried_tags = [_][]const u8{ scoped_rules_tag, context_update_tag, skill_used_tag };
const escaped_open = "&lt;";

fn carriedTagAt(text: []const u8, at: usize) bool {
    if (text[at] != '<') return false;
    return carriedNameAt(text, if (at + 1 < text.len and text[at + 1] == '/') at + 2 else at + 1);
}

fn carriedNameAt(text: []const u8, name_start: usize) bool {
    for (carried_tags) |tag| {
        if (text.len -| name_start >= tag.len and std.ascii.eqlIgnoreCase(text[name_start..][0..tag.len], tag)) return true;
    }
    return false;
}

pub fn hasCarriedTag(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, text, from, '<')) |at| {
        from = at + 1;
        if (carriedTagAt(text, at)) return true;
    }
    return false;
}

pub fn writeCarriedEscaped(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var copied: usize = 0;
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, text, from, '<')) |at| {
        from = at + 1;
        if (!carriedTagAt(text, at)) continue;
        try writer.writeAll(text[copied..at]);
        try writer.writeAll(escaped_open);
        copied = at + 1;
    }
    try writer.writeAll(text[copied..]);
}

pub fn escapeCarried(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (!hasCarriedTag(text)) return text;
    var out: std.Io.Writer.Allocating = try .initCapacity(arena, text.len + 16);
    writeCarriedEscaped(&out.writer, text) catch return error.OutOfMemory;
    return out.written();
}

pub fn unescapeCarried(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var copied: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, escaped_open)) |at| {
        from = at + escaped_open.len;
        const name_start = if (from < text.len and text[from] == '/') from + 1 else from;
        if (!carriedNameAt(text, name_start)) continue;
        try out.appendSlice(alloc, text[copied..at]);
        try out.append(alloc, '<');
        copied = from;
    }
    if (copied == 0) return null;
    try out.appendSlice(alloc, text[copied..]);
    return try out.toOwnedSlice(alloc);
}
