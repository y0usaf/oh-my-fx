const std = @import("std");
const fmt_rt = @import("fmt_rt.zig");
const text_utils = @import("text_utils.zig");
const token_pass = @import("../gateway/token_pass.zig");

const Allocator = std.mem.Allocator;
const max_published_error_bytes: usize = 1024;
const max_recovery_diagnostic_bytes: usize = 600;

pub fn formatSchemaDiagnostic(alloc: Allocator, detail: []const u8) !?[]u8 {
    if (detail.len == 0) return null;

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch return null;
    defer parsed.deinit();

    const root = objectValue(parsed.value) orelse return null;
    const error_value = root.get("error") orelse return null;
    const error_object = objectValue(error_value) orelse return null;
    const message = stringField(error_object, "message");

    const param_path = if (error_object.get("param")) |param_value|
        try formatParamPath(alloc, param_value)
    else
        null;
    defer if (param_path) |path| alloc.free(path);

    const expected = stringField(error_object, "expected") orelse schemaKindAfter(message, "expected ");
    const received = stringField(error_object, "received") orelse schemaKindAfter(message, "received ");

    if (param_path == null and expected == null and received == null) return null;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var wrote = false;
    if (param_path) |path| {
        if (path.len > 0) {
            try out.writer.writeAll("path=");
            try appendSafeToken(&out.writer, path);
            wrote = true;
        }
    }
    if (expected) |kind| {
        if (kind.len > 0) {
            if (wrote) try out.writer.writeByte(' ');
            try out.writer.writeAll("expected=");
            try appendSafeToken(&out.writer, kind);
            wrote = true;
        }
    }
    if (received) |kind| {
        if (kind.len > 0) {
            if (wrote) try out.writer.writeByte(' ');
            try out.writer.writeAll("received=");
            try appendSafeToken(&out.writer, kind);
            wrote = true;
        }
    }
    if (!wrote) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

fn httpErrorTitle(status_code: u16) []const u8 {
    return if (status_code == 401 or status_code == 403) "API access denied" else "API request failed";
}

pub fn formatHttpErrorMessage(alloc: Allocator, status: std.http.Status, detail: []const u8) ![]u8 {
    const status_code = @backingInt(status);
    return formatHttpDiagnostic(alloc, status, detail, httpErrorTitle(status_code), max_published_error_bytes);
}

pub const HttpErrorNotice = struct {
    body: []u8,
    codes: []u8,

    pub fn deinit(self: HttpErrorNotice, alloc: Allocator) void {
        alloc.free(self.body);
        alloc.free(self.codes);
    }
};

pub fn formatHttpErrorNotice(alloc: Allocator, status: std.http.Status, detail: []const u8) !HttpErrorNotice {
    const status_code = @backingInt(status);
    var parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch null;
    defer if (parsed) |*value| value.deinit();

    const error_object = if (parsed) |value| errorObjectOf(value.value) else null;
    const fields = if (error_object) |object| errorCodeAndMessage(object) else null;
    const message = nonEmptyText(if (fields) |found| found.message else null);
    const code = if (fields) |found| found.code else null;
    const provider = if (error_object) |object| (stringField(object, "provider") orelse providerFromGatewayMessage(message)) else null;

    const title = httpErrorTitle(status_code);
    const body_source = message orelse (if (error_object == null and detail.len > 0) detail else title);
    var body = try sanitizeExternalText(alloc, body_source, max_published_error_bytes);
    errdefer alloc.free(body);
    if (status_code == 403) {
        if (message) |text| {
            if (token_pass.deniedCause(text)) |cause| {
                const with_rows = try fmt_rt.allocPrint(alloc, "{s}\n{s}", .{ body, token_pass.deniedActionRows(cause) });
                alloc.free(body);
                body = with_rows;
            }
        }
    }

    var codes_out: std.Io.Writer.Allocating = .init(alloc);
    errdefer codes_out.deinit();
    try fmt_rt.print(&codes_out.writer, "HTTP {d}", .{status_code});
    if (code) |text| try fmt_rt.print(&codes_out.writer, " · {s}", .{text});
    if (provider) |text| try fmt_rt.print(&codes_out.writer, " · Provider: {s}", .{text});
    const codes_raw = try codes_out.toOwnedSlice();
    defer alloc.free(codes_raw);
    const codes = try sanitizeExternalText(alloc, codes_raw, max_published_error_bytes);

    return .{ .body = body, .codes = codes };
}

fn errorObjectOf(root: std.json.Value) ?std.json.ObjectMap {
    const root_object = objectValue(root) orelse return null;
    const error_value = root_object.get("error") orelse return null;
    return objectValue(error_value);
}

const CodeAndMessage = struct { code: ?[]const u8, message: ?[]const u8 };

fn errorCodeAndMessage(error_object: std.json.ObjectMap) CodeAndMessage {
    const param_object = if (error_object.get("param")) |param_value| objectValue(param_value) else null;
    const code = stringField(error_object, "code") orelse
        stringField(error_object, "type") orelse
        if (param_object) |param| stringField(param, "name") else null;
    const message = nonEmptyText(stringField(error_object, "message")) orelse
        if (param_object) |param| nonEmptyText(stringField(param, "message")) else null;
    return .{ .code = code, .message = message };
}

fn nonEmptyText(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len > 0) value else null;
}

