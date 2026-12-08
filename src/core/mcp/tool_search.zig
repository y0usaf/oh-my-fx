const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const selected_schema = @import("selected_schema.zig");
const tool_names = @import("tool_names.zig");
const permissions = @import("../permissions/permissions.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const types = @import("../shared/types.zig");
const context_limits = @import("../config/context_limits.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const capability_retrieval = @import("../tooling/capability_retrieval.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const Allocator = std.mem.Allocator;
const mcp_server_instruction_search_bytes = context_limits.Name.mcp_server_instructions_bytes.defaultBytes();
const mcp_tool_description_search_bytes: usize = 2 * 1024;
const mcp_tool_schema_search_bytes: usize = 4 * 1024;
const catalog_state = @import("catalog_state.zig");
const McpTool = catalog_state.McpTool;

const server_not_found_output = "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"state\":\"server_not_found\"}";

pub fn renderServerNotFound(alloc: Allocator) ![]u8 {
    return alloc.dupe(u8, server_not_found_output);
}

pub fn withUnavailable(alloc: Allocator, page: []u8, reasons: []const []const u8) ![]u8 {
    if (page.len == 0 or page[page.len - 1] != '}') return page;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(page[0 .. page.len - 1]);
    try out.writer.writeAll(",\"unavailable\":[");
    for (reasons, 0..) |reason, i| {
        if (i > 0) try out.writer.writeByte(',');
        try writeEncodedJsonScalar(alloc, &out.writer, reason);
    }
    try out.writer.writeAll("]}");
    const result = try out.toOwnedSlice();
    alloc.free(page);
    return result;
}

pub const Candidate = struct {
    server_name: []const u8,
    instructions: ?[]const u8,
    tool: *const McpTool,
    binding: tool_mcp_runtime.Binding,
};

pub fn searchable(scratch: Allocator, permission_rules: types.PermissionRuleSet, server_name: []const u8, tool: *const McpTool) !bool {
    if (permissions.rulesDenyAllTargetsForPermission(permission_rules, tool.prefixed_name)) return false;
    return try tool_result_limits.modelProjectionPreservesText(scratch, server_name) and
        try tool_result_limits.modelProjectionPreservesText(scratch, tool.prefixed_name);
}

pub fn rank(
    alloc: Allocator,
    candidates: []const Candidate,
    request: capability_retrieval.Request,
    limits: context_limits.Values,
    matched: ?*std.ArrayList(usize),
) !tool_mcp_runtime.SearchResult {
    const documents = try alloc.alloc(capability_retrieval.Document, candidates.len);
    defer alloc.free(documents);
    for (candidates, documents) |candidate, *document| {
        const tool = candidate.tool;
        const searchable_instructions = if (candidate.instructions) |instructions|
            instructions[0..context_limits.utf8PrefixLength(instructions, mcp_server_instruction_search_bytes)]
        else
            "";
        const searchable_description = tool.description[0..context_limits.utf8PrefixLength(
            tool.description,
            mcp_tool_description_search_bytes,
        )];
        const searchable_schema = tool.input_schema_json[0..context_limits.utf8PrefixLength(
            tool.input_schema_json,
            mcp_tool_schema_search_bytes,
        )];
        document.* = .{
            .identities = .{ tool.original_name, tool.prefixed_name },
            .stable_key = tool.prefixed_name,
            .primary = .{
                candidate.server_name,
                tool.original_name,
                tool.prefixed_name,
                tool.title orelse "",
            },
            .primary_extra = tool.tags,
            .secondary = .{
                searchable_description,
                searchable_schema,
                searchable_instructions,
            },
        };
    }
    var page = try capability_retrieval.retrieve(
        alloc,
        request,
        .mcp,
        documents,
    );
    defer page.deinit(alloc);
    const matches = try alloc.alloc(Candidate, page.matches.len);
    defer alloc.free(matches);
    if (matched) |out| try out.ensureUnusedCapacity(alloc, page.matches.len);
    for (page.matches, matches) |match, *candidate| {
        candidate.* = candidates[match.document_index];
        if (matched) |out| out.appendAssumeCapacity(match.document_index);
    }

    var loads = if (request.load_schemas and !request.schemas_in_result)
        try SchemaLoads.init(alloc, matches, limits)
    else
        try SchemaLoads.none(alloc, matches.len);
    defer loads.deinit(alloc);
    var argument_rows: ?ArgumentRows = if (request.schemas_in_result)
        try ArgumentRows.init(alloc, matches, limits)
    else
        null;
    defer if (argument_rows) |*rows| rows.deinit(alloc);
    const arguments: ?*ArgumentRows = if (argument_rows) |*rows| rows else null;

    const effective_bytes = limits.mcp_search_result_bytes.effectiveBytes();
    const full_cursor = try page.cursorAfter(alloc, matches.len);
    defer if (full_cursor) |cursor| alloc.free(cursor);
    var full = try renderSearchResult(
        alloc,
        matches,
        matches.len,
        page.total_matches,
        full_cursor,
        limits.mcp_description_bytes,
        limits.mcp_search_result_bytes,
        &loads,
        arguments,
        0,
        false,
    );
    if (arguments) |rows| while (full.len > effective_bytes and rows.dropLast(matches.len)) {
        alloc.free(full);
        full = try renderSearchResult(alloc, matches, matches.len, page.total_matches, full_cursor, limits.mcp_description_bytes, limits.mcp_search_result_bytes, &loads, arguments, 0, false);
    };
    const observed_bytes = full.len;
    const limit_triggered = full.len > effective_bytes;
    var shown = matches.len;
    var output = full;
    if (limit_triggered) {
        alloc.free(full);
        while (true) {
            const candidate_cursor = try page.cursorAfter(alloc, shown);
            defer if (candidate_cursor) |cursor| alloc.free(cursor);
            const candidate = try renderSearchResult(
                alloc,
                matches,
                shown,
                page.total_matches,
                candidate_cursor,
                limits.mcp_description_bytes,
                limits.mcp_search_result_bytes,
                &loads,
                arguments,
                observed_bytes,
                true,
            );
            if (candidate.len <= effective_bytes or shown == 0) {
                output = candidate;
                break;
            }
            alloc.free(candidate);
            shown -= 1;
        }
        if (arguments) |rows| {
            const cursor = try page.cursorAfter(alloc, shown);
            defer if (cursor) |value| alloc.free(value);
            output = try restoreArguments(alloc, rows, output, matches, shown, page.total_matches, cursor, limits, &loads, observed_bytes, effective_bytes);
        }
    }
    errdefer alloc.free(output);
    var notice = try renderSearchNotice(alloc, matches, shown, limits, observed_bytes, limit_triggered, &loads);
    errdefer if (notice) |value| alloc.free(value);
    try loads.appendNotices(alloc, shown, &notice);
    const selected = try loads.take(alloc, shown);
    return tool_mcp_runtime.SearchResult{ .model_output = output, .notice = notice, .selected_tools = selected };
}

fn restoreArguments(
    alloc: Allocator,
    rows: *ArgumentRows,
    output: []u8,
    matches: []const Candidate,
    shown: usize,
    total_matches: usize,
    cursor: ?[]const u8,
    limits: context_limits.Values,
    loads: *const SchemaLoads,
    observed_bytes: usize,
    effective_bytes: usize,
) ![]u8 {
    var best = output;
    errdefer alloc.free(best);
    for (0..shown) |index| {
        if (!rows.restore(index)) continue;
        const candidate = try renderSearchResult(alloc, matches, shown, total_matches, cursor, limits.mcp_description_bytes, limits.mcp_search_result_bytes, loads, rows, observed_bytes, true);
        if (candidate.len > effective_bytes) {
            alloc.free(candidate);
            rows.shown[index] = false;
            break;
        }
        alloc.free(best);
        best = candidate;
    }
    return best;
}

fn appendSearchNotice(alloc: Allocator, notice: *?[]u8, message: []const u8) !void {
    const combined = if (notice.*) |current| try alloc.print("{s}\n{s}", .{ current, message }) else try alloc.dupe(u8, message);
    if (notice.*) |current| alloc.free(current);
    notice.* = combined;
}

const ArgumentRows = struct {
    eligible: []bool,
    shown: []bool,

    fn init(alloc: Allocator, matches: []const Candidate, limits: context_limits.Values) !ArgumentRows {
        const eligible = try alloc.alloc(bool, matches.len);
        errdefer alloc.free(eligible);
        const per_tool = limits.mcp_selected_schema_bytes.effectiveBytes();
        for (matches, eligible) |match, *row| {
            const schema = match.tool.input_schema_json;
            row.* = schema.len <= per_tool and try std.json.validate(alloc, schema);
        }
        return .{ .eligible = eligible, .shown = try alloc.dupe(bool, eligible) };
    }

    fn deinit(rows: *ArgumentRows, alloc: Allocator) void {
        alloc.free(rows.eligible);
        alloc.free(rows.shown);
        rows.* = undefined;
    }

    fn dropLast(rows: *ArgumentRows, count: usize) bool {
        var index = count;
        while (index > 0) {
            index -= 1;
            if (rows.shown[index]) {
                rows.shown[index] = false;
                return true;
            }
        }
        return false;
    }

    fn restore(rows: *ArgumentRows, index: usize) bool {
        if (!rows.eligible[index] or rows.shown[index]) return false;
        rows.shown[index] = true;
        return true;
    }

    fn field(rows: ?*const ArgumentRows, index: usize) ArgumentsField {
        const value = rows orelse return .none;
        return if (value.shown[index]) .shown else .omitted;
    }
};

const ArgumentsField = enum {
    none,
    shown,
    omitted,
};

const SchemaLoads = struct {
    entries: []Entry,
    exhausted_at: ?usize = null,

    const Entry = struct {
        tool: ?tool_mcp_runtime.SelectedTool = null,
        notice: ?[]u8 = null,
    };

    fn init(alloc: Allocator, matches: []const Candidate, limits: context_limits.Values) !SchemaLoads {
        const entries = try alloc.alloc(Entry, matches.len);
        @memset(entries, .{});
        var loads: SchemaLoads = .{ .entries = entries };
        errdefer loads.deinit(alloc);
        var remaining = limits.mcp_selected_schema_bytes.effectiveBytes();
        for (matches, entries, 0..) |match, *entry, index| {
            const projection = try selected_schema.project(alloc, match.tool.*, match.instructions, limits);
            const payload = switch (projection) {
                .selected, .rejected => |value| value,
            };
            entry.notice = payload.notice;
            if (projection == .rejected) {
                alloc.free(payload.model_output);
                continue;
            }
            if (payload.model_output.len > remaining) {
                alloc.free(payload.model_output);
                loads.exhausted_at = index;
                break;
            }
            errdefer alloc.free(payload.model_output);
            const name = try alloc.dupe(u8, match.tool.prefixed_name);
            entry.tool = .{ .name = name, .schema_json = payload.model_output, .mcp_binding = match.binding };
            remaining -= payload.model_output.len;
        }
        return loads;
    }

    fn none(alloc: Allocator, count: usize) !SchemaLoads {
        const entries = try alloc.alloc(Entry, count);
        @memset(entries, .{});
        return .{ .entries = entries };
    }

    fn deinit(loads: *SchemaLoads, alloc: Allocator) void {
        for (loads.entries) |entry| {
            if (entry.tool) |tool| tool.deinit(alloc);
            if (entry.notice) |notice| alloc.free(notice);
        }
        alloc.free(loads.entries);
        loads.* = undefined;
    }

    fn loaded(loads: *const SchemaLoads, index: usize) bool {
        return loads.entries[index].tool != null;
    }

    fn appendNotices(loads: *const SchemaLoads, alloc: Allocator, shown: usize, notice: *?[]u8) !void {
        for (loads.entries[0..shown], 0..) |entry, index| {
            if (entry.notice) |message| try appendSearchNotice(alloc, notice, message);
            if (loads.exhausted_at == index) {
                try appendSearchNotice(alloc, notice, "[context] Additional MCP schemas exceed the search loading budget; narrow the search or select a tool explicitly.");
            }
        }
    }

    fn take(loads: *SchemaLoads, alloc: Allocator, shown: usize) ![]const tool_mcp_runtime.SelectedTool {
        var count: usize = 0;
        for (loads.entries[0..shown]) |entry| count += @intFromBool(entry.tool != null);
        const out = try alloc.alloc(tool_mcp_runtime.SelectedTool, count);
        var next: usize = 0;
        for (loads.entries[0..shown]) |*entry| {
            if (entry.tool) |tool| {
                out[next] = tool;
                next += 1;
                entry.tool = null;
            }
        }
        return out;
    }
};

fn renderSearchResult(
    alloc: Allocator,
    matches: []const Candidate,
    selected_count: usize,
    total_matches: usize,
    next_cursor: ?[]const u8,
    description_limit: context_limits.Resolved,
    result_limit: context_limits.Resolved,
    loads: *const SchemaLoads,
    arguments: ?*const ArgumentRows,
    observed_bytes: usize,
    limit_triggered: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"tools\":[");
    for (matches[0..selected_count], 0..) |match, index| {
        if (index > 0) try out.writer.writeByte(',');
        try writeToolMetadataJson(alloc, &out.writer, match, description_limit, loads.loaded(index), ArgumentRows.field(arguments, index));
    }
    try out.writer.print(
        "],\"count\":{d},\"total_matches\":{d},\"more_available\":{s},\"next_cursor\":",
        .{ selected_count, total_matches, if (next_cursor != null) "true" else "false" },
    );
    try text_utils.writeJsonCompact(next_cursor, &out.writer);
    if (limit_triggered) {
        try out.writer.print(
            ",\"context_limit\":{{\"name\":\"mcp_search_result_bytes\",\"action\":\"omitted\",\"omitted_count\":{d},\"observed_bytes\":{d},\"effective_bytes\":{d},\"source\":",
            .{ matches.len - selected_count, observed_bytes, result_limit.effectiveBytes() },
        );
        try text_utils.writeJsonCompact(result_limit.source.label(), &out.writer);
        try out.writer.writeAll(",\"override\":\"--context-limit mcp_search_result_bytes=BYTES|off\"}");
    }
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

fn renderSearchNotice(
    alloc: Allocator,
    matches: []const Candidate,
    selected_count: usize,
    limits: context_limits.Values,
    observed_bytes: usize,
    result_limit_triggered: bool,
    loads: *const SchemaLoads,
) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (matches[0..selected_count], 0..) |match, index| {
        if (loads.loaded(index)) continue;
        const tool = match.tool;
        const encoded_description = try encodeScalarAlloc(alloc, tool.description);
        defer alloc.free(encoded_description);
        if (encoded_description.len <= limits.mcp_description_bytes.effectiveBytes()) continue;
        try out.writer.writeAll("[context] MCP description for \"");
        try model_context_encoding.writeScalar(&out.writer, tool.prefixed_name);
        try out.writer.print(
            "\" truncated: observed={d} bytes effective={d} bytes source={s}; override with --context-limit mcp_description_bytes=BYTES|off\n",
            .{ encoded_description.len, limits.mcp_description_bytes.effectiveBytes(), limits.mcp_description_bytes.source.label() },
        );
    }
    if (result_limit_triggered) {
        try out.writer.print("[context] MCP search omitted {d} tool(s) (", .{matches.len - selected_count});
        for (matches[selected_count..], 0..) |match, index| {
            if (index > 0) try out.writer.writeAll(", ");
            try model_context_encoding.writeScalar(&out.writer, match.tool.prefixed_name);
        }
        try out.writer.print(
            "): observed={d} bytes effective={d} bytes source={s}; override with --context-limit mcp_search_result_bytes=BYTES|off",
            .{ observed_bytes, limits.mcp_search_result_bytes.effectiveBytes(), limits.mcp_search_result_bytes.source.label() },
        );
    }
    return if (out.written().len > 0) try out.toOwnedSlice() else null;
}

fn writeToolMetadataJson(
    alloc: Allocator,
    writer: *std.Io.Writer,
    match: Candidate,
    description_limit: context_limits.Resolved,
    schema_loaded: bool,
    arguments: ArgumentsField,
) !void {
    const tool = match.tool;
    const bounded = try boundedEncodedScalar(
        alloc,
        tool.description,
        description_limit.effectiveBytes(),
    );
    defer alloc.free(bounded.text);
    try writer.writeAll("{\"name\":");
    try writeEncodedJsonScalar(alloc, writer, tool.prefixed_name);
    try writer.writeAll(",\"server\":");
    try writeEncodedJsonScalar(alloc, writer, match.server_name);
    try writer.writeAll(",\"description\":");
    try text_utils.writeJsonCompact(bounded.text, writer);
    try writer.writeAll(",\"usage\":[");
    for (tool.tags, 0..) |tag, index| {
        if (index > 0) try writer.writeByte(',');
        try writeEncodedJsonScalar(alloc, writer, tag);
    }
    try writer.writeByte(']');
    if (schema_loaded) {
        try writer.writeAll(",\"schema_loaded\":true");
    } else if (bounded.observed_bytes > description_limit.effectiveBytes()) {
        try writer.print(
            ",\"context_limit\":{{\"name\":\"mcp_description_bytes\",\"action\":\"truncated\",\"observed_bytes\":{d},\"effective_bytes\":{d},\"source\":",
            .{ bounded.observed_bytes, description_limit.effectiveBytes() },
        );
        try text_utils.writeJsonCompact(description_limit.source.label(), writer);
        try writer.writeAll(",\"override\":\"--context-limit mcp_description_bytes=BYTES|off\"}");
    }
    switch (arguments) {
        .none => {},
        .shown => {
            try writer.writeAll(",\"arguments\":");
            try writer.writeAll(tool.input_schema_json);
        },
        .omitted => try writer.writeAll(",\"open_for_arguments\":true"),
    }
    try writer.writeByte('}');
}

const BoundedEncodedScalar = struct {
    text: []u8,
    observed_bytes: usize,
};

fn boundedEncodedScalar(alloc: Allocator, value: []const u8, max_bytes: usize) !BoundedEncodedScalar {
    const encoded = try encodeScalarAlloc(alloc, value);
    errdefer alloc.free(encoded);
    const observed = encoded.len;
    if (observed <= max_bytes) return .{ .text = encoded, .observed_bytes = observed };

    var prefix_len = context_limits.utf8PrefixLength(encoded, max_bytes);
    if (std.mem.findScalarLast(u8, encoded[0..prefix_len], '&')) |amp_index| {
        if (std.mem.findScalar(u8, encoded[amp_index..prefix_len], ';') == null) prefix_len = amp_index;
    }
    return .{ .text = try alloc.realloc(encoded, prefix_len), .observed_bytes = observed };
}

const encodeScalarAlloc = model_context_encoding.scalarAlloc;
const writeEncodedJsonScalar = model_context_encoding.writeJsonScalar;

pub fn queryContainsCompleteIdentity(query: []const u8, identity: []const u8) bool {
    if (identity.len == 0 or identity.len > query.len) return false;

    var start: usize = 0;
    while (start <= query.len - identity.len) : (start += 1) {
        const end = start + identity.len;
        if (!std.ascii.eqlIgnoreCase(query[start..end], identity)) continue;
        if (start > 0 and tool_names.isIdentifierByte(query[start - 1])) continue;
        if (end < query.len and tool_names.isIdentifierByte(query[end])) continue;
        return true;
    }
    return false;
}

pub const AuthenticationRequired = union(enum) {
    oauth: []const u8,
    bearer_environment: []const u8,
};

pub fn writeAuthenticationRequired(alloc: Allocator, server_name: []const u8, required: AuthenticationRequired) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(
        "{\"tools\":[],\"count\":0,\"authentication_required\":{\"server\":",
    );
    try writeEncodedJsonScalar(alloc, &out.writer, server_name);
    switch (required) {
        .oauth => |guidance| {
            try out.writer.writeAll(",\"interactive\":true,\"message\":");
            try writeEncodedJsonScalar(alloc, &out.writer, guidance);
        },
        .bearer_environment => |variable| {
            try out.writer.writeAll(",\"interactive\":false,\"environment\":");
            try writeEncodedJsonScalar(alloc, &out.writer, variable);
            try out.writer.writeAll(",\"message\":\"Set this environment variable before starting fx.\"");
        },
    }
    try out.writer.writeAll("}}");
    return try out.toOwnedSlice();
}

