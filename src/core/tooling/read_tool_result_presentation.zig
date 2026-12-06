const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const result_store = @import("../session/result_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const compactor = @import("../compactor/compactor.zig");
const json_depth = @import("../shared/json_depth.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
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

test "a reopened record names its saved call by the argument that names it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { head: []const u8, kind: ?types.OpenedRecord.Kind, target: []const u8 = "" };
    const call_head = "Call ID: call-1\n\nArguments:\n";
    const cases = [_]Case{
        .{ .head = "T51 read_file: src/client.rs\n" ++ call_head ++ "{\"path\":\"src/client.rs\",\"start_line\":4}\n\nResult:\nfn main", .kind = .read, .target = "src/client.rs" },
        .{ .head = "T7 grep_files: ws.ping src\n" ++ call_head ++ "{\"pattern\":\"ws.ping\",\"path\":\"src\"}\n\nResult:\n", .kind = .search, .target = "ws.ping" },
        .{ .head = "T8 glob_files: **/*.rs\n" ++ call_head ++ "{\"pattern\":\"**/*.rs\"}\n\nResult:\n", .kind = .search, .target = "**/*.rs" },
        .{ .head = "T8 web_search: zig 0.17\n" ++ call_head ++ "{\"query\":\"zig 0.17\"}\n\nResult:\n", .kind = .search, .target = "zig 0.17" },
        .{ .head = "T9 shell: run git log /repo\n" ++ call_head ++ "{\"action\":\"run\",\"command\":\"git log\",\"cwd\":\"/repo\"}\n\nResult:\n", .kind = .run, .target = "git log" },
        .{ .head = "T9 shell: run git log\n" ++ call_head ++ "{\"request\":{\"action\":\"run\",\"command\":\" git log \"}}\n\nResult:\n", .kind = .run, .target = "git log" },
        .{ .head = "T10 web_fetch: https://example.com/a\n" ++ call_head ++ "{\"url\":\"https://example.com/a\"}\n\nResult:\n", .kind = .fetch, .target = "https://example.com/a" },
        .{ .head = "T11 edit_file: src/a.rs x y\n" ++ call_head ++ "{\"path\":\"src/a.rs\",\"old_string\":\"x\",\"new_string\":\"y\"}\n\nResult:\n", .kind = .edit, .target = "src/a.rs" },
        .{ .head = "T12 write_file: src/b.rs\n" ++ call_head ++ "{\"path\":\"src/b.rs\",\"content\":\"z\"}\n\nResult:\n", .kind = .write, .target = "src/b.rs" },
        .{ .head = "T13 mcp_slack_read_thread: C1\n" ++ call_head ++ "{\"channel\":\"C1\"}\n\nResult:\n", .kind = .mcp, .target = "mcp_slack_read_thread" },
        .{ .head = "T14 toolbox: mcp_slack_read_thread C1\n" ++ call_head ++ "{\"run\":\"mcp_slack_read_thread\",\"arguments\":{\"channel\":\"C1\"}}\n\nResult:\n", .kind = .mcp, .target = "mcp_slack_read_thread" },
        .{ .head = "T15 toolbox: web_fetch https://example.com\n" ++ call_head ++ "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://example.com\"}}\n\nResult:\n", .kind = .fetch, .target = "https://example.com" },
        .{ .head = "T16 toolbox: notes\n" ++ call_head ++ "{\"open\":\"notes\"}\n\nResult:\n", .kind = null },
        .{ .head = "T17 subagent: message scout\n" ++ call_head ++ "{\"action\":\"message\",\"agent\":\"scout\"}\n\nResult:\n", .kind = null },
        .{ .head = "T18 shell: stop s1\n" ++ call_head ++ "{\"action\":\"stop\",\"session_id\":\"s1\"}\n\nResult:\n", .kind = null },
        .{ .head = "T19 read_file: \n" ++ call_head ++ "{\"path\":\"  \"}\n\nResult:\n", .kind = null },
        .{ .head = "T20 read_file: x\n" ++ call_head ++ "{\"path\":\"" ++ text_utils.repeat("a", types.OpenedRecord.max_target_bytes + 1) ++ "\"}\n\nResult:\n", .kind = null },
        .{ .head = "T21 read_file: x\n" ++ call_head ++ "not json\n\nResult:\n", .kind = null },
        .{ .head = "T22 read_file: x\n" ++ call_head ++ "{\"path\":\"src/cl", .kind = null },
        .{ .head = "M3 turn: hello\nUser 3:\nhello\n", .kind = null },
        .{ .head = "L2 earlier compaction, through turn M9 and tool call T31\n", .kind = null },
    };
    for (cases) |case| {
        const record = try openedRecord(arena, case.head);
        if (case.kind) |kind| {
            try std.testing.expectEqual(kind, record.?.kind);
            try std.testing.expectEqualStrings(case.target, record.?.target);
        } else {
            try std.testing.expect(record == null);
        }
    }
}

test "a reopened record names a provider's web search by its query, as the search's own row does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call_head = "Call ID: call-1\n\nArguments:\n";
    for ([_][]const u8{ "exa_search", "perplexity_search", "parallel_search", "web_search_preview", "google_search" }) |tool| {
        const direct = try std.mem.concat(arena, u8, &.{ "T3 ", tool, ": zig 0.17\n", call_head, "{\"query\":\"zig 0.17\"}\n\nResult:\n" });
        const through_toolbox = try std.mem.concat(arena, u8, &.{ "T4 toolbox: ", tool, " zig 0.17\n", call_head, "{\"run\":\"", tool, "\",\"arguments\":{\"query\":\"zig 0.17\"}}\n\nResult:\n" });
        for ([_][]const u8{ direct, through_toolbox }) |head| {
            errdefer std.debug.print("head: {s}\n", .{head});
            const record = (try openedRecord(arena, head)) orelse return error.TestExpectedRecord;
            try std.testing.expectEqual(types.OpenedRecord.Kind.search, record.kind);
            try std.testing.expectEqualStrings("zig 0.17", record.target);
        }
    }
}

