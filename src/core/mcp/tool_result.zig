const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const json_depth = @import("../shared/json_depth.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_cut_marker = @import("../shared/tool_result_cut_marker.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const server_json_depth = @import("server_json_depth.zig");
const tools_feature = @import("features/tools.zig");

const tool_content = @import("../tooling/tool_content.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const image_data = @import("../images/image_data.zig");
const types = @import("../shared/types.zig");
const Allocator = std.mem.Allocator;

pub const ExtractOptions = struct {
    server_name: []const u8,
    tool_name: []const u8,
    response: []const u8,
    max_tool_result_bytes: usize,
    protocol: tools_feature.Protocol,
    output_schema_json: ?[]const u8 = null,
    view: tool_mcp_runtime.ResultView = .model,
};

pub fn extract(alloc: Allocator, options: ExtractOptions) !tool_mcp_runtime.CallResult {
    var outcome = tools_feature.parseCallOutcome(
        alloc,
        options.response,
        options.protocol,
        options.output_schema_json,
        @max(options.max_tool_result_bytes, image_data.max_result_frame_bytes),
        .{},
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return protocolFailure(alloc, options.tool_name, err, options.max_tool_result_bytes);
    };
    defer outcome.deinit(alloc);
    return switch (outcome) {
        .complete => |complete| blk: {
            var parsed = std.json.parseFromSlice(
                std.json.Value,
                alloc,
                complete.result_json,
                .{ .parse_numbers = false },
            ) catch return error.McpInvalidJson;
            defer parsed.deinit();
            var images: []types.ToolImage = &.{};
            errdefer types.freeToolImages(alloc, images);
            if (parsed.value.object.getPtr("content")) |content| {
                if (content.* == .array) images = try image_data.parseToolImages(alloc, content.array.items);
                try tool_content.projectMediaForText(parsed.arena.allocator(), content);
            }
            const envelope = if (options.view == .model and !complete.is_error)
                try serialize_for_model(alloc, options.server_name, options.tool_name, parsed.value, options.max_tool_result_bytes)
            else
                try serialize_capped(alloc, options.server_name, options.tool_name, parsed.value, options.max_tool_result_bytes);
            break :blk .{
                .images = images,
                .model_output = envelope,
                .status = if (complete.is_error) .tool_failure else .success,
            };
        },
        .protocol_failure => |failure| .{
            .model_output = try render_owned_protocol_error(
                alloc,
                options.tool_name,
                failure,
                options.max_tool_result_bytes,
            ),
            .status = .protocol_failure,
        },
    };
}

fn protocolFailure(alloc: Allocator, tool_name: []const u8, err: anyerror, max_tool_result_bytes: usize) !tool_mcp_runtime.CallResult {
    const raw = if (err == error.NestingTooDeep)
        try fmt_rt.allocPrint(alloc, "MCP protocol failure: the server's reply is nested deeper than fx accepts ({d} levels)", .{server_json_depth.max_server_json_depth})
    else
        try fmt_rt.allocPrint(alloc, "MCP protocol failure: {s}", .{@errorName(err)});
    defer alloc.free(raw);
    return .{
        .model_output = try tool_result_limits.prepareModelOutput(alloc, tool_name, raw, max_tool_result_bytes),
        .status = .protocol_failure,
    };
}

pub const CommandDataOptions = struct {
    server_name: []const u8,
    tool_name: []const u8,
    content_json: []const u8,
    structured_json: ?[]const u8,
    is_error: bool,
    max_bytes: usize,
};

pub fn commandData(alloc: Allocator, options: CommandDataOptions) !tool_mcp_runtime.CallResult {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const result = commandResult(scratch, options) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return protocolFailure(alloc, options.tool_name, err, options.max_bytes);
    };
    const is_error = tools_feature.checkCallResult(scratch, result, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return protocolFailure(alloc, options.tool_name, err, options.max_bytes);
    };
    try tool_content.projectMediaForText(scratch, result.object.getPtr("content").?);
    return .{
        .model_output = try writeCommandData(alloc, scratch, options, result),
        .status = if (is_error) .tool_failure else .success,
    };
}

fn commandResult(scratch: Allocator, options: CommandDataOptions) error{ OutOfMemory, InvalidEnvelope, NestingTooDeep }!std.json.Value {
    var result: std.json.ObjectMap = .empty;
    try result.put(scratch, "content", try parseAnswerJson(scratch, options.content_json));
    if (options.structured_json) |structured| try result.put(scratch, "structuredContent", try parseAnswerJson(scratch, structured));
    try result.put(scratch, "isError", .{ .bool = options.is_error });
    return .{ .object = result };
}

fn parseAnswerJson(scratch: Allocator, json: []const u8) error{ OutOfMemory, InvalidEnvelope, NestingTooDeep }!std.json.Value {
    if (json_depth.exceedsDepth(json, server_json_depth.max_server_json_depth - 1)) {
        server_json_depth.traceRefused(.result);
        return error.NestingTooDeep;
    }
    return std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEnvelope,
    };
}

