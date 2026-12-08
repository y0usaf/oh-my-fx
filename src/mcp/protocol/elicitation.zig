const std = @import("std");
const wire = @import("wire.zig");
const mrtr = @import("mrtr.zig");
const elicitation_url = @import("elicitation_url.zig");
const core = @import("../core/elicitation.zig");

pub const Mode = core.Mode;
pub const Action = core.Action;

pub const max_fields = 32;

pub const Kind = enum { string, number, integer, boolean, choice, choices };
pub const Format = enum { none, email, uri, date, date_time };

pub const Field = struct {
    key: []const u8,
    kind: Kind,
    required: bool = false,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    default: ?[]const u8 = null,
    format: Format = .none,
    min: ?f64 = null,
    max: ?f64 = null,
    options: ?[]const u8 = null,
};

pub const Form = struct {
    fields: [max_fields]Field = undefined,
    count: u8 = 0,

    pub fn slice(f: *const Form) []const Field {
        return f.fields[0..f.count];
    }
};

pub const Request = struct {
    mode: Mode,
    message: []const u8,
    url: []const u8 = "",
    elicitation_id: ?[]const u8 = null,
};

pub const Error = error{Unreadable};

pub fn parse(params: []const u8, form: *Form) Error!Request {
    form.count = 0;
    var f: [5]?[]const u8 = undefined;
    wire.objectFields(params, &.{ "mode", "message", "requestedSchema", "url", "elicitationId" }, &f) catch return error.Unreadable;
    const message = f[1] orelse return error.Unreadable;
    if (message[0] != '"') return error.Unreadable;
    const mode: Mode = if (f[0]) |m|
        (if (isString(m, "form")) .form else if (isString(m, "url")) .url else return error.Unreadable)
    else
        .form;
    if (mode == .form) {
        try readSchema(f[2] orelse return error.Unreadable, form);
        return .{ .mode = .form, .message = message };
    }
    const url = wire.plainString(f[3] orelse return error.Unreadable) orelse return error.Unreadable;
    if (elicitation_url.classify(url) == .unreadable) return error.Unreadable;
    if (f[4]) |id| if (id[0] != '"') return error.Unreadable;
    return .{ .mode = .url, .message = message, .url = url, .elicitation_id = f[4] };
}

pub fn declared(capabilities: []const u8) core.Config {
    return .{
        .form = mrtr.supported(capabilities, .{ .key = "", .kind = .elicitation, .raw = "", .params = "{}" }),
        .url = mrtr.supported(capabilities, .{ .key = "", .kind = .elicitation, .raw = "", .params = "{\"mode\":\"url\"}" }),
    };
}

fn isString(raw: []const u8, value: []const u8) bool {
    return std.mem.eql(u8, wire.plainString(raw) orelse return false, value);
}

fn readSchema(schema: []const u8, form: *Form) Error!void {
    var s: [3]?[]const u8 = undefined;
    wire.objectFields(schema, &.{ "type", "properties", "required" }, &s) catch return error.Unreadable;
    if (!isString(s[0] orelse return error.Unreadable, "object")) return error.Unreadable;
    var properties: wire.Fields = undefined;
    properties.init(s[1] orelse return error.Unreadable) catch return error.Unreadable;
    while (properties.next() catch return error.Unreadable) |p| {
        if (form.count == max_fields) return error.Unreadable;
        for (form.slice()) |other| if (wire.sameString(other.key, p.key)) return error.Unreadable;
        form.fields[form.count] = try readField(p.key, p.value);
        form.count += 1;
    }
    if (s[2]) |required| {
        var names: wire.Elements = undefined;
        names.init(required) catch return error.Unreadable;
        while (names.next() catch return error.Unreadable) |name| {
            const field = for (form.fields[0..form.count]) |*field| {
                if (wire.sameString(field.key, name)) break field;
            } else return error.Unreadable;
            field.required = true;
        }
    }
}

const property_fields = [_][]const u8{ "type", "title", "description", "default", "enum", "oneOf", "format", "minLength", "maxLength", "minimum", "maximum", "items", "minItems", "maxItems" };