fn expectPresentation(arguments_json: []const u8, action_label: []const u8, completed_action_label: []const u8, label_arg_default: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, arguments_json, .{});
    defer parsed.deinit();
    const resolved = presentation(parsed.value.object) orelse return error.TestExpectedPresentation;
    try std.testing.expectEqual(tool_dispatch.LabelArgKind.none, resolved.label_arg_kind);
    try std.testing.expectEqualStrings(action_label, resolved.action_label);
    try std.testing.expectEqualStrings(completed_action_label, resolved.completed_action_label);
    try std.testing.expectEqualStrings(label_arg_default, resolved.label_arg_default);
}

fn expectDisplayTarget(arguments_json: []const u8, source: ?[]const u8, expected: ?[]const u8) !void {
    const alloc = std.testing.allocator;
    const target = try displayTarget(alloc, arguments_json, source);
    defer if (target) |value| alloc.free(value);
    if (expected) |text| {
        try std.testing.expectEqualStrings(text, target orelse return error.TestExpectedDisplayTarget);
    } else {
        try std.testing.expect(target == null);
    }
}

test "read_tool_result rows name what each request reads" {
    const replay = "fx-command-replay-0123.bin";
    try expectPresentation("{\"request\":{\"handle\":\"" ++ replay ++ "\"}}", "Reading", "Read", "more command output");
    try expectPresentation("{\"handle\":\"result-x.txt\",\"start_byte\":9}", "Reading", "Read", "more output");
    try expectPresentation("{\"request\":{\"handle\":\"" ++ replay ++ "\",\"query\":\"error:\"}}", "Searching", "Searched", "command output");
    try expectPresentation("{\"handle\":\"result-x\",\"query\":\"error:\"}", "Searching", "Searched", "saved output");
    try expectPresentation("{\"handle\":\"result-x\",\"query\":\"\"}", "Reading", "Read", "more output");
    try expectPresentation("{\"request\":{\"handle\":\"image-result-abc\"}}", "Reloading", "Reloaded", "saved images");
    try expectPresentation("{\"request\":{\"handle\":\" t5 \"}}", "Opening", "Opened", "earlier conversation");
    try expectPresentation("{\"request\":{\"search\":[\"retry budget\"]}}", "Searching", "Searched", "earlier conversation");

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"request\":\"handle\"}", .{});
    defer parsed.deinit();
    try std.testing.expect(presentation(parsed.value.object) == null);
}