fn writeCommandData(alloc: Allocator, scratch: Allocator, options: CommandDataOptions, result: std.json.Value) ![]u8 {
    const envelope_bytes = try envelopeLength(scratch, options.server_name, options.tool_name, result);
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, @min(envelope_bytes, options.max_bytes));
    errdefer out.deinit();
    if (fits_whole(envelope_bytes, options.max_bytes)) {
        try writeChosenData(scratch, &out.writer, result);
    } else {
        const text = try collect_result_text(scratch, result);
        try writeTextLine(&out.writer, try fitted_text(scratch, options.server_name, options.tool_name, text, envelope_bytes, options.max_bytes));
    }
    return out.toOwnedSlice();
}

fn writeChosenData(scratch: Allocator, writer: *std.Io.Writer, result: std.json.Value) !void {
    if (result.object.get("structuredContent")) |structured| {
        if (wrappedResultText(structured)) |text| return writeTextLine(writer, try text_utils.sanitizeModelText(scratch, text));
        if (structured != .null) {
            try writeJsonProjection(scratch, writer, structured, false);
            return writer.writeByte('\n');
        }
    }
    var wrote_text = false;
    for (result.object.get("content").?.array.items) |item| {
        if (item != .object) continue;
        const text = item.object.get("text") orelse continue;
        if (text != .string) continue;
        try writeTextLine(writer, try text_utils.sanitizeModelText(scratch, text.string));
        wrote_text = true;
    }
    if (wrote_text) return;
    try writeJsonProjection(scratch, writer, result, false);
    try writer.writeByte('\n');
}

fn wrappedResultText(structured: std.json.Value) ?[]const u8 {
    if (structured != .object or structured.object.count() != 1) return null;
    const value = structured.object.get("result") orelse return null;
    return if (value == .string) value.string else null;
}

fn writeTextLine(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeAll(text);
    if (!std.mem.endsWith(u8, text, "\n")) try writer.writeByte('\n');
}

fn envelopeLength(scratch: Allocator, server_name: []const u8, tool_name: []const u8, result: std.json.Value) !usize {
    var buffer: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    try write_envelope(scratch, &counter.writer, server_name, tool_name, result);
    return @intCast(counter.fullCount());
}

fn serialize_for_model(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
    max_tool_result_bytes: usize,
) ![]u8 {
    return switch (try envelope_without_copies(alloc, server_name, tool_name, result, max_tool_result_bytes)) {
        .whole => |envelope| envelope,
        .no_copies => serialize_capped(alloc, server_name, tool_name, result, max_tool_result_bytes),
        .over_cap => |original_bytes| serialize_cut(alloc, server_name, tool_name, result, original_bytes, max_tool_result_bytes),
    };
}

const EnvelopeWithoutCopies = union(enum) {
    whole: []u8,
    no_copies,
    over_cap: usize,
};

fn envelope_without_copies(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
    max_tool_result_bytes: usize,
) !EnvelopeWithoutCopies {
    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_impl);
    const arena = arena_impl.allocator();
    const without = try without_structured_text_copies(alloc, arena, result) orelse return .no_copies;
    var single = std.Io.Writer.Allocating.init(arena);
    try write_envelope(arena, &single.writer, server_name, tool_name, without.result);
    const single_output = single.writer.buffered();
    if (fits_whole(single_output.len, max_tool_result_bytes)) return .{ .whole = try alloc.dupe(u8, single_output) };
    return .{ .over_cap = single_output.len + try dropped_items_bytes(arena, without) };
}