fn readField(key: []const u8, schema: []const u8) Error!Field {
    var p: [property_fields.len]?[]const u8 = undefined;
    wire.objectFields(schema, &property_fields, &p) catch return error.Unreadable;
    var field: Field = .{ .key = key, .kind = .string, .title = p[1], .description = p[2], .default = p[3] };
    if (field.title) |t| if (t[0] != '"') return error.Unreadable;
    if (field.description) |d| if (d[0] != '"') return error.Unreadable;
    const t = wire.plainString(p[0] orelse return error.Unreadable) orelse return error.Unreadable;
    if (std.mem.eql(u8, t, "string")) {
        if (p[4] orelse p[5]) |options| {
            field.kind = .choice;
            field.options = try readOptions(options, p[4] != null);
        } else {
            field.format = if (p[6]) |format| readFormat(format) else .none;
            field.min = try bound(p[7], true);
            field.max = try bound(p[8], true);
        }
    } else if (std.mem.eql(u8, t, "number") or std.mem.eql(u8, t, "integer")) {
        field.kind = if (t[0] == 'n') .number else .integer;
        field.min = try bound(p[9], false);
        field.max = try bound(p[10], false);
    } else if (std.mem.eql(u8, t, "boolean")) {
        field.kind = .boolean;
    } else if (std.mem.eql(u8, t, "array")) {
        var items: [3]?[]const u8 = undefined;
        wire.objectFields(p[11] orelse return error.Unreadable, &.{ "type", "enum", "anyOf" }, &items) catch return error.Unreadable;
        if (items[1] != null and !isString(items[0] orelse return error.Unreadable, "string")) return error.Unreadable;
        field.kind = .choices;
        field.options = try readOptions(items[1] orelse items[2] orelse return error.Unreadable, items[1] != null);
        field.min = try bound(p[12], true);
        field.max = try bound(p[13], true);
    } else return error.Unreadable;
    return field;
}

fn readOptions(options: []const u8, plain: bool) Error![]const u8 {
    var elements: wire.Elements = undefined;
    elements.init(options) catch return error.Unreadable;
    var count: usize = 0;
    while (elements.next() catch return error.Unreadable) |e| : (count += 1) {
        if (plain) {
            if (e[0] != '"') return error.Unreadable;
            continue;
        }
        var o: [2]?[]const u8 = undefined;
        wire.objectFields(e, &.{ "const", "title" }, &o) catch return error.Unreadable;
        if ((o[0] orelse return error.Unreadable)[0] != '"') return error.Unreadable;
        if (o[1]) |title| if (title[0] != '"') return error.Unreadable;
    }
    if (count == 0) return error.Unreadable;
    return options;
}

fn readFormat(raw: []const u8) Format {
    const name = wire.plainString(raw) orelse return .none;
    if (std.mem.eql(u8, name, "date-time")) return .date_time;
    return std.meta.stringToEnum(Format, name) orelse .none;
}

fn bound(raw: ?[]const u8, count: bool) Error!?f64 {
    const value = raw orelse return null;
    const x = std.fmt.parseFloat(f64, value) catch return error.Unreadable;
    if (!std.math.isFinite(x) or (count and (x < 0 or @trunc(x) != x))) return error.Unreadable;
    return x;
}

pub const Option = struct {
    value: []const u8,
    title: ?[]const u8,
};

pub const Options = struct {
    elements: wire.Elements,

    pub fn init(o: *Options, field: *const Field) wire.DecodeError!void {
        try o.elements.init(field.options.?);
    }

    pub fn next(o: *Options) ?Option {
        const e = (o.elements.next() catch return null) orelse return null;
        if (e[0] == '"') return .{ .value = e, .title = null };
        var f: [2]?[]const u8 = undefined;
        wire.objectFields(e, &.{ "const", "title" }, &f) catch return null;
        return .{ .value = f[0].?, .title = f[1] };
    }
};

pub fn writeDefaults(form: *const Form, out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.writeByte('{');
    var first = true;
    for (form.slice()) |f| if (f.default) |d| {
        if (!first) try out.writeByte(',');
        first = false;
        try out.writeAll(f.key);
        try out.writeByte(':');
        try out.writeAll(d);
    };
    try out.writeByte('}');
}

pub const Answer = struct { action: Action, content: ?[]const u8 = null };

pub const AnswerError = error{
    InvalidAnswer,
    InvalidContent,
};

pub fn check(mode: Mode, form: *const Form, answer: Answer) AnswerError!void {
    if ((answer.action == .accept and mode == .form) != (answer.content != null)) return error.InvalidAnswer;
    if (answer.content) |content| if (!validContent(form, content)) return error.InvalidContent;
}

pub fn readAnswer(mode: Mode, form: *const Form, raw: []const u8) AnswerError!Answer {
    var f: [2]?[]const u8 = undefined;
    wire.objectFields(raw, &.{ "action", "content" }, &f) catch return error.InvalidAnswer;
    const name = wire.plainString(f[0] orelse return error.InvalidAnswer) orelse return error.InvalidAnswer;
    const answer: Answer = .{ .action = std.meta.stringToEnum(Action, name) orelse return error.InvalidAnswer, .content = f[1] };
    try check(mode, form, answer);
    return answer;
}