test "read_tool_result display targets name the source, query, and record" {
    const replay = "fx-command-replay-0123.bin";
    try expectDisplayTarget("{\"request\":{\"handle\":\"" ++ replay ++ "\"}}", "zig build test", "more output from zig build test");
    try expectDisplayTarget("{\"request\":{\"handle\":\"" ++ replay ++ "\"}}", null, null);
    try expectDisplayTarget(
        "{\"request\":{\"handle\":\"" ++ replay ++ "\",\"query\":\"error:\"}}",
        "zig build test",
        "zig build test output for \"error:\"",
    );
    try expectDisplayTarget("{\"request\":{\"handle\":\"" ++ replay ++ "\",\"query\":\"error:\"}}", null, "command output for \"error:\"");
    try expectDisplayTarget("{\"handle\":\"result-x\",\"query\":\"needle\"}", null, "saved output for \"needle\"");
    try expectDisplayTarget("{\"request\":{\"handle\":\"t5\"}}", "ignored", "earlier tool call T5");
    try expectDisplayTarget("{\"request\":{\"handle\":\"M12\"}}", null, "earlier turn M12");
    try expectDisplayTarget("{\"request\":{\"handle\":\"l2\"}}", null, "earlier compaction L2");
    try expectDisplayTarget("{\"request\":{\"handle\":\"image-result-abc\"}}", "vision", null);
    try expectDisplayTarget("{\"request\":{\"search\":\"retry\"}}", null, null);
    try expectDisplayTarget("not json", "zig build test", null);
}

test "read_tool_result searches and record opens give the parts a short row names" {
    const alloc = std.testing.allocator;
    const search = (try outputSearch(alloc, "{\"request\":{\"handle\":\" result-x \",\"query\":\"npx\"}}")).?;
    defer search.deinit(alloc);
    try std.testing.expectEqualStrings("result-x.txt", search.handle);
    try std.testing.expectEqualStrings("\"npx\"", search.quoted_query);
    const target = (try displayTarget(alloc, "{\"handle\":\"result-x\",\"query\":\"npx\"}", "github.com")).?;
    defer alloc.free(target);
    try std.testing.expect(std.mem.endsWith(u8, target, search.quoted_query));
    try std.testing.expect(try outputSearch(alloc, "{\"handle\":\"result-x\",\"start_byte\":9}") == null);
    try std.testing.expect(try outputSearch(alloc, "{\"handle\":\"T5\",\"query\":\"x\"}") == null);
    try std.testing.expectEqualStrings("command", savedOutputNoun("fx-command-replay-0123.bin"));
    try std.testing.expectEqualStrings("saved", savedOutputNoun("result-x.txt"));

    const Case = struct { arguments_json: []const u8, kind: OpenedRecordId.Kind, id: []const u8 };
    for ([_]Case{
        .{ .arguments_json = "{\"request\":{\"handle\":\"t5\"}}", .kind = .tool_call, .id = "T5" },
        .{ .arguments_json = "{\"handle\":\" m12 \",\"query\":\"retry\"}", .kind = .turn, .id = "M12" },
        .{ .arguments_json = "{\"handle\":\"L2\",\"start_byte\":4097}", .kind = .compaction, .id = "L2" },
    }) |case| {
        const record = (try openedRecordId(alloc, case.arguments_json)).?;
        defer alloc.free(record.id);
        try std.testing.expectEqual(case.kind, record.kind);
        try std.testing.expectEqualStrings(case.id, record.id);
    }
    try std.testing.expect(try openedRecordId(alloc, "{\"handle\":\"result-x\"}") == null);
    try std.testing.expect(try openedRecordId(alloc, "{\"search\":\"T5\"}") == null);
    try std.testing.expect(try openedRecordId(alloc, "not json") == null);
}