const WithoutCopies = struct {
    result: std.json.Value,
    kept_count: usize,
    dropped: []const std.json.Value,
};

fn without_structured_text_copies(alloc: Allocator, arena: Allocator, result: std.json.Value) !?WithoutCopies {
    const structured = result.object.get("structuredContent") orelse return null;
    if (structured == .null) return null;
    const content = result.object.get("content") orelse return null;
    if (content != .array) return null;
    var kept = std.json.Array.init(arena);
    var dropped = std.json.Array.init(arena);
    const structured_marks = value_structure_marks(structured);
    for (content.array.items) |item| {
        const copy = try is_structured_text_copy(alloc, item, structured, structured_marks);
        if (copy) try dropped.append(item) else try kept.append(item);
    }
    if (dropped.items.len == 0) return null;
    var single = try result.object.clone(arena);
    try single.put(arena, "content", .{ .array = kept });
    return .{ .result = .{ .object = single }, .kept_count = kept.items.len, .dropped = dropped.items };
}

fn dropped_items_bytes(arena: Allocator, without: WithoutCopies) !usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    for (without.dropped) |item| try writeJsonProjection(arena, &counter.writer, item, false);
    const commas = if (without.kept_count == 0) without.dropped.len - 1 else without.dropped.len;
    return @as(usize, @intCast(counter.fullCount())) + commas;
}

fn is_structured_text_copy(alloc: Allocator, item: std.json.Value, structured: std.json.Value, structured_marks: StructureMarks) !bool {
    const text = plain_text(item) orelse return false;
    if (!std.meta.eql(text_structure_marks(text), structured_marks)) return false;
    if (json_depth.exceedsDepth(text, server_json_depth.max_server_json_depth)) return false;
    var parse_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(parse_arena);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, parse_arena.allocator(), text, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    return json_values_equal(parsed, structured);
}

fn plain_text(item: std.json.Value) ?[]const u8 {
    const plain_text_fields = 2;
    if (item != .object or item.object.count() != plain_text_fields) return null;
    const kind = item.object.get("type") orelse return null;
    if (kind != .string or !std.mem.eql(u8, kind.string, "text")) return null;
    const text = item.object.get("text") orelse return null;
    return if (text == .string) text.string else null;
}

const StructureMarks = struct {
    objects: usize = 0,
    arrays: usize = 0,
    commas: usize = 0,
    colons: usize = 0,
    strings: usize = 0,
    scalars: usize = 0,
};

fn text_structure_marks(text: []const u8) StructureMarks {
    var marks: StructureMarks = .{};
    var quoted = false;
    var escaped = false;
    var in_scalar = false;
    for (text) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') quoted = false;
            continue;
        }
        const scalar_byte = is_scalar_byte(byte);
        if (scalar_byte and !in_scalar) marks.scalars += 1;
        in_scalar = scalar_byte;
        switch (byte) {
            '"' => {
                quoted = true;
                marks.strings += 1;
            },
            '{' => marks.objects += 1,
            '[' => marks.arrays += 1,
            ',' => marks.commas += 1,
            ':' => marks.colons += 1,
            else => {},
        }
    }
    return marks;
}

fn is_scalar_byte(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', '\r', '{', '}', '[', ']', ',', ':', '"' => false,
        else => true,
    };
}

fn value_structure_marks(value: std.json.Value) StructureMarks {
    var marks: StructureMarks = .{};
    add_value_structure_marks(&marks, value);
    return marks;
}

fn add_value_structure_marks(marks: *StructureMarks, value: std.json.Value) void {
    switch (value) {
        .array => |array| {
            marks.arrays += 1;
            marks.commas += array.items.len -| 1;
            for (array.items) |item| add_value_structure_marks(marks, item);
        },
        .object => |object| {
            marks.objects += 1;
            marks.colons += object.count();
            marks.strings += object.count();
            marks.commas += object.count() -| 1;
            var it = object.iterator();
            while (it.next()) |entry| add_value_structure_marks(marks, entry.value_ptr.*);
        },
        .string => marks.strings += 1,
        .null, .bool, .integer, .float, .number_string => marks.scalars += 1,
    }
}