pub fn writeAnswer(out: *std.Io.Writer, answer: Answer) std.Io.Writer.Error!void {
    try out.print("{{\"action\":\"{s}\"", .{@tagName(answer.action)});
    if (answer.content) |content| {
        try out.writeAll(",\"content\":");
        try out.writeAll(content);
    }
    try out.writeByte('}');
}

fn validContent(form: *const Form, content: []const u8) bool {
    var fields: wire.Fields = undefined;
    fields.init(content) catch return false;
    var seen: u32 = 0;
    while (fields.next() catch return false) |c| {
        const i = for (form.slice(), 0..) |f, i| {
            if (wire.sameString(f.key, c.key)) break i;
        } else return false;
        const bit = @as(u32, 1) << @intCast(i);
        if (seen & bit != 0 or !validValue(&form.fields[i], c.value)) return false;
        seen |= bit;
    }
    for (form.slice(), 0..) |f, i| {
        if (f.required and seen & (@as(u32, 1) << @intCast(i)) == 0) return false;
    }
    return true;
}

fn validValue(f: *const Field, value: []const u8) bool {
    switch (f.kind) {
        .boolean => return std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false"),
        .number, .integer => {
            if (value[0] != '-' and !std.ascii.isDigit(value[0])) return false;
            const x = std.fmt.parseFloat(f64, value) catch return false;
            if (f.kind == .integer and @trunc(x) != x) return false;
            return within(x, f.min, f.max);
        },
        .string => return value[0] == '"' and within(@floatFromInt(wire.codePointCount(value) orelse return false), f.min, f.max) and validFormat(f.format, value),
        .choice => return isOption(f, value),
        .choices => {
            var items: wire.Elements = undefined;
            items.init(value) catch return false;
            var count: usize = 0;
            while (items.next() catch return false) |item| : (count += 1) {
                if (!isOption(f, item)) return false;
            }
            return within(@floatFromInt(count), f.min, f.max);
        },
    }
}

fn within(x: f64, min: ?f64, max: ?f64) bool {
    return (min == null or x >= min.?) and (max == null or x <= max.?);
}

fn isOption(f: *const Field, value: []const u8) bool {
    if (value[0] != '"') return false;
    var options: Options = undefined;
    options.init(f) catch return false;
    while (options.next()) |o| if (wire.sameString(o.value, value)) return true;
    return false;
}

fn validFormat(format: Format, raw: []const u8) bool {
    if (format == .none) return true;
    const s = wire.plainString(raw) orelse return false;
    return switch (format) {
        .none => true,
        .email => email(s),
        .uri => uri(s),
        .date => date(s),
        .date_time => s.len > 10 and (s[10] == 'T' or s[10] == 't') and date(s[0..10]) and time(s[11..]),
    };
}

fn email(s: []const u8) bool {
    const at = std.mem.findScalar(u8, s, '@') orelse return false;
    return at > 0 and at + 1 < s.len and std.mem.findScalarPos(u8, s, at + 1, '@') == null and !elicitation_url.hasSpaceOrControl(s);
}

fn uri(s: []const u8) bool {
    const colon = std.mem.findScalar(u8, s, ':') orelse return false;
    if (colon == 0 or colon + 1 == s.len or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..colon]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    return !elicitation_url.hasSpaceOrControl(s);
}

fn date(s: []const u8) bool {
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return false;
    const y = digits(s[0..4]) orelse return false;
    const m = digits(s[5..7]) orelse return false;
    const d = digits(s[8..10]) orelse return false;
    if (m < 1 or m > 12 or d < 1) return false;
    const leap = y % 4 == 0 and (y % 100 != 0 or y % 400 == 0);
    const days = [12]u32{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return d <= days[m - 1];
}

fn time(s: []const u8) bool {
    if (s.len < 9 or s[2] != ':' or s[5] != ':') return false;
    if ((digits(s[0..2]) orelse 99) > 23 or (digits(s[3..5]) orelse 99) > 59 or (digits(s[6..8]) orelse 99) > 60) return false;
    var rest = s[8..];
    if (rest[0] == '.') {
        var i: usize = 1;
        while (i < rest.len and std.ascii.isDigit(rest[i])) i += 1;
        if (i == 1) return false;
        rest = rest[i..];
    }
    if (rest.len == 1) return rest[0] == 'Z' or rest[0] == 'z';
    return rest.len == 6 and (rest[0] == '+' or rest[0] == '-') and rest[3] == ':' and
        (digits(rest[1..3]) orelse 99) <= 23 and (digits(rest[4..6]) orelse 99) <= 59;
}

fn digits(s: []const u8) ?u32 {
    var x: u32 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        x = x * 10 + (c - '0');
    }
    return x;
}

const testing = std.testing;