test "read_tool_result rows read a request sent as JSON text as they read an object" {
    const alloc = std.testing.allocator;
    const replay = "fx-command-replay-0123.bin";
    const query_text = "{\"request\":\"{\\\"handle\\\":\\\"" ++ replay ++ "\\\",\\\"query\\\":\\\"error:\\\"}\"}";
    try expectPresentation(query_text, "Searching", "Searched", "command output");
    try expectPresentation("{\"request\":\"{\\\"handle\\\":\\\"result-x\\\"}\"}", "Reading", "Read", "more output");
    try expectPresentation("{\"request\":\"{\\\"handle\\\":\\\" t5 \\\"}\"}", "Opening", "Opened", "earlier conversation");
    try expectPresentation("{\"request\":\"{\\\"search\\\":[\\\"retry budget\\\"]}\"}", "Searching", "Searched", "earlier conversation");
    try expectDisplayTarget(query_text, "zig build test", "zig build test output for \"error:\"");
    try expectDisplayTarget("{\"request\":\"{\\\"handle\\\":\\\"t5\\\"}\"}", null, "earlier tool call T5");
    const restored = (try requestedHandle(alloc, "{\"request\":\"{\\\"handle\\\":\\\" result-shell-abc \\\"}\"}")).?;
    defer alloc.free(restored);
    try std.testing.expectEqualStrings("result-shell-abc.txt", restored);

    for ([_][]const u8{
        "{\"request\":\"[1]\"}",
        "{\"request\":\"null\"}",
        "{\"request\":\"\"}",
        "{\"request\":\"\\\"{\\\\\\\"handle\\\\\\\":\\\\\\\"h\\\\\\\"}\\\"\"}",
    }) |arguments_json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{});
        defer parsed.deinit();
        try std.testing.expect(presentation(parsed.value.object) == null);
        try std.testing.expect(try requestedHandle(alloc, arguments_json) == null);
        try expectDisplayTarget(arguments_json, "zig build test", null);
    }
}

fn filled(arena: Allocator, size: usize) ![]u8 {
    const text = try arena.alloc(u8, size);
    @memset(text, 'q');
    return text;
}

fn repeated(arena: Allocator, piece: []const u8, count: usize) ![]u8 {
    const text = try arena.alloc(u8, piece.len * count);
    for (0..count) |index| @memcpy(text[index * piece.len ..][0..piece.len], piece);
    return text;
}

fn expectSamePresentation(expected: ?tool_dispatch.CallPresentation, actual: ?tool_dispatch.CallPresentation) !void {
    const want = expected orelse return try std.testing.expect(actual == null);
    const got = actual orelse return error.TestExpectedPresentation;
    try std.testing.expectEqual(want.activity_kind, got.activity_kind);
    try std.testing.expectEqualStrings(want.action_label, got.action_label);
    try std.testing.expectEqualStrings(want.completed_action_label, got.completed_action_label);
    try std.testing.expectEqualStrings(want.label_arg_default, got.label_arg_default);
}

fn expectTextLabelsAsObject(request_text: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args_json = try std.json.Stringify.valueAlloc(arena, .{ .request = request_text }, .{});
    const args = (try std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{})).object;
    const from_text = presentation(args);
    const object = (try tool_args.unwrapRequest(arena, args)) orelse return try std.testing.expect(from_text == null);
    const object_json = try std.json.Stringify.valueAlloc(arena, .{ .request = std.json.Value{ .object = object } }, .{});
    const object_args = (try std.json.parseFromSliceLeaky(std.json.Value, arena, object_json, .{})).object;
    try expectSamePresentation(presentation(object_args), from_text);
}