fn json_values_equal(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .number_string => |x| std.mem.eql(u8, x, b.number_string),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (x.items.len != b.array.items.len) break :blk false;
            for (x.items, b.array.items) |p, q| {
                if (!json_values_equal(p, q)) break :blk false;
            }
            break :blk true;
        },
        .object => |x| blk: {
            if (x.count() != b.object.count()) break :blk false;
            var it = x.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!json_values_equal(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn render_owned_protocol_error(
    alloc: Allocator,
    tool_name: []const u8,
    failure: tools_feature.ProtocolError,
    max_tool_result_bytes: usize,
) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    var raw: std.Io.Writer.Allocating = .init(scratch);
    try write_protocol_diagnostic(
        scratch,
        &raw.writer,
        failure.code,
        failure.message,
        failure.data_json,
    );
    return tool_result_limits.prepareModelOutput(
        alloc,
        tool_name,
        raw.writer.buffered(),
        max_tool_result_bytes,
    );
}

const protocol_error_words = "MCP protocol error ";

const data_label = "; data=";

fn write_protocol_diagnostic(
    scratch: Allocator,
    writer: *std.Io.Writer,
    code: i64,
    message: []const u8,
    data_json: ?[]const u8,
) !void {
    try writer.print(protocol_error_words ++ "{d}: ", .{code});
    const safe_message = try text_utils.sanitizeModelText(scratch, message);
    try writer.writeAll(safe_message);
    if (data_json) |data| {
        const safe_data = try text_utils.sanitizeModelText(scratch, data);
        try writer.writeAll(data_label);
        try writer.writeAll(safe_data);
    }
}

const invalid_params_prefix = protocol_error_words ++ "-32602: ";
const max_cause_fields = 3;
const max_cause_bytes = 240;

pub fn invalidParamsCause(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    return invalidParamsCauseIn(tool_dispatch.presentation_scratch_allocator, arena, text);
}

fn invalidParamsCauseIn(scratch: Allocator, arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    if (!std.mem.startsWith(u8, text, invalid_params_prefix)) return null;
    const message = (try protocolErrorWithoutDataIn(scratch, text))[invalid_params_prefix.len..];
    var line: std.Io.Writer.Allocating = .init(arena);
    const named = (writeGoRejections(&line.writer, message) catch return error.OutOfMemory) or
        try writeZodRejectionsIn(scratch, &line.writer, message);
    if (!named) line.writer.writeAll("the server rejected the call's parameters (-32602)") catch return error.OutOfMemory;
    const masked = text_utils.maskSecrets(arena, line.written()) catch return error.OutOfMemory;
    const encoded = try text_utils.encodeTerminalSafeInline(arena, masked, max_cause_bytes);
    return encoded.bytes;
}

pub fn protocolErrorWithoutData(text: []const u8) Allocator.Error![]const u8 {
    return protocolErrorWithoutDataIn(tool_dispatch.presentation_scratch_allocator, text);
}

fn protocolErrorWithoutDataIn(scratch: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, text, protocol_error_words)) return text;
    const code_start = protocol_error_words.len;
    var at = code_start;
    if (at < text.len and text[at] == '-') at += 1;
    const digits_start = at;
    while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
    if (at == digits_start or !std.mem.startsWith(u8, text[at..], ": ")) return text;
    const message_start = at + ": ".len;
    const message = try withoutDataIn(scratch, text[message_start..]);
    return text[0 .. message_start + message.len];
}

fn withoutDataIn(scratch: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const body = withoutCutMarker(text);
    var from: usize = 0;
    while (std.mem.find(u8, body[from..], data_label)) |found| {
        const at = from + found;
        if (try isJsonOrPrefixIn(scratch, body[at + data_label.len ..])) return text[0..at];
        from = at + 1;
    }
    return text;
}

fn withoutCutMarker(text: []const u8) []const u8 {
    const start = std.mem.findLast(u8, text, tool_result_cut_marker.cut_marker_start) orelse return text;
    const marker = text[start..];
    if (!std.mem.endsWith(u8, marker, tool_result_cut_marker.cut_marker_end)) return text;
    if (std.mem.findScalar(u8, marker[1 .. marker.len - 1], '\n') != null) return text;
    return text[0..start];
}