pub fn formatHttpRecoveryDiagnostic(alloc: Allocator, status: std.http.Status, detail: []const u8) ![]u8 {
    return formatHttpDiagnostic(alloc, status, detail, null, max_recovery_diagnostic_bytes);
}

const out_of_credits_codes = [_][]const u8{ "insufficient_quota", "credit_card_required" };

pub fn namesOutOfCredits(alloc: Allocator, detail: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch return false;
    defer parsed.deinit();
    const root = objectValue(parsed.value) orelse return false;
    const error_object = objectValue(root.get("error") orelse return false) orelse return false;
    const code = stringField(error_object, "code") orelse stringField(error_object, "type") orelse return false;
    for (out_of_credits_codes) |known| {
        if (std.mem.eql(u8, code, known)) return true;
    }
    return false;
}

const effort_update_refusal_type = "AI_UnsupportedFunctionalityError";
const effort_update_refusal_message = "Configuration updates are only supported by GPT-6 and later models";
const effort_update_refusal_functionality = "Message-level reasoningEffortUpdate";

pub fn refusesEffortUpdates(alloc: Allocator, detail: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch return false;
    defer parsed.deinit();
    const root = objectValue(parsed.value) orelse return false;
    const error_object = objectValue(root.get("error") orelse return false) orelse return false;
    const kind = stringField(error_object, "type") orelse return false;
    if (!std.mem.eql(u8, kind, effort_update_refusal_type)) return false;
    if (stringField(error_object, "message")) |message| {
        if (std.mem.eql(u8, message, effort_update_refusal_message)) return true;
    }
    const param = objectValue(error_object.get("param") orelse return false) orelse return false;
    const functionality = stringField(param, "functionality") orelse return false;
    return std.mem.eql(u8, functionality, effort_update_refusal_functionality);
}

fn formatHttpDiagnostic(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
    title: ?[]const u8,
    max_bytes: usize,
) ![]u8 {
    if (detail.len == 0) return alloc.print("HTTP {d}", .{@backingInt(status)});

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    defer parsed.deinit();

    const root = objectValue(parsed.value) orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const error_value = root.get("error") orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const error_object = objectValue(error_value) orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const fields = errorCodeAndMessage(error_object);
    const code = fields.code;
    const message = fields.message;
    const provider = stringField(error_object, "provider") orelse providerFromGatewayMessage(message);

    const raw = try formatParsedHttpMessage(
        alloc,
        title,
        @backingInt(status),
        provider,
        code,
        message,
    );
    defer alloc.free(raw);
    return sanitizeExternalText(alloc, raw, max_bytes);
}

fn formatParsedHttpMessage(
    alloc: Allocator,
    title: ?[]const u8,
    status_code: u16,
    provider: ?[]const u8,
    code: ?[]const u8,
    message: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    if (title) |title_text| {
        try out.writer.print("{s} · ", .{title_text});
    }
    try out.writer.print("HTTP {d}", .{status_code});

    if (provider) |provider_text| {
        try out.writer.print(" · Provider: {s}", .{provider_text});
    }
    if (code) |code_text| {
        try out.writer.print(" · {s}", .{code_text});
        if (message) |message_text| {
            if (!std.mem.eql(u8, code_text, message_text)) {
                try out.writer.print(": {s}", .{message_text});
            }
        }
    } else if (message) |message_text| {
        try out.writer.print(" · {s}", .{message_text});
    }
    if (status_code == 403) {
        if (message) |message_text| {
            if (token_pass.deniedCause(message_text)) |cause| {
                try out.writer.print(" · {s}", .{token_pass.deniedHint(cause)});
            }
        }
    }
    return out.toOwnedSlice();
}