pub fn missingEnvironmentText(alloc: Allocator, server_name: []const u8, variable: []const u8) Allocator.Error![]u8 {
    return alloc.print("MCP server '{s}' needs {s} set before fx starts.", .{ server_name, variable });
}

pub fn writeServerFailure(alloc: Allocator, server_name: []const u8, failure: []const u8) ![]u8 {
    const message = try alloc.print("MCP server '{s}' is unavailable: {s}", .{ server_name, failure });
    defer alloc.free(message);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(
        "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"state\":\"server_failed\",\"error\":",
    );
    try writeEncodedJsonScalar(alloc, &out.writer, message);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

pub fn writeServersChanged(alloc: Allocator, reason: []const u8) ![]u8 {
    const message = try alloc.print("MCP search is not available to this work: {s}", .{reason});
    defer alloc.free(message);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(
        "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null,\"state\":\"servers_changed\",\"error\":",
    );
    try writeEncodedJsonScalar(alloc, &out.writer, message);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

const lexical_relevance = @import("../shared/lexical_relevance.zig");

const SearchFixture = struct {
    names: [3][9]u8 = .{ "mcp_srv_a".*, "mcp_srv_b".*, "mcp_srv_c".* },
    descriptions: [3][3000]u8 = undefined,
    schema: [17]u8 = "{\"type\":\"object\"}".*,
    tools: [3]McpTool = undefined,
    candidates: [3]Candidate = undefined,

    fn init(f: *SearchFixture, description_bytes: [3]usize) void {
        for (&f.tools, &f.candidates, &f.names, &f.descriptions, description_bytes) |*tool, *candidate, *name, *description, len| {
            @memset(description, 'd');
            tool.* = .{ .original_name = name[8..], .prefixed_name = name, .description = description[0..len], .input_schema_json = &f.schema, .tags = &.{} };
            candidate.* = .{
                .server_name = "srv",
                .instructions = null,
                .tool = tool,
                .binding = .{ .runtime_generation = 1, .connection_generation = 1, .catalog_generation = 1, .auth_generation = 1 },
            };
        }
    }

    fn search(f: *const SearchFixture, alloc: Allocator, limits: context_limits.Values) !tool_mcp_runtime.SearchResult {
        const query = try lexical_relevance.prepare("");
        return rank(alloc, &f.candidates, .{ .query = &query, .kind = .mcp, .server = "srv" }, limits, null);
    }

    fn fullDescription(f: *const SearchFixture, name: []const u8) []const u8 {
        for (f.tools) |tool| if (std.mem.eql(u8, tool.prefixed_name, name)) return tool.description;
        unreachable;
    }
};