fn isJsonOrPrefixIn(scratch: Allocator, rest: []const u8) Allocator.Error!bool {
    var scanner: std.json.Scanner = .initCompleteInput(scratch, rest);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnexpectedEndOfInput => return true,
            error.SyntaxError, error.BufferUnderrun => return false,
        };
        if (token == .end_of_document) return true;
    }
}

fn writeGoRejections(writer: *std.Io.Writer, message: []const u8) std.Io.Writer.Error!bool {
    const marker = "validating /properties/";
    var count: usize = 0;
    var rest = message;
    while (std.mem.find(u8, rest, marker)) |at| {
        rest = rest[at + marker.len ..];
        const entry = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
        const field_end = std.mem.find(u8, entry, ": ") orelse continue;
        const actual = quotedAfter(entry[field_end..], "has type \"") orelse continue;
        const want_at = std.mem.find(u8, entry[field_end..], ", want ") orelse continue;
        const want = wantedType(entry[field_end + want_at + ", want ".len ..]) orelse continue;
        if (count == max_cause_fields) {
            try writer.writeAll("; and more");
            break;
        }
        try writer.writeAll(if (count == 0) "arguments rejected: " else "; ");
        try writeFieldPath(writer, entry[0..field_end]);
        try writer.print(" is {s}, the schema wants {s}", .{ typeWithArticle(actual), typeWithArticle(want) });
        count += 1;
    }
    return count > 0;
}

fn wantedType(after_want: []const u8) ?[]const u8 {
    const text = std.mem.trimStart(u8, after_want, " \t");
    if (text.len == 0) return null;
    const want = switch (text[0]) {
        '"' => text[1 .. 1 + (std.mem.findScalar(u8, text[1..], '"') orelse return null)],
        '[' => text[0 .. 1 + (std.mem.findScalar(u8, text, ']') orelse return null)],
        else => text[0 .. std.mem.findAny(u8, text, " \t\r,;") orelse text.len],
    };
    return if (want.len == 0) null else want;
}

fn writeZodRejectionsIn(scratch: Allocator, writer: *std.Io.Writer, message: []const u8) Allocator.Error!bool {
    const open = std.mem.findScalar(u8, message, '[') orelse return false;
    const close = std.mem.findScalarLast(u8, message, ']') orelse return false;
    if (close <= open) return false;
    const issues_json = message[open .. close + 1];
    if (json_depth.exceedsDepth(issues_json, server_json_depth.max_server_json_depth)) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, issues_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    const issues = parsed.value;
    if (issues != .array) return false;
    var count: usize = 0;
    for (issues.array.items) |issue| {
        if (issue != .object) continue;
        const expected = issue.object.get("expected") orelse continue;
        if (expected != .string or expected.string.len == 0) continue;
        if (count == max_cause_fields) {
            writer.writeAll("; and more") catch return error.OutOfMemory;
            break;
        }
        writer.writeAll(if (count == 0) "arguments rejected: " else "; ") catch return error.OutOfMemory;
        writeZodPath(writer, issue.object.get("path")) catch return error.OutOfMemory;
        const received = issue.object.get("received");
        if (received != null and received.? == .string and received.?.string.len > 0) {
            writer.print(" is {s}, the schema wants {s}", .{ typeWithArticle(received.?.string), typeWithArticle(expected.string) }) catch return error.OutOfMemory;
        } else {
            writer.print(" must be {s}", .{typeWithArticle(expected.string)}) catch return error.OutOfMemory;
        }
        count += 1;
    }
    return count > 0;
}

fn quotedAfter(text: []const u8, opening: []const u8) ?[]const u8 {
    const start = (std.mem.find(u8, text, opening) orelse return null) + opening.len;
    const len = std.mem.findScalar(u8, text[start..], '"') orelse return null;
    return if (len == 0) null else text[start..][0..len];
}

