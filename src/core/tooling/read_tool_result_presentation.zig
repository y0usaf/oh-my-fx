const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const result_store = @import("../session/result_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const compactor = @import("../compactor/compactor.zig");
const json_depth = @import("../shared/json_depth.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_presentation = @import("tool_presentation.zig");
const toolbox = @import("toolbox.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const max_query_label_bytes = 60;

pub const max_escaped_handle_bytes = 1024;

const HandleNormalization = struct {
    trimmed: []const u8,
    suffix: []const u8,
};

pub fn classifyHandleNormalization(handle: []const u8) HandleNormalization {
    const trimmed = std.mem.trim(u8, handle, " \t\r\n");
    const suffix = if ((std.mem.startsWith(u8, trimmed, "result-") or result_store.isImageHandle(trimmed)) and
        std.mem.findScalar(u8, trimmed, '.') == null)
        ".txt"
    else
        "";
    return .{ .trimmed = trimmed, .suffix = suffix };
}

const RequestView = struct {
    kind: Kind,
    handle: []const u8 = "",
    query: []const u8 = "",

    const Kind = enum { range, query, images, record, history_search };
};

fn requestView(alloc: Allocator, args: std.json.ObjectMap) Allocator.Error!?RequestView {
    const object = (try tool_args.unwrapRequest(alloc, args)) orelse return null;
    if (object.get("search") != null) return .{ .kind = .history_search };
    const handle = switch (object.get("handle") orelse return null) {
        .string => |value| std.mem.trim(u8, value, " \t\r\n"),
        else => return null,
    };
    if (handle.len == 0) return null;
    const query = if (object.get("query")) |value| (if (value == .string) value.string else "") else "";
    const kind = handleKind(handle, query.len > 0);
    return .{ .kind = kind, .handle = handle, .query = if (kind == .query) query else "" };
}

fn handleKind(handle: []const u8, has_query: bool) RequestView.Kind {
    var record_buffer: compactor.RecordFileBuffer = undefined;
    if (compactor.recordFile(&record_buffer, handle) != null) return .record;
    if (result_store.isImageHandle(handle)) return .images;
    return if (has_query) .query else .range;
}

const PresentedRequest = struct {
    kind: RequestView.Kind,
    handle: []const u8,
};

const TextFields = struct {
    search: bool = false,
    has_handle: bool = false,
    handle: ?[]const u8 = null,
    has_query: bool = false,
    query_text: bool = false,
};

fn scanRequestText(request_text: []const u8, handle_buffer: *[max_escaped_handle_bytes]u8) ?PresentedRequest {
    if (json_depth.exceeds(request_text)) return null;
    var nesting: [512]u8 = undefined;
    var nesting_allocator = std.heap.FixedBufferAllocator.init(&nesting);
    var scanner = std.json.Scanner.initCompleteInput(nesting_allocator.allocator(), request_text);
    defer scanner.deinit();
    const fields = scanFields(&scanner, handle_buffer) catch return null;
    if (fields.search) return .{ .kind = .history_search, .handle = "" };
    const handle = std.mem.trim(u8, fields.handle orelse return null, " \t\r\n");
    if (handle.len == 0) return null;
    return .{ .kind = handleKind(handle, fields.query_text), .handle = handle };
}

const longest_field_name = "handle".len;

fn scanFields(scanner: *std.json.Scanner, handle_buffer: []u8) !TextFields {
    switch (try scanner.next()) {
        .object_begin => {},
        else => return error.NotObject,
    }
    var fields: TextFields = .{};
    while (true) {
        switch (try scanner.peekNextTokenType()) {
            .object_end => {
                _ = try scanner.next();
                break;
            },
            .string => {},
            else => return error.SyntaxError,
        }
        var name_buffer: [longest_field_name]u8 = undefined;
        const name = try readString(scanner, &name_buffer) orelse "";
        if (std.mem.eql(u8, name, "search")) {
            if (fields.search) return error.DuplicateField;
            fields.search = true;
            try scanner.skipValue();
        } else if (std.mem.eql(u8, name, "handle")) {
            if (fields.has_handle) return error.DuplicateField;
            fields.has_handle = true;
            fields.handle = switch (try scanner.peekNextTokenType()) {
                .string => try readString(scanner, handle_buffer),
                else => blk: {
                    try scanner.skipValue();
                    break :blk null;
                },
            };
        } else if (std.mem.eql(u8, name, "query")) {
            if (fields.has_query) return error.DuplicateField;
            fields.has_query = true;
            fields.query_text = switch (try scanner.peekNextTokenType()) {
                .string => try stringIsNotEmpty(scanner),
                else => blk: {
                    try scanner.skipValue();
                    break :blk false;
                },
            };
        } else {
            try scanner.skipValue();
        }
    }
    switch (try scanner.next()) {
        .end_of_document => {},
        else => return error.SyntaxError,
    }
    return fields;
}

fn readString(scanner: *std.json.Scanner, buffer: []u8) !?[]const u8 {
    var len: usize = 0;
    var fits = true;
    var escaped = false;
    while (true) switch (try scanner.next()) {
        .string => |last| {
            if (!escaped) return last;
            appendPiece(buffer, &len, &fits, last);
            return if (fits) buffer[0..len] else null;
        },
        .partial_string => |text| {
            escaped = true;
            appendPiece(buffer, &len, &fits, text);
        },
        inline .partial_string_escaped_1,
        .partial_string_escaped_2,
        .partial_string_escaped_3,
        .partial_string_escaped_4,
        => |bytes| {
            escaped = true;
            appendPiece(buffer, &len, &fits, &bytes);
        },
        else => return error.SyntaxError,
    };
}

fn appendPiece(buffer: []u8, len: *usize, fits: *bool, piece: []const u8) void {
    if (!fits.* or piece.len > buffer.len - len.*) {
        fits.* = false;
        return;
    }
    @memcpy(buffer[len.*..][0..piece.len], piece);
    len.* += piece.len;
}

fn stringIsNotEmpty(scanner: *std.json.Scanner) !bool {
    var escaped = false;
    while (true) switch (try scanner.next()) {
        .string => |last| return escaped or last.len > 0,
        .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => escaped = true,
        else => return error.SyntaxError,
    };
}

fn presentedRequest(args: std.json.ObjectMap, handle_buffer: *[max_escaped_handle_bytes]u8) ?PresentedRequest {
    if (args.get("request")) |request| {
        if (request == .string) return scanRequestText(request.string, handle_buffer);
    }
    var no_memory: [0]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&no_memory);
    const view = (requestView(fixed.allocator(), args) catch return null) orelse return null;
    return .{ .kind = view.kind, .handle = view.handle };
}

fn parseArguments(arguments_json: []const u8) Allocator.Error!?std.json.Parsed(std.json.Value) {
    const parsed = std.json.parseFromSlice(std.json.Value, tool_dispatch.presentation_scratch_allocator, arguments_json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (parsed.value != .object) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

fn outputNoun(handle: []const u8, command: []const u8, other: []const u8) []const u8 {
    return if (command_replay_store.isReplayHandle(handle)) command else other;
}

pub fn savedOutputNoun(handle: []const u8) []const u8 {
    return outputNoun(handle, "command", "saved");
}

pub const OpenedRecordId = struct {
    kind: Kind,
    id: []u8,

    pub const Kind = enum { turn, tool_call, compaction };
};

fn recordKind(letter: u8) OpenedRecordId.Kind {
    return switch (std.ascii.toUpper(letter)) {
        'M' => .turn,
        'T' => .tool_call,
        else => .compaction,
    };
}

fn recordNoun(kind: OpenedRecordId.Kind) []const u8 {
    return switch (kind) {
        .turn => "turn",
        .tool_call => "tool call",
        .compaction => "compaction",
    };
}

fn recordName(alloc: Allocator, handle: []const u8) Allocator.Error![]u8 {
    return fmt_rt.allocPrint(alloc, "{s} {c}{s}", .{ recordNoun(recordKind(handle[0])), std.ascii.toUpper(handle[0]), handle[1..] });
}

fn quotedQuery(alloc: Allocator, query: []const u8) Allocator.Error![]u8 {
    var encoded = try text_utils.encodeTerminalSafe(alloc, query, max_query_label_bytes);
    defer encoded.deinit(alloc);
    return fmt_rt.allocPrint(alloc, "\"{s}\"", .{encoded.bytes});
}

fn restoredHandle(alloc: Allocator, handle: []const u8) Allocator.Error![]u8 {
    const normalization = classifyHandleNormalization(handle);
    return std.mem.concat(alloc, u8, &.{ normalization.trimmed, normalization.suffix });
}

fn readPresentation(
    action_label: []const u8,
    completed_action_label: []const u8,
    label_arg_default: []const u8,
) tool_dispatch.CallPresentation {
    return .{
        .activity_kind = .read,
        .action_label = action_label,
        .completed_action_label = completed_action_label,
        .label_arg_kind = .none,
        .label_arg_default = label_arg_default,
    };
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    var handle_buffer: [max_escaped_handle_bytes]u8 = undefined;
    const request = presentedRequest(args, &handle_buffer) orelse return null;
    return switch (request.kind) {
        .range => readPresentation("Reading", "Read", outputNoun(request.handle, "more command output", "more output")),
        .query => readPresentation("Searching", "Searched", outputNoun(request.handle, "command output", "saved output")),
        .images => readPresentation("Reloading", "Reloaded", "saved images"),
        .record => readPresentation("Opening", "Opened", "earlier conversation"),
        .history_search => readPresentation("Searching", "Searched", "earlier conversation"),
    };
}

pub fn requestedHandle(alloc: Allocator, arguments_json: []const u8) Allocator.Error!?[]u8 {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    switch (view.kind) {
        .record, .history_search => return null,
        .range, .query, .images => {},
    }
    return try restoredHandle(alloc, view.handle);
}

pub fn rangeReadHandle(alloc: Allocator, arguments_json: []const u8) Allocator.Error!?[]u8 {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    if (view.kind != .range) return null;
    return try restoredHandle(alloc, view.handle);
}

pub const OutputSearch = struct {
    handle: []u8,
    quoted_query: []u8,

    pub fn deinit(self: OutputSearch, alloc: Allocator) void {
        alloc.free(self.handle);
        alloc.free(self.quoted_query);
    }
};

pub fn outputSearch(alloc: Allocator, arguments_json: []const u8) Allocator.Error!?OutputSearch {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    if (view.kind != .query) return null;
    const handle = try restoredHandle(alloc, view.handle);
    errdefer alloc.free(handle);
    return .{ .handle = handle, .quoted_query = try quotedQuery(alloc, view.query) };
}

pub fn openedRecordId(alloc: Allocator, arguments_json: []const u8) Allocator.Error!?OpenedRecordId {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    if (view.kind != .record) return null;
    return .{ .kind = recordKind(view.handle[0]), .id = try std.ascii.allocUpperString(alloc, view.handle) };
}

pub fn displayTarget(
    alloc: Allocator,
    arguments_json: []const u8,
    source: ?[]const u8,
) Allocator.Error!?[]u8 {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    switch (view.kind) {
        .range => {
            const name = source orelse return null;
            return try fmt_rt.allocPrint(alloc, "more output from {s}", .{name});
        },
        .query => {
            const query = try quotedQuery(alloc, view.query);
            defer alloc.free(query);
            return try fmt_rt.allocPrint(alloc, "{s} output for {s}", .{ source orelse savedOutputNoun(view.handle), query });
        },
        .record => {
            const name = try recordName(alloc, view.handle);
            defer alloc.free(name);
            return try fmt_rt.allocPrint(alloc, "earlier {s}", .{name});
        },
        .images, .history_search => return null,
    }
}

const NamingArgument = struct { tool: []const u8, kind: types.OpenedRecord.Kind, field: []const u8 };

const naming_arguments = [_]NamingArgument{
    .{ .tool = "read_file", .kind = .read, .field = "path" },
    .{ .tool = "grep_files", .kind = .search, .field = "pattern" },
    .{ .tool = "glob_files", .kind = .search, .field = "pattern" },
    .{ .tool = "shell", .kind = .run, .field = "command" },
    .{ .tool = "web_fetch", .kind = .fetch, .field = "url" },
    .{ .tool = "edit_file", .kind = .edit, .field = "path" },
    .{ .tool = "write_file", .kind = .write, .field = "path" },
};

pub fn openedRecord(arena: Allocator, head: []const u8) Allocator.Error!?types.OpenedRecord {
    const call = compactor.recordedToolCall(head) orelse return null;
    var parsed = (try parseArguments(call.arguments)) orelse return null;
    defer parsed.deinit();
    const args = (try tool_args.unwrapRequest(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    const record = namedCall(call.tool, args) orelse return null;
    return .{ .kind = record.kind, .target = try arena.dupe(u8, record.target) };
}

fn namedCall(tool: []const u8, args: std.json.ObjectMap) ?types.OpenedRecord {
    if (types.isMcpToolName(tool)) return withTarget(.mcp, tool);
    if (toolbox.isCall(tool)) {
        const run = tool_args.optionalStringArg(args, "run") orelse return null;
        if (types.isMcpToolName(run)) return withTarget(.mcp, run);
        const inner = args.get("arguments") orelse return null;
        if (inner != .object or toolbox.isCall(run)) return null;
        return namedCall(run, inner.object);
    }
    const naming = namingArgument(tool) orelse return null;
    return withTarget(naming.kind, tool_args.optionalStringArg(args, naming.field) orelse return null);
}

fn namingArgument(tool: []const u8) ?NamingArgument {
    if (tool_presentation.isWebSearchName(tool)) return .{ .tool = tool, .kind = .search, .field = "query" };
    for (naming_arguments) |naming| if (std.mem.eql(u8, tool, naming.tool)) return naming;
    return null;
}

fn withTarget(kind: types.OpenedRecord.Kind, raw: []const u8) ?types.OpenedRecord {
    const target = std.mem.trim(u8, raw, " \t\r\n");
    if (!types.OpenedRecord.validTarget(target)) return null;
    return .{ .kind = kind, .target = target };
}