test "read_tool_result rows name what a request text longer than 4 KiB reads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]usize{ 3000, 4000, 4096, 4200, 64 * 1024, 1024 * 1024 }) |size| {
        const padding = try filled(arena, size);
        const cases = [_]struct { request: []const u8, action: []const u8, completed: []const u8, noun: []const u8 }{
            .{
                .request = try std.json.Stringify.valueAlloc(arena, .{ .handle = "fx-command-replay-0123.bin", .query = padding }, .{}),
                .action = "Searching",
                .completed = "Searched",
                .noun = "command output",
            },
            .{
                .request = try std.json.Stringify.valueAlloc(arena, .{ .handle = "result-x", .query = padding }, .{}),
                .action = "Searching",
                .completed = "Searched",
                .noun = "saved output",
            },
            .{
                .request = try std.json.Stringify.valueAlloc(arena, .{ .handle = "result-x", .start_byte = 9, .note = padding }, .{}),
                .action = "Reading",
                .completed = "Read",
                .noun = "more output",
            },
            .{
                .request = try std.json.Stringify.valueAlloc(arena, .{ .handle = "t5", .note = padding }, .{}),
                .action = "Opening",
                .completed = "Opened",
                .noun = "earlier conversation",
            },
            .{
                .request = try std.json.Stringify.valueAlloc(arena, .{ .handle = "image-result-abc", .note = padding }, .{}),
                .action = "Reloading",
                .completed = "Reloaded",
                .noun = "saved images",
            },
            .{
                .request = try std.json.Stringify.valueAlloc(arena, .{ .search = [_][]const u8{ "retry budget", padding } }, .{}),
                .action = "Searching",
                .completed = "Searched",
                .noun = "earlier conversation",
            },
        };
        for (cases) |case| {
            const arguments_json = try std.json.Stringify.valueAlloc(arena, .{ .request = case.request }, .{});
            try expectPresentation(arguments_json, case.action, case.completed, case.noun);
            const restored = try requestedHandle(std.testing.allocator, arguments_json);
            defer if (restored) |handle| std.testing.allocator.free(handle);
            try std.testing.expect((restored != null) == !std.mem.startsWith(u8, case.noun, "earlier"));
        }
    }
}