fn writeFieldPath(writer: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
    var rest = path;
    while (std.mem.find(u8, rest, "/properties/")) |at| {
        try writer.writeAll(rest[0..at]);
        try writer.writeByte('.');
        rest = rest[at + "/properties/".len ..];
    }
    try writer.writeAll(rest);
}

fn writeZodPath(writer: *std.Io.Writer, path: ?std.json.Value) std.Io.Writer.Error!void {
    const empty: []const std.json.Value = &.{};
    const parts: []const std.json.Value = if (path) |value| (if (value == .array) value.array.items else empty) else empty;
    var written: usize = 0;
    for (parts) |part| {
        switch (part) {
            .string => |name| {
                if (written > 0) try writer.writeByte('.');
                try writer.writeAll(name);
            },
            .integer => |index| try writer.print("[{d}]", .{index}),
            else => continue,
        }
        written += 1;
    }
    if (written == 0) try writer.writeAll("the arguments object");
}

fn typeWithArticle(json_type: []const u8) []const u8 {
    const names = [_]struct { []const u8, []const u8 }{
        .{ "string", "a string" },   .{ "number", "a number" }, .{ "integer", "an integer" },
        .{ "boolean", "a boolean" }, .{ "array", "an array" },  .{ "object", "an object" },
    };
    for (names) |name| if (std.mem.eql(u8, name[0], json_type)) return name[1];
    return json_type;
}

fn serialize_capped(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
    max_tool_result_bytes: usize,
) ![]u8 {
    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_impl);
    const arena = arena_impl.allocator();

    var full = std.Io.Writer.Allocating.init(arena);
    try write_envelope(arena, &full.writer, server_name, tool_name, result);
    const full_output = full.writer.buffered();
    if (fits_whole(full_output.len, max_tool_result_bytes)) {
        return try alloc.dupe(u8, full_output);
    }
    return serialize_cut(alloc, server_name, tool_name, result, full_output.len, max_tool_result_bytes);
}

fn serialize_cut(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
    original_bytes: usize,
    max_tool_result_bytes: usize,
) ![]u8 {
    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_impl);
    const arena = arena_impl.allocator();

    const combined = try collect_result_text(arena, result);
    const inner = try fitted_text(arena, server_name, tool_name, combined, original_bytes, max_tool_result_bytes);
    return try build_truncated_envelope(alloc, server_name, tool_name, inner, original_bytes, max_tool_result_bytes);
}

fn fitted_text(
    arena: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    text: []const u8,
    original_bytes: usize,
    max_tool_result_bytes: usize,
) ![]const u8 {
    const marker = try arena.print(
        "\n... [mcp tool result truncated for {s}/{s}: original {d} bytes; cap is {d} bytes]\n",
        .{ server_name, tool_name, original_bytes, max_tool_result_bytes },
    );
    const truncation_source = if (text.len == 0) marker else text;
    var low: usize = 0;
    var high: usize = @min(truncation_source.len + marker.len, max_tool_result_bytes);
    var best_bytes: ?usize = null;
    while (low <= high) {
        const mid = low + (high - low) / 2;
        const parts = tool_result_limits.truncatedParts(truncation_source, mid, marker);
        const pieces: []const []const u8 = if (parts.cut) &.{ parts.kept, marker } else &.{parts.kept};
        if (truncated_envelope_length(server_name, tool_name, pieces, original_bytes, max_tool_result_bytes) <= max_tool_result_bytes) {
            best_bytes = mid;
            low = mid + 1;
        } else {
            if (mid == 0) break;
            high = mid - 1;
        }
    }
    const fitting_bytes = best_bytes orelse return marker;
    return tool_result_limits.truncateText(arena, .{
        .text = truncation_source,
        .max_bytes = fitting_bytes,
        .marker = marker,
        .trace_scope = "mcp",
        .trace_label = tool_name,
    });
}

fn fits_whole(envelope_bytes: usize, max_tool_result_bytes: usize) bool {
    return envelope_bytes <= max_tool_result_bytes;
}

fn write_envelope(
    alloc: Allocator,
    writer: *std.Io.Writer,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
) !void {
    try writer.writeAll("{\"server\":");
    try text_utils.writeJsonCompact(server_name, writer);
    try writer.writeAll(",\"tool\":");
    try text_utils.writeJsonCompact(tool_name, writer);
    try writer.writeAll(",\"result\":");
    try writeJsonProjection(alloc, writer, result, false);
    try writer.writeByte('}');
}