fn formatFallbackBounded(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
    max_bytes: usize,
) ![]u8 {
    if (detail.len == 0) return alloc.print("HTTP {d}", .{@backingInt(status)});
    const raw = try alloc.print("HTTP {d}: {s}", .{ @backingInt(status), detail });
    defer alloc.free(raw);
    return sanitizeExternalText(alloc, raw, max_bytes);
}

fn sanitizeExternalText(alloc: Allocator, raw: []const u8, max_bytes: usize) ![]u8 {
    const masked = try text_utils.maskSecrets(alloc, raw);
    defer if (masked.ptr != raw.ptr) alloc.free(masked);

    const encoded = try text_utils.encodeTerminalSafe(alloc, masked, max_bytes);
    return encoded.bytes;
}

fn objectValue(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

const max_param_path_depth = 16;

fn formatParamPath(alloc: Allocator, value: std.json.Value) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (!try writeParamPath(&out.writer, value, 0)) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

fn writeParamPath(writer: *std.Io.Writer, value: std.json.Value, depth: usize) !bool {
    if (depth == max_param_path_depth) return false;
    switch (value) {
        .string => |text| {
            if (text.len == 0) return false;
            try appendSafeToken(writer, text);
            return true;
        },
        .array => |array| {
            if (array.items.len == 0) return false;
            for (array.items, 0..) |item, i| {
                if (i > 0) try writer.writeByte('.');
                switch (item) {
                    .string => |text| try appendSafeToken(writer, text),
                    .integer => |number| try writer.print("{d}", .{number}),
                    .number_string => |raw| try appendSafeToken(writer, raw),
                    .object => |object| {
                        if (object.get("path")) |path| {
                            if (!try writeParamPath(writer, path, depth + 1)) try writer.writeAll("object");
                        } else if (object.get("param")) |param| {
                            if (!try writeParamPath(writer, param, depth + 1)) try writer.writeAll("object");
                        } else {
                            try writer.writeAll("object");
                        }
                    },
                    else => try writer.writeAll(jsonKindName(item)),
                }
            }
            return true;
        },
        .object => |object| {
            if (object.get("path")) |path| return writeParamPath(writer, path, depth + 1);
            if (object.get("param")) |param| return writeParamPath(writer, param, depth + 1);
            return false;
        },
        else => return false,
    }
}

fn schemaKindAfter(message: ?[]const u8, marker: []const u8) ?[]const u8 {
    const text = message orelse return null;
    const marker_index = std.mem.find(u8, text, marker) orelse return null;
    var start = marker_index + marker.len;
    while (start < text.len and (text[start] == ' ' or text[start] == '\'' or text[start] == '"' or text[start] == '`')) : (start += 1) {}
    var end = start;
    while (end < text.len) : (end += 1) {
        switch (text[end]) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
            else => break,
        }
    }
    if (end == start) return null;
    return text[start..end];
}

fn appendSafeToken(writer: *std.Io.Writer, raw: []const u8) !void {
    var wrote = false;
    var last_was_underscore = false;
    for (raw) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '[', ']' => {
                try writer.writeByte(c);
                wrote = true;
                last_was_underscore = c == '_';
            },
            else => {
                if (!last_was_underscore) {
                    try writer.writeByte('_');
                    wrote = true;
                    last_was_underscore = true;
                }
            },
        }
    }
    if (!wrote) try writer.writeAll("unknown");
}

fn jsonKindName(value: std.json.Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "bool",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

fn providerFromGatewayMessage(message: ?[]const u8) ?[]const u8 {
    const text = message orelse return null;
    const marker = "Providers considered: ";
    const start = std.mem.find(u8, text, marker) orelse return null;
    const provider_text = trimBreakWhitespace(text[start + marker.len ..]);
    var end: usize = 0;
    while (end < provider_text.len) : (end += 1) {
        switch (provider_text[end]) {
            '.', '\n', '\r', '\t' => break,
            else => {},
        }
    }
    if (end == 0) return null;
    return provider_text[0..end];
}

fn trimBreakWhitespace(text: []const u8) []const u8 {
    var index: usize = 0;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return text[index..];
}