test "read_tool_result rows read a request text as the full parse reads it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const padding = try filled(arena, 5000);
    const bracket_levels_63 = text_utils.repeat("[", 63) ++ text_utils.repeat("]", 63);
    const bracket_levels_64 = text_utils.repeat("[", 64) ++ text_utils.repeat("]", 64);
    var many_keys: std.Io.Writer.Allocating = .init(arena);
    try many_keys.writer.writeByte('{');
    for (0..3000) |index| try many_keys.writer.print("\"key{d}\":{d},", .{ index, index });
    try many_keys.writer.writeAll("\"handle\":\"t5\"}");

    const texts = [_][]const u8{
        "",
        "   ",
        "7",
        "null",
        "true",
        "[1]",
        "\"{}\"",
        "{",
        "}",
        "{}",
        "{\"handle\"",
        "{\"handle\":",
        try arena.print("[{s}1]", .{try repeated(arena, "1,", 3000)}),
        try arena.print("\"{s}\"", .{padding}),
        "{\"handle\":\"t5\"} x",
        "{\"handle\":\"t5\"}{}",
        "{\"handle\":\"t5\",}",
        "{\"handle\":\"t5\"\"x\":1}",
        "{\"handle\":\"t5\",\"x\":\"\\q\"}",
        "{\"handle\":\"t5\",\"x\":\"\\ud800\"}",
        "{\"handle\":\"t5\",\"x\":\"\\ud800\\u0041\"}",
        try arena.print("{{\"handle\":\"t5\",\"pad\":\"{s}\"}} {{}}", .{padding}),
        try arena.print("{{\"handle\":\"t5\",\"pad\":\"{s}", .{padding}),
        try arena.print("{{\"handle\":\"t5\",\"pad\":[{s}1,]}}", .{try repeated(arena, "1,", 2000)}),
        try arena.print("{{\"handle\":\"t5\",\"pad\":\"{s}\\ud800\"}}", .{padding}),
        "{\"handle\":\"result-x\",\"deep\":" ++ bracket_levels_63 ++ "}",
        "{\"handle\":\"result-x\",\"deep\":" ++ bracket_levels_64 ++ "}",
        try arena.print("{{\"pad\":\"{s}\",\"handle\":\"result-x\",\"deep\":{s}}}", .{ padding, bracket_levels_63 }),
        try arena.print("{{\"pad\":\"{s}\",\"handle\":\"result-x\",\"deep\":{s}}}", .{ padding, bracket_levels_64 }),
        "{\"handle\":\"result-x\",\"handle\":\"t5\"}",
        "{\"handle\":\"t5\",\"handle\":\"result-x\"}",
        "{\"handle\":\"t5\",\"handle\":7}",
        "{\"handle\":7,\"handle\":\"t5\"}",
        "{\"handle\":\"result-x\",\"query\":\"a\",\"query\":\"\"}",
        "{\"handle\":\"result-x\",\"query\":\"\",\"query\":\"a\"}",
        "{\"handle\":\"result-x\",\"query\":\"a\",\"query\":7}",
        "{\"search\":[\"a\"],\"search\":[\"b\"]}",
        "{\"h\\u0061ndle\":\"result-x\",\"qu\\u0065ry\":\"e\"}",
        "{\"s\\u0065arch\":[\"x\"]}",
        "{\"handle\":\"result-\\u0078\"}",
        "{\"handle\":\"fx-command-replay-\\u0030.bin\"}",
        "{\"handle\":\"image-result-\\ud83d\\ude00\"}",
        "{\"handle\":\" \\tt5\\n\"}",
        "{\"handle\":\"r\\u00e9sum\\u00e9\"}",
        "{\"search\":null}",
        "{\"handle\":7,\"search\":[]}",
        "{\"handle\":\"result-x\",\"search\":\"x\"}",
        "{\"handle\":7}",
        "{\"handle\":\"\"}",
        "{\"handle\":\" \\t\\r\\n\"}",
        "{\"handle\":null}",
        "{\"handle\":\"result-x\",\"query\":\"\"}",
        "{\"handle\":\"result-x\",\"query\":\"\\u0041\"}",
        "{\"handle\":\"result-x\",\"query\":\"\\n\"}",
        "{\"handle\":\"result-x\",\"query\":null}",
        "{\"handle\":\"result-x\",\"query\":[\"a\"]}",
        "{\"query\":\"a\"}",
        try arena.print("{{\"note\":\"}}]{{[\\\"\\\\\",\"handle\":\"t5\",\"pad\":\"{s}\"}}", .{padding}),
        try arena.print("{{\"pad\":{{\"a\":[{{\"b\":\"{s}\"}}]}},\"handle\":\"result-x\",\"query\":\"{s}\"}}", .{ padding, padding }),
        many_keys.written(),
        try arena.print("{s}{{\"handle\":\"t5\"}}{s}", .{ try repeated(arena, " \n\t\r", 1500), try repeated(arena, " \n\t\r", 1500) }),
        try arena.print("{{\"handle\":\"{s}\"}}", .{padding}),
        try arena.print("{{\"handle\":\"image-result-{s}\"}}", .{padding}),
    };
    for (texts, 0..) |text, index| expectTextLabelsAsObject(text) catch |err| {
        std.debug.print("request text {d} ({d} bytes) is read differently: {s}\n", .{ index, text.len, text[0..@min(text.len, 100)] });
        return err;
    };

    const query_args = try std.json.Stringify.valueAlloc(arena, .{ .request = try arena.print("{{\"pad\":\"{s}\",\"handle\":\"result-x\",\"query\":\"e\"}}", .{padding}) }, .{});
    try expectPresentation(query_args, "Searching", "Searched", "saved output");
    for ([_]struct { query: []const u8, searching: bool }{
        .{ .query = "\"\"", .searching = false },
        .{ .query = "\"a\"", .searching = true },
        .{ .query = "\"\\u0041\"", .searching = true },
        .{ .query = "\"\\n\"", .searching = true },
    }) |case| {
        const request = try arena.print("{{\"handle\":\"result-x\",\"query\":{s}}}", .{case.query});
        const arguments_json = try std.json.Stringify.valueAlloc(arena, .{ .request = request }, .{});
        if (case.searching) {
            try expectPresentation(arguments_json, "Searching", "Searched", "saved output");
        } else {
            try expectPresentation(arguments_json, "Reading", "Read", "more output");
        }
    }
    const deep_args = try std.json.Stringify.valueAlloc(arena, .{ .request = "{\"handle\":\"result-x\",\"deep\":" ++ bracket_levels_63 ++ "}" }, .{});
    try expectPresentation(deep_args, "Reading", "Read", "more output");
    const too_deep_args = try std.json.Stringify.valueAlloc(arena, .{ .request = "{\"handle\":\"result-x\",\"deep\":" ++ bracket_levels_64 ++ "}" }, .{});
    var too_deep = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, too_deep_args, .{});
    defer too_deep.deinit();
    try std.testing.expect(presentation(too_deep.value.object) == null);
}

