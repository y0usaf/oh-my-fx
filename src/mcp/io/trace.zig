const std = @import("std");

pub const format_version = 1;

pub const enabled = @import("builtin").is_test or
    (@hasDecl(@import("root"), "mcpv2_trace") and @import("root").mcpv2_trace);

pub inline fn on(writer: ?*Writer) ?*Writer {
    if (!enabled) return null;
    return writer;
}

pub const Value = union(enum) {
    int: i64,
    boolean: bool,
    string: []const u8,
};

pub const Field = struct {
    name: []const u8,
    value: Value,
};

pub const Step = struct {
    machine: []const u8,
    instance: []const u8,
    event: []const u8,
    from: []const u8,
    to: []const u8,
    effects: []const []const u8 = &.{},
    data: []const Field = &.{},
};

pub const Writer = struct {
    out: *std.Io.Writer,
    next_seq: u64 = 1,
    parent: ?*Writer = null,
    prefix: []const u8 = "",

    pub fn init(out: *std.Io.Writer) Writer {
        return .{ .out = out };
    }

    pub fn child(parent: *Writer, prefix: []const u8) Writer {
        return .{ .out = parent.out, .parent = parent, .prefix = prefix };
    }

    pub fn write(self: *Writer, step: Step) std.Io.Writer.Error!void {
        if (self.parent) |parent| {
            var buffer: [256]u8 = undefined;
            var named = step;
            named.instance = std.mem.print(&buffer, "{s}.{s}", .{ self.prefix, step.instance }) catch return error.WriteFailed;
            return parent.write(named);
        }
        const w = self.out;
        try w.print("{{\"v\":{d},\"seq\":{d},\"machine\":", .{ format_version, self.next_seq });
        try writeString(w, step.machine);
        try w.writeAll(",\"inst\":");
        try writeString(w, step.instance);
        try w.writeAll(",\"event\":");
        try writeString(w, step.event);
        try w.writeAll(",\"from\":");
        try writeString(w, step.from);
        try w.writeAll(",\"to\":");
        try writeString(w, step.to);
        try w.writeAll(",\"effects\":[");
        for (step.effects, 0..) |effect, index| {
            if (index > 0) try w.writeByte(',');
            try writeString(w, effect);
        }
        try w.writeAll("],\"data\":{");
        for (step.data, 0..) |field, index| {
            if (index > 0) try w.writeByte(',');
            try writeString(w, field.name);
            try w.writeByte(':');
            switch (field.value) {
                .int => |n| try w.print("{d}", .{n}),
                .boolean => |b| try w.writeAll(if (b) "true" else "false"),
                .string => |s| try writeString(w, s),
            }
        }
        try w.writeAll("}}\n");
        self.next_seq += 1;
    }
};

fn writeString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try std.json.Stringify.value(s, .{}, w);
}