fn writeJsonProjection(
    alloc: Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
    comptime mask_strings: bool,
) !void {
    switch (value) {
        .null, .bool, .integer, .float, .number_string => try text_utils.writeJsonCompact(value, writer),
        .string => |text| {
            const sanitized = try text_utils.sanitizeModelText(alloc, text);
            const projected = if (mask_strings)
                try text_utils.maskSecrets(alloc, sanitized)
            else
                sanitized;
            try text_utils.writeJsonCompact(projected, writer);
        },
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try writer.writeByte(',');
                try writeJsonProjection(alloc, writer, item, mask_strings);
            }
            try writer.writeByte(']');
        },
        .object => |object| {
            try writer.writeByte('{');
            var it = object.iterator();
            var index: usize = 0;
            while (it.next()) |entry| : (index += 1) {
                if (index > 0) try writer.writeByte(',');
                try text_utils.writeJsonCompact(entry.key_ptr.*, writer);
                try writer.writeByte(':');
                try writeJsonProjection(alloc, writer, entry.value_ptr.*, mask_strings);
            }
            try writer.writeByte('}');
        },
    }
}

fn collect_result_text(arena: Allocator, result: std.json.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var needs_separator = false;
    try append_text_strings(arena, &out.writer, result, &needs_separator);
    return try out.toOwnedSlice();
}

fn append_text_strings(
    arena: Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
    needs_separator: *bool,
) !void {
    switch (value) {
        .string => |text| {
            const sanitized = try text_utils.sanitizeModelText(arena, text);
            if (needs_separator.*) try writer.writeByte('\n');
            try writer.writeAll(sanitized);
            needs_separator.* = true;
        },
        .array => |array| for (array.items) |item| {
            try append_text_strings(arena, writer, item, needs_separator);
        },
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, "text") or
                    std.mem.eql(u8, entry.key_ptr.*, "data") or
                    std.mem.eql(u8, entry.key_ptr.*, "blob") or
                    std.mem.eql(u8, entry.key_ptr.*, "content"))
                {
                    try append_text_strings(
                        arena,
                        writer,
                        entry.value_ptr.*,
                        needs_separator,
                    );
                }
            }
        },
        else => {},
    }
}

fn build_truncated_envelope(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    text: []const u8,
    original_bytes: usize,
    cap_bytes: usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try write_truncated_envelope(&out.writer, server_name, tool_name, &.{text}, original_bytes, cap_bytes);
    return try out.toOwnedSlice();
}

fn truncated_envelope_length(server_name: []const u8, tool_name: []const u8, text_pieces: []const []const u8, original_bytes: usize, cap_bytes: usize) usize {
    var buffer: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    write_truncated_envelope(&counter.writer, server_name, tool_name, text_pieces, original_bytes, cap_bytes) catch unreachable;
    return @intCast(counter.fullCount());
}

fn write_truncated_envelope(
    writer: *std.Io.Writer,
    server_name: []const u8,
    tool_name: []const u8,
    text_pieces: []const []const u8,
    original_bytes: usize,
    cap_bytes: usize,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"server\":");
    try text_utils.writeJsonCompact(server_name, writer);
    try writer.writeAll(",\"tool\":");
    try text_utils.writeJsonCompact(tool_name, writer);
    try writer.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"");
    for (text_pieces) |piece| try std.json.Stringify.encodeJsonStringChars(piece, .{}, writer);
    try writer.writeAll("\"}],\"truncated\":true,\"original_bytes\":");
    try writer.print("{d}", .{original_bytes});
    try writer.writeAll(",\"cap_bytes\":");
    try writer.print("{d}", .{cap_bytes});
    try writer.writeAll("}}");
}

const FailOnceAllocator = struct {
    backing: Allocator,
    fail_index: usize,
    index: usize = 0,
    failed: bool = false,

    fn allocator(self: *FailOnceAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_index) {
            self.failed = true;
            return null;
        }
        return self.backing.rawAlloc(len, alignment, return_address);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, return_address);
    }
};