test "read_tool_result rows name a text that repeats a field they do not read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"handle\":\"t5\",\"x\":1,\"x\":2}",
        "{\"handle\":\"t5\",\"x\":{\"a\":1,\"a\":2}}",
    }) |text| {
        const arguments_json = try std.json.Stringify.valueAlloc(arena, .{ .request = text }, .{});
        try expectPresentation(arguments_json, "Opening", "Opened", "earlier conversation");
        const args = (try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{})).object;
        try std.testing.expect(try tool_args.unwrapRequest(arena, args) == null);
    }
}

test "read_tool_result rows keep the default label for a handle with escapes past its room" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefix_len = "result-".len;
    for ([_]usize{ max_escaped_handle_bytes - 1, max_escaped_handle_bytes, max_escaped_handle_bytes + 1, 4 * max_escaped_handle_bytes }) |length| {
        const text = try arena.print("{{\"handle\":\"result-{s}\"}}", .{try repeated(arena, "\\u0078", length - prefix_len)});
        const arguments_json = try std.json.Stringify.valueAlloc(arena, .{ .request = text }, .{});
        if (length <= max_escaped_handle_bytes) {
            try expectPresentation(arguments_json, "Reading", "Read", "more output");
        } else {
            const args = (try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{})).object;
            try std.testing.expect(presentation(args) == null);
        }
    }
    const plain = try arena.print("{{\"handle\":\"result-{s}\"}}", .{try filled(arena, 8 * max_escaped_handle_bytes)});
    try expectPresentation(try std.json.Stringify.valueAlloc(arena, .{ .request = plain }, .{}), "Reading", "Read", "more output");
}

test "read_tool_result display targets keep search text terminal-safe and short" {
    const alloc = std.testing.allocator;
    const target = (try displayTarget(alloc, "{\"handle\":\"result-x\",\"query\":\"\\u001b[31mred" ++ text_utils.repeat("x", 120) ++ "\"}", null)).?;
    defer alloc.free(target);
    try std.testing.expect(std.mem.findScalar(u8, target, 0x1b) == null);
    try std.testing.expect(target.len < "saved output for \"\"".len + max_query_label_bytes + 1);
}

test "read_tool_result requested handles match what validate opens" {
    const alloc = std.testing.allocator;
    const restored = (try requestedHandle(alloc, "{\"request\":{\"handle\":\" result-shell-abc \"}}")).?;
    defer alloc.free(restored);
    try std.testing.expectEqualStrings("result-shell-abc.txt", restored);
    const replay = (try requestedHandle(alloc, "{\"handle\":\"fx-command-replay-0123.bin\",\"query\":\"x\"}")).?;
    defer alloc.free(replay);
    try std.testing.expectEqualStrings("fx-command-replay-0123.bin", replay);
    try std.testing.expect(try requestedHandle(alloc, "{\"request\":{\"handle\":\"T5\"}}") == null);
    try std.testing.expect(try requestedHandle(alloc, "{\"request\":{\"search\":[\"x\"]}}") == null);
    try std.testing.expect(try requestedHandle(alloc, "[]") == null);
}

test "read_tool_result requested handle parses its padded arguments in the scratch allocator and leaves only the handle in the turn" {
    const arguments = "{\"request\":{\"handle\":\"result-shell-abc\",\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const restored = (try requestedHandle(turn.allocator(), arguments)).?;
    try std.testing.expectEqualStrings("result-shell-abc.txt", restored);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "read_tool_result opened record parses its padded head in the scratch allocator and leaves only the target in the turn" {
    const head = "T4 read_file: src/cli.zig\nCall ID: call-1\n\nArguments:\n{\"path\":\"src/cli.zig\",\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}\n\nResult:\n";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const record = (try openedRecord(turn.allocator(), head)) orelse return error.TestExpectedRecord;
    try std.testing.expectEqual(types.OpenedRecord.Kind.read, record.kind);
    try std.testing.expectEqualStrings("src/cli.zig", record.target);
    try std.testing.expect(turn.requested_bytes < 4096);
}
