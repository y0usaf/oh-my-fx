const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const types = @import("../../core/shared/types.zig");
const display_width = @import("../../core/shared/display_width.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const ui_render = @import("../render.zig");
const code_highlight = @import("../../core/agent/presentation/code_highlight.zig");
const code_highlight_languages = @import("../../core/agent/presentation/code_highlight_languages.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const json_decode = @import("../../core/shared/json_decode.zig");
const json_depth = @import("../../core/shared/json_depth.zig");
const command_lex = @import("../../core/shell_command/command_lex.zig");
const tooling_presentation = @import("../../core/tooling/tool_presentation.zig");
const toolbox = @import("../../core/tooling/toolbox.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const subagent_domain = @import("../../core/subagent/domain.zig");
const command_replay_store = @import("../../core/session/command_replay_store.zig");
const read_tool_result_presentation = @import("../../core/tooling/read_tool_result_presentation.zig");
const mcp_tool_names = @import("../../core/mcp/tool_names.zig");
const skill_invocation = @import("../../core/skills/skill_invocation.zig");
const session_adapter = @import("../../core/session/session_adapter.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const TranscriptEntry = transcript_blocks.TranscriptEntry;
const ToolDetailRecord = transcript_blocks.ToolDetailRecord;
const cancellation_follow_up = " · What can fx do differently?";
const cancelled_label = "Cancelled";

pub const Projection = struct {
    entry_actions: std.ArrayList(transcript_blocks.EntryRenderAction) = .empty,
    owned_overrides: std.ArrayList(OwnedOverride) = .empty,

    pub fn deinit(self: *Projection, alloc: std.mem.Allocator) void {
        for (self.owned_overrides.items) |owned| {
            alloc.free(owned.bytes);
            alloc.free(owned.line_provenance);
        }
        self.owned_overrides.deinit(alloc);
        self.entry_actions.deinit(alloc);
        self.* = undefined;
    }

    fn setOwnedOverride(
        self: *Projection,
        alloc: std.mem.Allocator,
        entry_index: usize,
        kind: transcript_blocks.TranscriptBlockKind,
        bytes: []u8,
    ) !void {
        errdefer alloc.free(bytes);
        try self.owned_overrides.append(alloc, .{
            .entry_index = entry_index,
            .bytes = bytes,
        });
        self.entry_actions.items[entry_index] = .{ .override = .{
            .kind = kind,
            .bytes = bytes,
        } };
    }

    fn setOwnedGroup(self: *Projection, alloc: std.mem.Allocator, index: usize, group: GroupBlock) !void {
        errdefer alloc.free(group.lines);
        try self.setOwnedOverride(alloc, index, .tool_status, group.bytes);
        self.owned_overrides.items[self.owned_overrides.items.len - 1].line_provenance = group.lines;
        self.entry_actions.items[index].override.line_provenance = group.lines;
    }

    fn appendOwnedOverride(
        self: *Projection,
        alloc: std.mem.Allocator,
        kind: transcript_blocks.TranscriptBlockKind,
        bytes: []u8,
    ) !void {
        const entry_index = self.entry_actions.items.len;
        errdefer alloc.free(bytes);
        try self.entry_actions.ensureUnusedCapacity(alloc, 1);
        try self.owned_overrides.append(alloc, .{
            .entry_index = entry_index,
            .bytes = bytes,
        });
        self.entry_actions.appendAssumeCapacity(.{ .override = .{
            .kind = kind,
            .bytes = bytes,
        } });
    }

    pub fn replaceSuffix(
        self: *Projection,
        alloc: std.mem.Allocator,
        start_index: usize,
        suffix: *Projection,
    ) !void {
        std.debug.assert(start_index <= self.entry_actions.items.len);
        try self.entry_actions.ensureTotalCapacity(
            alloc,
            start_index + suffix.entry_actions.items.len,
        );
        var retained_owned_count: usize = 0;
        for (self.owned_overrides.items) |owned| {
            if (owned.entry_index < start_index) retained_owned_count += 1;
        }
        try self.owned_overrides.ensureTotalCapacity(
            alloc,
            retained_owned_count + suffix.owned_overrides.items.len,
        );

        var retained_index: usize = 0;
        for (self.owned_overrides.items) |owned| {
            if (owned.entry_index < start_index) {
                self.owned_overrides.items[retained_index] = owned;
                retained_index += 1;
            } else {
                alloc.free(owned.bytes);
                alloc.free(owned.line_provenance);
            }
        }
        self.owned_overrides.items.len = retained_index;
        self.entry_actions.items.len = start_index;
        for (suffix.entry_actions.items) |action| {
            self.entry_actions.appendAssumeCapacity(action);
        }
        for (suffix.owned_overrides.items) |owned| {
            self.owned_overrides.appendAssumeCapacity(.{
                .entry_index = start_index + owned.entry_index,
                .bytes = owned.bytes,
                .line_provenance = owned.line_provenance,
            });
        }
        suffix.entry_actions.items.len = 0;
        suffix.owned_overrides.items.len = 0;
    }
};

const OwnedOverride = struct {
    entry_index: usize,
    bytes: []u8,
    line_provenance: []const transcript_blocks.LineProvenance = &.{},
};

pub const SummaryStyle = struct {
    marker_style: []const u8 = "",
    text_style: []const u8 = "",
    reset_style: []const u8 = "",
    failure_style: []const u8 = "",
};

const BuildStats = struct {
    detail_lookups: usize = 0,
};

const ProjectionMode = enum { compact, expanded };

const category_labels = [_][]const u8{
    "read",
    "list",
    "write",
    "edit",
    "open",
    "command",
    "subagent call",
    "browser",
    "MCP call",
};
const command_category_index = 5;
const subagent_category_index = 6;
const mcp_category_index = 8;

const Summary = struct {
    total: usize = 0,
    categories: [category_labels.len]usize = @splat(0),
    failed: usize = 0,
    timed_out: usize = 0,
    denied: usize = 0,
    cancelled: usize = 0,
    completion_unreported: usize = 0,
    not_executed: usize = 0,
};

const PresentationGroup = struct {
    anchor_index: usize,
    breaks_before: usize = 0,
    status_indices: std.ArrayList(usize) = .empty,
    summary: Summary = .{},

    fn deinit(self: *PresentationGroup, alloc: std.mem.Allocator) void {
        self.status_indices.deinit(alloc);
        self.* = undefined;
    }
};

fn categoryIndex(kind: types.ToolActivityKind) ?usize {
    return switch (kind) {
        .read => 0,
        .list => 1,
        .write => 2,
        .edit => 3,
        .open => 4,
        .command => command_category_index,
        .subagent => subagent_category_index,
        .ask => null,
        .mcp => mcp_category_index,
    };
}

noinline fn detailForEntry(
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    entry_id: u32,
    stats: ?*BuildStats,
) ?*const ToolDetailRecord {
    if (stats) |value| value.detail_lookups += 1;
    const index = detail_indices.get(entry_id) orelse return null;
    return &details[index];
}

fn toolStatusEntryId(entry: TranscriptEntry) ?u32 {
    return switch (entry) {
        .raw_bytes => |raw| if (raw.class == .tool_status) raw.id else null,
        else => null,
    };
}

fn skipSgrSequence(text: []const u8, index: *usize) bool {
    if (index.* + 2 > text.len or text[index.*] != 0x1b or text[index.* + 1] != '[') {
        return false;
    }
    var end = index.* + 2;
    while (end < text.len and (text[end] < 0x40 or text[end] > 0x7e)) : (end += 1) {}
    if (end == text.len or text[end] != 'm') return false;
    index.* = end + 1;
    return true;
}

fn rawStatusNamesAskTool(text: []const u8) bool {
    var index: usize = 0;
    while (skipSgrSequence(text, &index)) {}
    const label = "● ask_user_question";
    if (!std.mem.startsWith(u8, text[index..], label)) return false;
    index += label.len;
    while (skipSgrSequence(text, &index)) {}
    return std.mem.eql(u8, text[index..], "") or
        std.mem.eql(u8, text[index..], "\n") or
        std.mem.eql(u8, text[index..], "\r\n");
}

fn statusNamesAsk(entry: TranscriptEntry, detail: ?*const ToolDetailRecord) bool {
    if (detail) |record| {
        return record.activity_kind == .ask or
            std.mem.eql(u8, record.tool_name, "ask_user_question");
    }
    return switch (entry) {
        .raw_bytes => |raw| rawStatusNamesAskTool(raw.bytes),
        else => false,
    };
}

fn stoppedQuestionRow(alloc: std.mem.Allocator, detail: ?*const ToolDetailRecord, entry_id: u32, cols: u16, style: SummaryStyle) !?GroupBlock {
    const record = detail orelse return null;
    if (record.outcome != .failed) return null;
    if (!record.stopped_question) {
        if (!std.mem.eql(u8, record.result orelse return null, session_adapter.unfinished_tool_output)) return null;
    }
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const row = try std.mem.concat(scratch, u8, &.{
        "● ",
        try inFailureStyle(scratch, "Couldn't ask you", style),
        style.text_style,
        " · ",
        try inFailureStyle(scratch, "fx stopped", style),
    });
    const bytes = try applySummaryStyle(alloc, try clipSummary(scratch, row, cols), style);
    errdefer alloc.free(bytes);
    const lines = try alloc.alloc(transcript_blocks.LineProvenance, 1);
    lines[0] = .{ .entry = .{ .entry_id = entry_id, .entry_class = .tool_status, .projection_part = .group_header } };
    return .{ .bytes = bytes, .lines = lines };
}

test "a question fx stopped before the person answered says so after a resume" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Failed\n", .class = .tool_status } }};
    var details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("ask_user_question"),
        .activity_kind = .ask,
        .arguments_json = @constCast("{\"questions\":[{\"question\":\"Ship it?\"}]}"),
        .result = @constCast(session_adapter.unfinished_tool_output),
        .outcome = .failed,
        .origin = .recorded,
    }};
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("● Couldn't ask you · fx stopped", std.mem.trim(u8, text, "\n"));

    details[0].result = @constCast("{\"error\":\"no terminal to ask in\"}");
    var other = try build(alloc, &entries, &details, 120);
    defer other.deinit(alloc);
    try std.testing.expect(other.entry_actions.items[0] == .keep);
}

fn isSubagentUpdateRow(detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    return record.subagent_report;
}

const RunRow = enum { joins, stays_out, ends };

fn runRow(entry: TranscriptEntry, detail: ?*const ToolDetailRecord, updates_run: bool) RunRow {
    if (statusNamesAsk(entry, detail)) return .ends;
    if (isSubagentUpdateRow(detail) == updates_run) return .joins;
    return if (updates_run) .ends else .stays_out;
}

fn isAttachedEntry(entry: TranscriptEntry) bool {
    return switch (entry) {
        .raw_bytes => |raw| raw.class == .command_output or raw.class == .diff_block,
        else => false,
    };
}

fn isTransparentCompactEntry(entry: TranscriptEntry) bool {
    if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) return true;
    return switch (entry) {
        .assistant_turn => |assistant| assistant.segments.text.items.len == 0,
        else => false,
    };
}

fn commandProcessFailed(record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .command) return false;
    const presentation = record.command_process_presentation orelse return false;
    return switch (presentation) {
        .exit_code => |code| code != 0,
        .signal, .timed_out, .output_capture_failed => true,
    };
}

fn commandProcessTimedOut(record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .command) return false;
    const presentation = record.command_process_presentation orelse return false;
    return presentation == .timed_out;
}

fn observeTool(summary: *Summary, detail: ?*const ToolDetailRecord) void {
    summary.total += 1;
    const record = detail orelse return;
    if (record.activity_kind) |kind| {
        if (categoryIndex(kind)) |index| summary.categories[index] += 1;
    }
    if (record.fallback_disposition) |disposition| {
        switch (disposition) {
            .completion_unreported => summary.completion_unreported += 1,
            .not_executed => summary.not_executed += 1,
        }
        return;
    }
    const process_failed = commandProcessFailed(record);
    const process_timed_out = commandProcessTimedOut(record);
    if (record.outcome) |outcome| {
        switch (outcome) {
            .completed => {
                if (process_timed_out)
                    summary.timed_out += 1
                else if (process_failed)
                    summary.failed += 1;
            },
            .failed => {
                if (process_timed_out)
                    summary.timed_out += 1
                else
                    summary.failed += 1;
            },
            .denied => summary.denied += 1,
            .cancelled => summary.cancelled += 1,
            .deferred => {},
        }
    }
}

noinline fn appendSegment(writer: *std.Io.Writer, count: usize, label: []const u8) !void {
    if (count == 0) return;
    try writeCount(writer, " · ", count, " ");
    try writer.writeAll(label);
}

noinline fn writeCount(writer: *std.Io.Writer, before: []const u8, count: usize, after: []const u8) !void {
    try writer.print("{s}{d}{s}", .{ before, count, after });
}

const still_running_label = "Still running";

fn commandStillRunning(scratch: std.mem.Allocator, entry: TranscriptEntry) !bool {
    const status = try entryStatus(scratch, entry) orelse return false;
    return std.mem.startsWith(u8, status, still_running_label ++ " ");
}

fn entryStatus(scratch: std.mem.Allocator, entry: TranscriptEntry) !?[]const u8 {
    return switch (entry) {
        .raw_bytes => |raw| try normalizeCanonicalStatus(scratch, raw.bytes),
        else => null,
    };
}

fn normalizeCanonicalStatus(
    scratch: std.mem.Allocator,
    text: []const u8,
) !?[]const u8 {
    var index: usize = 0;
    while (skipSgrSequence(text, &index)) {}
    const marker = for (status_markers) |candidate| {
        if (std.mem.startsWith(u8, text[index..], candidate)) break candidate;
    } else return null;
    index += marker.len;
    while (skipSgrSequence(text, &index)) {}
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}

    var out: std.Io.Writer.Allocating = .init(scratch);
    errdefer out.deinit();
    while (index < text.len) {
        if (skipSgrSequence(text, &index)) continue;
        const byte = text[index];
        if (byte == '\n' or byte == '\r') break;
        if (byte >= 0x20) try out.writer.writeByte(byte);
        index += 1;
    }
    const owned = try out.toOwnedSlice();
    var phrase = std.mem.trim(u8, owned, status_blank_bytes);
    if (std.mem.endsWith(u8, phrase, cancellation_follow_up)) {
        phrase = std.mem.trimEnd(u8, phrase[0 .. phrase.len - cancellation_follow_up.len], status_blank_bytes);
    }
    return if (phrase.len == 0) null else phrase;
}

const status_blank_bytes = " \t";

fn cancelledNotice(scratch: std.mem.Allocator, raw: []const u8, name: []const u8) !?[]const u8 {
    var index: usize = 0;
    while (skipSgrSequence(raw, &index)) {}
    const marker = for (status_markers) |candidate| {
        if (std.mem.startsWith(u8, raw[index..], candidate)) break candidate;
    } else return null;
    index += marker.len;
    while (true) {
        if (skipSgrSequence(raw, &index)) continue;
        if (index < raw.len and raw[index] == ' ') {
            index += 1;
            continue;
        }
        break;
    }
    if (!std.mem.startsWith(u8, raw[index..], cancelled_label)) return null;
    const kept_end = index + cancelled_label.len;
    const tail_at = std.mem.findLast(u8, raw[kept_end..], cancellation_follow_up) orelse
        std.mem.trimEnd(u8, raw[kept_end..], "\r\n").len;
    var out: std.Io.Writer.Allocating = .init(scratch);
    errdefer out.deinit();
    try out.writer.writeAll(raw[0..kept_end]);
    if (name.len > 0) try out.writer.print(" {s}", .{name});
    var cursor = kept_end;
    while (cursor < kept_end + tail_at) {
        const start = cursor;
        if (skipSgrSequence(raw, &cursor)) {
            try out.writer.writeAll(raw[start..cursor]);
        } else cursor += 1;
    }
    try out.writer.writeAll(raw[kept_end + tail_at ..]);
    return try out.toOwnedSlice();
}

const status_markers = [_][]const u8{ "●", "▪", "■", "⊘", "↻" };

fn statusMarker(entry: TranscriptEntry) []const u8 {
    const text = switch (entry) {
        .raw_bytes => |raw| raw.bytes,
        else => return "●",
    };
    var index: usize = 0;
    while (skipSgrSequence(text, &index)) {}
    const marker = for (status_markers) |candidate| {
        if (std.mem.startsWith(u8, text[index..], candidate)) break candidate;
    } else return "●";
    index += marker.len;
    while (skipSgrSequence(text, &index)) {}
    return text[0..index];
}

fn normalizeStatusPhrase(
    scratch: std.mem.Allocator,
    text: []const u8,
) !?[]const u8 {
    if (try normalizeCanonicalStatus(scratch, text)) |phrase| return phrase;
    var out: std.Io.Writer.Allocating = .init(scratch);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < text.len) {
        if (skipSgrSequence(text, &index)) continue;
        const byte = text[index];
        if (byte == '\n' or byte == '\r') break;
        if (byte >= 0x20) try out.writer.writeByte(byte);
        index += 1;
    }
    const owned = try out.toOwnedSlice();
    const phrase = std.mem.trim(u8, owned, " \t");
    return if (phrase.len == 0) null else phrase;
}

fn subagentStatusContinuation(
    entry: TranscriptEntry,
    detail: ?*const ToolDetailRecord,
) ?[]const u8 {
    const record = detail orelse return null;
    if (record.activity_kind != .subagent) return null;
    const text = switch (entry) {
        .raw_bytes => |raw| raw.bytes,
        else => return null,
    };
    const newline = findByte(text, '\n') orelse return null;
    const continuation = std.mem.trim(u8, text[newline + 1 ..], " \t\r\n");
    return if (continuation.len == 0) null else continuation;
}

fn clipSummary(
    alloc: std.mem.Allocator,
    text: []const u8,
    cols: u16,
) ![]u8 {
    if (display_width.visibleWidthIgnoringAnsi(text) <= cols) return try alloc.dupe(u8, text);
    if (cols == 0) return try alloc.dupe(u8, "");
    if (cols == 1) return try alloc.dupe(u8, "…");
    const prefix = display_width.prefixByWidthIgnoringAnsi(text, cols - 1);
    const clipped = try std.mem.concat(alloc, u8, &.{ prefix, if (transcript_blocks.linkOpenAfter(prefix)) link_close else "", "…" });
    if (std.mem.find(u8, clipped, "\x1b") == null or std.mem.endsWith(u8, clipped, "\x1b[0m"))
        return clipped;
    defer alloc.free(clipped);
    return try std.mem.concat(alloc, u8, &.{ clipped, "\x1b[0m" });
}

const StatToken = struct {
    start: usize,
    added: bool,
};

noinline fn entryShowsDiffStats(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) !bool {
    return try fileChangeOf(scratch, detail) != null;
}

const FileChange = struct { tool: []const u8, arguments: ?[]const u8 };

fn isFileChangeTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "write_file") or std.mem.eql(u8, name, "edit_file");
}

fn fileChangeOf(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) !?FileChange {
    const record = detail orelse return null;
    if (isFileChangeTool(record.tool_name)) return .{ .tool = record.tool_name, .arguments = record.arguments_json };
    const run = (try toolbox.carriedCall(scratch, record.tool_name, record.arguments_json orelse return null)) orelse return null;
    if (!isFileChangeTool(run.name)) return null;
    return .{ .tool = run.name, .arguments = run.arguments_json };
}

fn statusFilePath(record: *const ToolDetailRecord, phrase: []const u8) ?[]const u8 {
    if (record.outcome) |outcome| {
        if (outcome != .completed) return null;
    } else if (storyHasArgs(record)) return null;
    const named = std.mem.trimEnd(u8, if (diffStatsSuffixStart(phrase)) |at| phrase[0..at] else phrase, " ");
    const space = findByte(named, ' ') orelse return null;
    const path = named[space + 1 ..];
    if (std.Io.Dir.path.basename(path).len == 0) return null;
    return path;
}

fn normalizedPath(scratch: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.startsWith(u8, path, "/")) try out.append(scratch, '/');
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (out.items.len > 0 and out.items[out.items.len - 1] != '/') try out.append(scratch, '/');
        try out.appendSlice(scratch, part);
    }
    if (std.mem.eql(u8, out.items, path)) return path;
    return out.items;
}

fn fileChangeIdentity(scratch: std.mem.Allocator, record: *const ToolDetailRecord, named: []const u8) !StoryIdentity {
    const alias = try normalizedPath(scratch, named);
    return .{ .kind = .edit, .key = record.resolved_path orelse alias, .alias = alias };
}

test "an edit row's file key is the same for each way a call names the file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "src/main.zig", "./src/main.zig", "src//main.zig", "src/./main.zig", "src/main.zig/" }) |path| {
        try std.testing.expectEqualStrings("src/main.zig", try normalizedPath(arena, path));
    }
    try std.testing.expectEqualStrings("/w/src/main.zig", try normalizedPath(arena, "/w/./src//main.zig"));
    try std.testing.expectEqualStrings("../src/main.zig", try normalizedPath(arena, "./../src/main.zig"));

    const completed = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed };
    try std.testing.expectEqualStrings("tsec/main.tse", statusFilePath(&completed, "Edited tsec/main.tse +1 / -7").?);
    try std.testing.expectEqualStrings("tsec/main.tse", statusFilePath(&completed, "Edited tsec/main.tse -7").?);
    try std.testing.expectEqualStrings("tsec/main.tse", statusFilePath(&completed, "Wrote tsec/main.tse").?);
    try std.testing.expect(statusFilePath(&completed, "Edited") == null);
    var running = completed;
    running.outcome = null;
    try std.testing.expectEqualStrings("tsec/main.tse", statusFilePath(&running, "Editing tsec/main.tse").?);
    try std.testing.expect(statusFilePath(&running, "Editing") == null);
    running.arguments_json = @constCast("{\"path\":\"tsec/main.tse\"}");
    try std.testing.expect(statusFilePath(&running, "Editing tsec/main.tse") == null);
    var failed = completed;
    failed.outcome = .failed;
    try std.testing.expect(statusFilePath(&failed, "Failed tsec/main.tse: old_string not found") == null);
}

test "edits read by their file whether their records keep toolbox's run or no arguments" {
    const alloc = std.testing.allocator;
    const Edit = struct { path: []const u8, stats: []const u8 };
    const edits = [_]Edit{
        .{ .path = "tsec/selfhost/checker-types.tse", .stats = "+1 / -7" },
        .{ .path = "tsec/selfhost/checker-types.tse", .stats = "+48 / -100" },
        .{ .path = "tsec/selfhost/checker-types.tse", .stats = "+38 / -78" },
        .{ .path = "tsec/selfhost/checker-world.tse", .stats = "+1 / -7" },
        .{ .path = "tsec/selfhost/checker-world.tse", .stats = "+1 / -7" },
        .{ .path = "tsec/selfhost/checker-world.tse", .stats = "+5 / -11" },
        .{ .path = "tsec/selfhost/checker.tse", .stats = "-7" },
        .{ .path = "tsec/selfhost/checker-resolve.tse", .stats = "+1 / -7" },
        .{ .path = "tsec/test/query-codegen.ts", .stats = "+1 / -7" },
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries: [edits.len + 1]TranscriptEntry = undefined;
    var direct: [edits.len]ToolDetailRecord = undefined;
    for (edits, 0..) |edit, index| {
        const id: u32 = @intCast(index + 1);
        entries[index] = .{ .raw_bytes = .{ .id = id, .bytes = try std.mem.concat(arena, u8, &.{ "● Edited ", edit.path, " ", edit.stats, "\n" }), .class = .tool_status } };
        const arguments = try std.mem.concat(arena, u8, &.{ "{\"path\":\"", edit.path, "\",\"old_string\":\"a\",\"new_string\":\"b\"}" });
        direct[index] = .{ .entry_id = id, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = arguments, .outcome = .completed };
    }
    entries[edits.len] = .{ .raw_bytes = .{ .id = 99, .bytes = "  2s", .class = .turn_summary } };
    var through_toolbox = direct;
    var without_arguments = direct;
    for (&through_toolbox, &without_arguments) |*run, *bare| {
        run.tool_name = @constCast("toolbox");
        run.arguments_json = try std.mem.concat(arena, u8, &.{ "{\"run\":\"edit_file\",\"arguments\":", run.arguments_json.?, "}" });
        bare.arguments_json = null;
    }
    const want =
        "\n● Edited files\n" ++
        "├ Edited checker-types.tse +87/-185 · 3 edits\n" ++
        "├ Edited checker-world.tse +7/-25 · 3 edits\n" ++
        "├ Edited checker.tse -7\n" ++
        "├ Edited checker-resolve.tse +1/-7\n" ++
        "└ Edited query-codegen.ts +1/-7\n" ++
        "  5 files changed +96 -231 · 2s";
    for ([_][]const ToolDetailRecord{ &direct, &through_toolbox, &without_arguments }) |details| {
        const text = try groupTextForTest(alloc, &entries, details);
        defer alloc.free(text);
        errdefer std.debug.print("group of {s} records:\n{s}\n", .{ details[0].tool_name, text });
        try std.testing.expectEqualStrings(want, text);
    }
}

test "an edit row joins every way its calls named one file, and same-named files in other folders stay apart" {
    const alloc = std.testing.allocator;
    const Edit = struct { named: []const u8, changed: []const u8, outcome: ?types.ToolOutcomeKind = .completed };
    const edits = [_]Edit{
        .{ .named = "tsec/selfhost/a.tse", .changed = "tsec/selfhost/a.tse" },
        .{ .named = "./tsec/selfhost/a.tse", .changed = "tsec/selfhost/a.tse" },
        .{ .named = "/w/tsec/selfhost/a.tse", .changed = "tsec/selfhost/a.tse" },
        .{ .named = "tsec/test/a.tse", .changed = "tsec/test/a.tse" },
        .{ .named = "/tmp/notes.md", .changed = "/private/tmp/notes.md" },
        .{ .named = "/private/tmp/notes.md", .changed = "/private/tmp/notes.md" },
        .{ .named = "/w/tsec/selfhost/a.tse", .changed = "", .outcome = null },
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries: [edits.len + 1]TranscriptEntry = undefined;
    var details: [edits.len]ToolDetailRecord = undefined;
    for (edits, 0..) |edit, index| {
        const id: u32 = @intCast(index + 1);
        const status = if (edit.outcome == null) try std.mem.concat(arena, u8, &.{ "● Editing ", edit.named, "\n" }) else try std.mem.concat(arena, u8, &.{ "● Edited ", edit.named, " +1 / -7\n" });
        entries[index] = .{ .raw_bytes = .{ .id = id, .bytes = status, .class = .tool_status } };
        details[index] = .{
            .entry_id = id,
            .tool_name = @constCast("edit_file"),
            .activity_kind = .edit,
            .arguments_json = try std.mem.concat(arena, u8, &.{ "{\"path\":\"", edit.named, "\",\"old_string\":\"a\",\"new_string\":\"b\"}" }),
            .resolved_path = if (edit.outcome == null) null else @constCast(edit.changed),
            .outcome = edit.outcome,
        };
    }
    entries[edits.len] = .{ .raw_bytes = .{ .id = 99, .bytes = "  2s", .class = .turn_summary } };
    const text = try groupTextForTest(alloc, entries[0..edits.len], &details);
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    try std.testing.expectEqualStrings(
        "\n● Editing files\n" ++
            "├ Editing a.tse +3/-21 · 4 edits\n" ++
            "├ Edited a.tse +1/-7\n" ++
            "└ Edited notes.md +2/-14 · 2 edits",
        text,
    );
    details[edits.len - 1].outcome = .completed;
    details[edits.len - 1].resolved_path = @constCast("tsec/selfhost/a.tse");
    entries[edits.len - 1].raw_bytes.bytes = "● Edited /w/tsec/selfhost/a.tse +1 / -7\n";
    const ended = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(ended);
    errdefer std.debug.print("ended group:\n{s}\n", .{ended});
    try std.testing.expectEqualStrings(
        "\n● Edited files\n" ++
            "├ Edited a.tse +4/-28 · 4 edits\n" ++
            "├ Edited a.tse +1/-7\n" ++
            "└ Edited notes.md +2/-14 · 2 edits\n" ++
            "  3 files changed +7 -49 · 2s",
        ended,
    );
}

fn trailingStatToken(text: []const u8) ?StatToken {
    var index = text.len;
    while (index > 0 and std.ascii.isDigit(text[index - 1])) : (index -= 1) {}
    if (index == text.len) return null;
    if (index < 2) return null;
    const sign = text[index - 1];
    if (sign != '+' and sign != '-') return null;
    const token: StatToken = .{ .start = index - 1, .added = sign == '+' };
    if (text[index - 2] == ' ') return token;
    if (sign == '-' and text[index - 2] == '/') if (trailingStatToken(text[0 .. index - 2])) |first| if (first.added) return token;
    return null;
}

fn pairedAddedStat(text: []const u8, last: StatToken) ?StatToken {
    if (last.added or last.start < 2) return null;
    const before_slash = if (text[last.start - 1] == '/')
        text[0 .. last.start - 1]
    else if (text[last.start - 2] == '/')
        std.mem.trimEnd(u8, text[0 .. last.start - 2], " ")
    else
        return null;
    const first = trailingStatToken(before_slash) orelse return null;
    return if (first.added) first else null;
}

fn statEnd(text: []const u8, token: StatToken) usize {
    var end = token.start + 1;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return end;
}

fn statValue(text: []const u8, token: StatToken) usize {
    return std.fmt.parseInt(usize, text[token.start + 1 .. statEnd(text, token)], 10) catch 0;
}

fn diffStatsSuffixStart(text: []const u8) ?usize {
    const last = trailingStatToken(text) orelse return null;
    const first = pairedAddedStat(text, last) orelse last;
    return first.start - 1;
}

fn clipKeepingDiffStats(
    alloc: std.mem.Allocator,
    text: []const u8,
    cols: u16,
) ![]u8 {
    if (display_width.visibleWidthIgnoringAnsi(text) <= cols) return try alloc.dupe(u8, text);
    const suffix_start = diffStatsSuffixStart(text) orelse return clipSummary(alloc, text, cols);
    const suffix = text[suffix_start..];
    const suffix_width = display_width.visibleWidthIgnoringAnsi(suffix);
    if (suffix_width * 2 > cols) return clipSummary(alloc, text, cols);
    const phrase = try clipSummary(alloc, text[0..suffix_start], @intCast(cols - suffix_width));
    defer alloc.free(phrase);
    return try std.mem.concat(alloc, u8, &.{ phrase, suffix });
}

fn accentTrailingDiffStats(
    alloc: std.mem.Allocator,
    text: []const u8,
    ambient_style: []const u8,
) ![]u8 {
    const added_style = ui_render.diff_added_marker_style;
    const removed_style = ui_render.diff_removed_marker_style;
    if (added_style.len == 0 and removed_style.len == 0) return try alloc.dupe(u8, text);
    const reset = "\x1b[0m";

    const last = trailingStatToken(text) orelse return try alloc.dupe(u8, text);
    if (pairedAddedStat(text, last)) |first| {
        const first_end = statEnd(text, first);
        return try std.mem.concat(alloc, u8, &.{
            text[0..first.start],
            added_style,
            text[first.start..first_end],
            reset,
            ambient_style,
            text[first_end..last.start],
            removed_style,
            text[last.start..],
            reset,
        });
    }
    const style = if (last.added) added_style else removed_style;
    if (style.len == 0) return try alloc.dupe(u8, text);
    return try std.mem.concat(alloc, u8, &.{
        text[0..last.start],
        style,
        text[last.start..],
        reset,
    });
}

fn applySummaryStyle(
    alloc: std.mem.Allocator,
    text: []const u8,
    style: SummaryStyle,
) ![]u8 {
    if (style.marker_style.len == 0 and
        style.text_style.len == 0 and
        style.reset_style.len == 0)
    {
        return try alloc.dupe(u8, text);
    }

    const marker = "●";
    if (!std.mem.startsWith(u8, text, marker)) return try alloc.dupe(u8, text);
    var content_start = marker.len;
    const has_separator = content_start < text.len and text[content_start] == ' ';
    if (has_separator) content_start += 1;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(style.marker_style);
    try out.writer.writeAll(marker);
    try out.writer.writeAll(style.reset_style);
    if (content_start < text.len) {
        if (has_separator) try out.writer.writeByte(' ');
        try out.writer.writeAll(style.text_style);
        try out.writer.writeAll(text[content_start..]);
        try out.writer.writeAll(style.reset_style);
    }
    return try out.toOwnedSlice();
}

fn formatGroupHeader(
    alloc: std.mem.Allocator,
    summary: Summary,
    cols: u16,
    style: SummaryStyle,
) ![]u8 {
    const plain = try formatGroupSummary(alloc, summary);
    defer alloc.free(plain);
    const clipped = try clipSummary(alloc, plain, cols);
    defer alloc.free(clipped);
    return applySummaryStyle(alloc, clipped, style);
}

fn formatGroupSummary(alloc: std.mem.Allocator, summary: Summary) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try writeCount(&out.writer, "● ", summary.total, if (summary.total == 1) " tool call" else " tool calls");
    var emitted: [category_labels.len]bool = @splat(false);
    for (0..category_labels.len) |_| {
        var next_index: ?usize = null;
        for (summary.categories, 0..) |count, index| {
            if (count == 0 or emitted[index]) continue;
            if (next_index == null or count > summary.categories[next_index.?]) {
                next_index = index;
            }
        }
        const index = next_index orelse break;
        emitted[index] = true;
        const count = summary.categories[index];
        const label = if (count == 1) category_labels[index] else switch (index) {
            command_category_index => "commands",
            subagent_category_index => "subagent calls",
            mcp_category_index => "MCP calls",
            else => category_labels[index],
        };
        try appendSegment(&out.writer, count, label);
    }
    try appendSegment(&out.writer, summary.completion_unreported, "unreported");
    try appendSegment(&out.writer, summary.not_executed, "not executed");
    try appendSegment(&out.writer, summary.timed_out, "timed out");
    try appendSegment(&out.writer, summary.failed, "failed");
    try appendSegment(&out.writer, summary.denied, "denied");
    try appendSegment(&out.writer, summary.cancelled, "cancelled");
    return out.toOwnedSlice();
}

noinline fn writeTerminalSafe(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.print("{f}", .{text_utils.terminalSafe(text)});
}

fn terminalSafeText(scratch: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    writeTerminalSafe(&out.writer, text) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn terminalSafeOrSame(scratch: std.mem.Allocator, text: []const u8) ![]const u8 {
    for (text) |byte| {
        if (byte < 0x20 or byte >= 0x7f) break;
    } else return text;
    return if (text_utils.isTerminalSafe(text)) text else try terminalSafeText(scratch, text);
}

noinline fn findByte(text: []const u8, byte: u8) ?usize {
    return std.mem.findScalar(u8, text, byte);
}

fn storySafeLine(scratch: std.mem.Allocator, text: []const u8, max_bytes: usize) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    var index: usize = 0;
    var pending_space = false;
    var cut = false;
    while (index < text.len) {
        const byte = text[index];
        if (byte == 0x1b) {
            index = display_width.ansiSequenceEnd(text, index);
            continue;
        }
        if (byte < 0x20 or byte == 0x7f or byte == ' ') {
            pending_space = out.written().len > 0;
            index += 1;
            continue;
        }
        if (out.written().len >= max_bytes) {
            cut = true;
            break;
        }
        if (pending_space) try out.writer.writeByte(' ');
        pending_space = false;
        try out.writer.writeByte(byte);
        index += 1;
    }
    var written = out.written();
    var end = written.len;
    while (end > 0 and (written[end - 1] & 0xC0) == 0x80) end -= 1;
    if (end > 0 and written[end - 1] >= 0xC0) {
        const lead = written[end - 1];
        const need: usize = if (lead >= 0xF0) 4 else if (lead >= 0xE0) 3 else 2;
        if (written.len - (end - 1) < need) written = written[0 .. end - 1];
    }
    const safe = try terminalSafeText(scratch, written);
    return if (cut) std.mem.concat(scratch, u8, &.{ safe, "…" }) else safe;
}

test "a reason cut at its byte cap ends with an ellipsis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cap = 8;
    try std.testing.expectEqualStrings("abcdefgh", try storySafeLine(a, "abcdefgh", cap));
    try std.testing.expectEqualStrings("abcdefgh…", try storySafeLine(a, "abcdefghi", cap));
    try std.testing.expectEqualStrings("abcdefgh", try storySafeLine(a, "abcdefgh  \x1b[0m\n", cap));
    try std.testing.expectEqualStrings("abcdefg…", try storySafeLine(a, "abcdefg找到", cap));

    const alloc = std.testing.allocator;
    const long: [story_reason_max_bytes + 20]u8 = @splat('a');
    const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 sh check.sh\n", .class = .tool_status } }};
    var details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"sh check.sh\"}", 1, &long)};
    details[0].command_display = @constCast("sh check.sh");
    const painted = try paintedGroupForTest(alloc, &entries, &details, 250);
    defer alloc.free(painted);
    const text = try visibleLinesForTest(alloc, painted, 250);
    defer alloc.free(text);
    const want_reason: [story_reason_max_bytes]u8 = @splat('a');
    try std.testing.expectEqualStrings("● Exited 1 sh check.sh · " ++ want_reason ++ "…", firstLineForTest(text));
}

test "a shell row draws the notice of its result under it, once" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Ran uname -s\n", .class = .tool_status } }};
    var details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"uname -s\"}", 0, "{\"output_delta\":\"Darwin\\n\",\"exit_code\":0}")};
    details[0].command_display = @constCast("uname -s");
    details[0].notice = @constCast("fx: ran on local because of your rule for uname -s*");
    const painted = try paintedGroupForTest(alloc, &entries, &details, 120);
    defer alloc.free(painted);
    const text = try visibleLinesForTest(alloc, painted, 120);
    defer alloc.free(text);
    const line = "├ fx: ran on local because of your rule for uname -s*";
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, line));
    try std.testing.expect(std.mem.find(u8, text, "  " ++ line) != null);
}

test "a command row keeps the notice of a call that a later call joined" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran uname -s\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran echo hi\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"uname -s\"}", 0, "{\"output_delta\":\"Darwin\\n\",\"exit_code\":0}"),
        storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"echo hi\"}", 0, "{\"output_delta\":\"hi\\n\",\"exit_code\":0}"),
    };
    details[0].command_display = @constCast("uname -s");
    details[0].notice = @constCast("fx: ran on local because of your rule for uname -s*");
    details[1].command_display = @constCast("echo hi");
    const painted = try paintedGroupForTest(alloc, &entries, &details, 120);
    defer alloc.free(painted);
    const text = try visibleLinesForTest(alloc, painted, 120);
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "├ fx: ran on local because of your rule for uname -s*"));
}

test "shell group headers format all-remote and mixed-runner groups" {
    const alloc = std.testing.allocator;
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran on remote uname -a\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran on remote sleep 1\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran on remote echo ok\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"uname -a\"}", 0, "{\"output_delta\":\"Linux\\n\",\"exit_code\":0}"),
            storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"sleep 1\"}", 0, "{\"output_delta\":\"\",\"exit_code\":0}"),
            storyCommandDetail(3, "{\"action\":\"run\",\"command\":\"echo ok\"}", 0, "{\"output_delta\":\"ok\\n\",\"exit_code\":0}"),
        };
        for (&details) |*d| d.command_placement = .remote;
        details[0].command_display = @constCast("uname -a");
        details[1].command_display = @constCast("sleep 1");
        details[2].command_display = @constCast("echo ok");
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Ran on remote uname, sleep, echo · 3 calls ✓", firstLineForTest(text));
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran on isolated uname -a\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran on isolated echo ok\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"uname -a\"}", 0, "{\"output_delta\":\"Linux\\n\",\"exit_code\":0}"),
            storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"echo ok\"}", 0, "{\"output_delta\":\"ok\\n\",\"exit_code\":0}"),
        };
        for (&details) |*d| d.command_placement = .isolated;
        details[0].command_display = @constCast("uname -a");
        details[1].command_display = @constCast("echo ok");
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Ran on isolated uname, echo · 2 calls ✓", firstLineForTest(text));
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran uname -a\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran on remote sleep 1\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran on remote echo ok\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"uname -a\"}", 0, "{\"output_delta\":\"Linux\\n\",\"exit_code\":0}"),
            storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"sleep 1\"}", 0, "{\"output_delta\":\"\",\"exit_code\":0}"),
            storyCommandDetail(3, "{\"action\":\"run\",\"command\":\"echo ok\"}", 0, "{\"output_delta\":\"ok\\n\",\"exit_code\":0}"),
        };
        details[0].command_display = @constCast("uname -a");
        details[0].command_placement = .local;
        details[1].command_display = @constCast("sleep 1");
        details[1].command_placement = .remote;
        details[2].command_display = @constCast("echo ok");
        details[2].command_placement = .remote;
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Ran uname, sleep, echo · 3 calls (2 on remote) ✓", firstLineForTest(text));
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read notes.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran uname -a\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran on remote echo ok\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            storyReadDetailForTest(1, "notes.md"),
            storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"uname -a\"}", 0, "{\"output_delta\":\"Linux\\n\",\"exit_code\":0}"),
            storyCommandDetail(3, "{\"action\":\"run\",\"command\":\"echo ok\"}", 0, "{\"output_delta\":\"ok\\n\",\"exit_code\":0}"),
        };
        details[1].command_display = @constCast("uname -a");
        details[1].command_placement = .local;
        details[2].command_display = @constCast("echo ok");
        details[2].command_placement = .remote;
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Ran commands, read a file (1 on remote) ✓", firstLineForTest(text));
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran uname -a\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"uname -a\"}", 0, "{\"output_delta\":\"Linux\\n\",\"exit_code\":0}"),
        };
        details[0].origin = .recorded;
        details[0].command_display = @constCast("uname -a");
        details[0].command_placement = null;
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Ran uname -a ✓", firstLineForTest(text));
        try std.testing.expect(std.mem.find(u8, text, "on remote") == null);
        try std.testing.expect(std.mem.find(u8, text, "on isolated") == null);
    }
}

test "a failed command's reason leaves out escapes with intermediate bytes and OSC links" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cap = story_reason_max_bytes;
    for ([_][]const u8{ "Build failed\x1b(B\x1b[m", "\x1b)0Build failed", "\x1b#8Build failed", "\x1b%GBuild failed", "\x1b$(BBuild failed", "Build failed\x1b(" }) |line| {
        try std.testing.expectEqualStrings("Build failed", try storySafeLine(a, line, cap));
    }
    try std.testing.expectEqualStrings("Problems found", try storySafeLine(a, "\x1b]8;;file:///x\x1b\\Problems found\x1b]8;;\x1b\\", cap));
    try std.testing.expectEqualStrings("Problems found", try storySafeLine(a, "\x1b]8;;file:///x\x07Problems found\x1b]8;;\x07", cap));
    try std.testing.expectEqualStrings("Problems found", try storySafeLine(a, "Problems found\x1b]8;;file:///x", cap));

    const alloc = std.testing.allocator;
    const Probe = struct { result: []const u8, reason: []const u8 };
    for ([_]Probe{
        .{ .result = "{\"output_delta\":\"\\u001b%G\\u001b)0\\u001b#8Build failed\\u001b(B\\u001b[m\\n\",\"exit_code\":1}", .reason = "Build failed" },
        .{ .result = "\x1b]8;;file:///x\x1b\\Problems found\x1b]8;;\x1b\\\n", .reason = "Problems found" },
        .{ .result = "\x1b]8;;file:///x\x07Problems found:\x1b]8;;\x07\nsrc/a.zig\nsrc/b.zig\n", .reason = "Problems found" },
        .{ .result = "Problems found:\x1b(B\x1b[m\nsrc/a.zig\nsrc/b.zig\n", .reason = "Problems found" },
    }) |probe| {
        const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 sh build.sh\n", .class = .tool_status } }};
        var details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"sh build.sh\"}", 1, probe.result)};
        details[0].command_display = @constCast("sh build.sh");
        errdefer std.debug.print("result: {f}\n", .{text_utils.terminalSafe(probe.result)});
        const want = try std.mem.concat(alloc, u8, &.{ "● Exited 1 sh build.sh · ", probe.reason });
        defer alloc.free(want);
        try expectLiveAndResumedRowsForTest(alloc, &entries, &details, want);

        var projection = try build(alloc, &entries, &details, 120);
        defer projection.deinit(alloc);
        const row = projection.entry_actions.items[0].override.bytes;
        var index: usize = 0;
        while (index < row.len) {
            if (skipSgrSequence(row, &index)) continue;
            try std.testing.expect(row[index] != 0x1b);
            index += 1;
        }
    }
}

const JsonField = union(enum) { string: []const u8, integer: i64, null_value, array: []const u8, other };

fn jsonObjectField(scratch: std.mem.Allocator, json: []const u8, key: []const u8) !?JsonField {
    const open = skipJsonSpace(json, 0);
    if (open >= json.len or json[open] != '{') return error.NotObject;
    return objectField(scratch, json, open + 1, key, true);
}

noinline fn jsonField(scratch: std.mem.Allocator, json: []const u8, key: []const u8) ?JsonField {
    return jsonObjectField(scratch, json, key) catch null;
}

fn objectField(scratch: std.mem.Allocator, json: []const u8, start: usize, key: []const u8, top: bool) !?JsonField {
    var index = skipJsonSpace(json, start);
    var top_match: ?JsonField = null;
    while (index < json.len and json[index] != '}') {
        if (json[index] != '"') return error.SyntaxError;
        const name_end = skipJsonString(json, index) orelse return error.SyntaxError;
        const raw_name = json[index..name_end];
        const name = if (findByte(raw_name, '\\') == null)
            raw_name[1 .. raw_name.len - 1]
        else
            try json_decode.parseFromSliceLeaky([]const u8, scratch, raw_name, .{});
        index = skipJsonSpace(json, name_end);
        if (index >= json.len or json[index] != ':') return error.SyntaxError;
        index = skipJsonSpace(json, index + 1);
        if (index >= json.len) return error.SyntaxError;
        if (top and std.mem.eql(u8, name, "request")) {
            if (json[index] == '{') return objectField(scratch, json, index + 1, key, false);
            if (json[index] != '"') return null;
            return switch (try fieldValue(scratch, json, index)) {
                .string => |text| try requestTextField(scratch, text, key),
                else => null,
            };
        }
        if (top_match == null and std.mem.eql(u8, name, key)) {
            top_match = try fieldValue(scratch, json, index);
            if (!top) return top_match;
        }
        index = skipJsonSpace(json, skipJsonValue(json, index) orelse return error.SyntaxError);
        if (index < json.len and json[index] == ',') index = skipJsonSpace(json, index + 1);
    }
    return top_match;
}

fn jsonFields(scratch: std.mem.Allocator, json: []const u8, keys: []const []const u8, values: []?JsonField) void {
    plainObjectFields(scratch, json, keys, values) catch {
        for (keys, values) |key, *value| value.* = jsonField(scratch, json, key);
    };
}

fn plainObjectFields(scratch: std.mem.Allocator, json: []const u8, keys: []const []const u8, values: []?JsonField) !void {
    @memset(values, null);
    const open = skipJsonSpace(json, 0);
    if (open >= json.len or json[open] != '{') return error.NotObject;
    var index = skipJsonSpace(json, open + 1);
    while (index < json.len and json[index] != '}') {
        if (json[index] != '"') return error.SyntaxError;
        const name_end = skipJsonString(json, index) orelse return error.SyntaxError;
        const raw_name = json[index..name_end];
        const name = if (findByte(raw_name, '\\') == null)
            raw_name[1 .. raw_name.len - 1]
        else
            try json_decode.parseFromSliceLeaky([]const u8, scratch, raw_name, .{});
        index = skipJsonSpace(json, name_end);
        if (index >= json.len or json[index] != ':') return error.SyntaxError;
        index = skipJsonSpace(json, index + 1);
        if (index >= json.len) return error.SyntaxError;
        if (std.mem.eql(u8, name, "request")) return error.RequestField;
        const end = skipJsonValue(json, index) orelse return error.SyntaxError;
        for (keys, values) |key, *value| {
            if (value.* == null and std.mem.eql(u8, name, key)) value.* = try rawFieldValue(scratch, json[index..end]);
        }
        index = skipJsonSpace(json, end);
        if (index < json.len and json[index] == ',') index = skipJsonSpace(json, index + 1);
    }
}

fn requestTextField(scratch: std.mem.Allocator, text: []const u8, key: []const u8) std.mem.Allocator.Error!?JsonField {
    if (json_depth.exceeds(text)) return null;
    if (!try std.json.validate(scratch, text)) return null;
    const open = skipJsonSpace(text, 0);
    if (open >= text.len or text[open] != '{') return null;
    return objectField(scratch, text, open + 1, key, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn fieldValue(scratch: std.mem.Allocator, json: []const u8, start: usize) !JsonField {
    const end = skipJsonValue(json, start) orelse return error.SyntaxError;
    return rawFieldValue(scratch, json[start..end]);
}

fn rawFieldValue(scratch: std.mem.Allocator, raw: []const u8) !JsonField {
    return switch (raw[0]) {
        '"' => .{ .string = if (findByte(raw, '\\') == null)
            raw[1 .. raw.len - 1]
        else
            try json_decode.parseFromSliceLeaky([]const u8, scratch, raw, .{}) },
        '-', '0'...'9' => .{ .integer = std.fmt.parseInt(i64, raw, 10) catch return .other },
        '[' => .{ .array = raw },
        else => if (std.mem.eql(u8, raw, "null")) .null_value else .other,
    };
}

noinline fn skipJsonSpace(json: []const u8, start: usize) usize {
    var index = start;
    while (index < json.len and std.mem.findScalar(u8, " \t\r\n", json[index]) != null) index += 1;
    return index;
}

fn skipJsonString(json: []const u8, start: usize) ?usize {
    var from = start + 1;
    while (std.mem.findScalarPos(u8, json, from, '"')) |quote| {
        var slashes: usize = 0;
        while (quote - slashes > start + 1 and json[quote - slashes - 1] == '\\') slashes += 1;
        if (slashes % 2 == 0) return quote + 1;
        from = quote + 1;
    }
    return null;
}

fn skipJsonValue(json: []const u8, start: usize) ?usize {
    switch (json[start]) {
        '"' => return skipJsonString(json, start),
        '{', '[' => {
            const max_checked = @bitSizeOf(u64);
            var arrays: u64 = 0;
            var depth: usize = 0;
            var index = start;
            while (index < json.len) {
                switch (json[index]) {
                    '"' => {
                        index = skipJsonString(json, index) orelse return null;
                        continue;
                    },
                    '{', '[' => {
                        if (depth < max_checked) {
                            const bit = @as(u64, 1) << @intCast(depth);
                            arrays = if (json[index] == '[') arrays | bit else arrays & ~bit;
                        }
                        depth += 1;
                    },
                    '}', ']' => {
                        depth -= 1;
                        if (depth < max_checked) {
                            const opened_array = (arrays & (@as(u64, 1) << @intCast(depth))) != 0;
                            if (opened_array != (json[index] == ']')) return null;
                        }
                        if (depth == 0) return index + 1;
                    },
                    else => {},
                }
                index += 1;
            }
            return null;
        },
        else => {
            var index = start;
            while (index < json.len and std.mem.findScalar(u8, ",}] \t\r\n", json[index]) == null) index += 1;
            return if (index > start) index else null;
        },
    }
}

noinline fn storyArgString(scratch: std.mem.Allocator, record: *const ToolDetailRecord, key: []const u8) ?[]const u8 {
    return jsonArgString(scratch, record.arguments_json, key);
}

fn jsonArgString(scratch: std.mem.Allocator, arguments_json: ?[]const u8, key: []const u8) ?[]const u8 {
    const json = arguments_json orelse return null;
    return switch (jsonField(scratch, json, key) orelse return null) {
        .string => |text| if (text.len > 0) text else null,
        else => null,
    };
}

const SubagentTarget = union(enum) {
    none,
    named: []const u8,
    many: []const []const u8,
    unknown,
};

fn subagentTarget(scratch: std.mem.Allocator, record: *const ToolDetailRecord) SubagentTarget {
    const json = record.arguments_json orelse return .unknown;
    const agent_field = jsonObjectField(scratch, json, "agent") catch return .unknown;
    const agents_field = jsonObjectField(scratch, json, "agents") catch return .unknown;
    const has_agent = agent_field != null and agent_field.? != .null_value;
    const has_agents = agents_field != null and agents_field.? != .null_value;
    if (has_agent and has_agents) return .unknown;
    if (agents_field) |field| switch (field) {
        .null_value => {},
        .array => |raw| {
            if (json_depth.exceeds(raw)) return .unknown;
            const parsed = json_decode.parseFromSliceLeaky([]const []const u8, scratch, raw, .{}) catch return .unknown;
            if (parsed.len == 0) return .unknown;
            for (parsed) |name| if (name.len == 0) return .unknown;
            return .{ .many = parsed };
        },
        else => return .unknown,
    };
    if (agent_field) |field| switch (field) {
        .null_value => return .none,
        .string => |agent| return if (agent.len == 0) .none else .{ .named = agent },
        else => return .unknown,
    };
    return .none;
}

fn storyHasArgs(record: *const ToolDetailRecord) bool {
    const json = record.arguments_json orelse return false;
    const open = skipJsonSpace(json, 0);
    return open < json.len and json[open] == '{';
}

const DiffTotals = struct { added: usize = 0, removed: usize = 0 };

fn diffTotalsOfPhrase(phrase: []const u8) DiffTotals {
    var totals: DiffTotals = .{};
    const last = trailingStatToken(phrase) orelse return totals;
    const last_value = statValue(phrase, last);
    if (last.added) totals.added = last_value else totals.removed = last_value;
    if (pairedAddedStat(phrase, last)) |first| totals.added = statValue(phrase, first);
    return totals;
}

fn storyCommandFailed(record: *const ToolDetailRecord) bool {
    if (record.outcome) |outcome| if (outcome == .failed) return true;
    return commandProcessFailed(record);
}

const StoryTally = struct {
    changed_paths: std.ArrayList([]const u8) = .empty,
    change_calls: usize = 0,
    write_calls: usize = 0,
    changes_running: usize = 0,
    diff: DiffTotals = .{},
    read_paths: std.ArrayList([]const u8) = .empty,
    unnamed_reads: usize = 0,
    search_keys: std.ArrayList([]const u8) = .empty,
    unkeyed_searches: usize = 0,
    output_reads: usize = 0,
    web_searches: usize = 0,
    web_searches_running: usize = 0,
    web_search_site: WebSearchSite = .none_yet,
    search_sites: ?*const SearchSites = null,
    web_reads: usize = 0,
    commands: usize = 0,
    commands_local: usize = 0,
    commands_remote: usize = 0,
    commands_isolated: usize = 0,
    followed_sessions: std.ArrayList([]const u8) = .empty,
    unnamed_session_calls: usize = 0,
    commands_failed: usize = 0,
    last_command_failed: ?bool = null,
    commands_running: usize = 0,
    commands_still_running: usize = 0,
    other_failures: usize = 0,
    turn_ending_failures: usize = 0,
    deferred: usize = 0,
    earlier_command_failures: usize = 0,
    last_command_row_failed: bool = false,
    tool_opens: usize = 0,
    toolbox_searches: usize = 0,
    skill_opens: usize = 0,
    subagent_calls: usize = 0,
    subagent_names: std.ArrayList([]const u8) = .empty,
    subagent_rows: SubagentRowTally = .{},
    subagent_updates: usize = 0,
    mcp_calls: usize = 0,
    opens: usize = 0,
    other_calls: usize = 0,

    fn addDistinct(list: *std.ArrayList([]const u8), scratch: std.mem.Allocator, value: []const u8) !void {
        for (list.items) |existing| if (std.mem.eql(u8, existing, value)) return;
        try list.append(scratch, value);
    }

    fn addLatest(list: *std.ArrayList([]const u8), scratch: std.mem.Allocator, value: []const u8) !void {
        for (list.items, 0..) |existing, index| if (std.mem.eql(u8, existing, value)) {
            _ = list.orderedRemove(index);
            break;
        };
        try list.append(scratch, value);
    }

    fn observe(
        self: *StoryTally,
        scratch: std.mem.Allocator,
        entry: TranscriptEntry,
        detail: ?*const ToolDetailRecord,
    ) !void {
        const record = detail orelse return;
        if (record.fallback_disposition != null) return;
        if (record.outcome) |outcome| switch (outcome) {
            .denied, .cancelled => return,
            .deferred => {
                self.deferred += 1;
                return;
            },
            else => {},
        };
        const name = record.tool_name;
        const kind = record.activity_kind orelse return;
        if (kind != .command) if (record.outcome) |outcome| if (outcome == .failed) {
            self.other_failures += 1;
            return;
        };
        switch (kind) {
            .edit, .write => {
                self.change_calls += 1;
                if (record.outcome == null) self.changes_running += 1;
                if (kind == .write) self.write_calls += 1;
                const phrase = try entryStatus(scratch, entry) orelse "";
                if (try fileChangeOf(scratch, record)) |change| {
                    if (jsonArgString(scratch, change.arguments, "path") orelse statusFilePath(record, phrase)) |path| {
                        try addDistinct(&self.changed_paths, scratch, (try fileChangeIdentity(scratch, record, path)).key);
                    }
                }
                const totals = diffTotalsOfPhrase(phrase);
                self.diff.added += totals.added;
                self.diff.removed += totals.removed;
            },
            .command => {
                if (!isShellCommandCall(scratch, record)) {
                    if (record.outcome == .failed) self.other_failures += 1 else self.other_calls += 1;
                    return;
                }
                if (shellCallNeverRan(scratch, record)) {
                    self.other_failures += 1;
                    return;
                }
                const follow_up = isSessionFollowUp(scratch, record);
                if (!follow_up) {
                    self.commands += 1;
                    switch (record.command_placement orelse .local) {
                        .local => self.commands_local += 1,
                        .remote => self.commands_remote += 1,
                        .isolated => self.commands_isolated += 1,
                    }
                } else if (storyArgString(scratch, record, "session_id")) |id| {
                    try addDistinct(&self.followed_sessions, scratch, id);
                } else {
                    self.unnamed_session_calls += 1;
                }
                if (record.outcome == null and record.command_process_presentation == null) {
                    if (!follow_up) self.commands_running += 1;
                    return;
                }
                if (!follow_up and try commandStillRunning(scratch, entry)) {
                    self.commands_still_running += 1;
                    return;
                }
                const failed = storyCommandFailed(record);
                if (failed) self.commands_failed += 1;
                self.last_command_failed = failed;
            },
            .read, .list => {
                if (std.mem.eql(u8, name, "read_file")) {
                    if (storyArgString(scratch, record, "path")) |path| try addDistinct(&self.read_paths, scratch, path) else self.unnamed_reads += 1;
                } else if (toolbox.isCall(name)) {
                    if (storyArgString(scratch, record, "open") == null) {
                        self.toolbox_searches += 1;
                    } else if (toolboxOpensSkill(scratch, record)) {
                        self.skill_opens += 1;
                    } else {
                        self.tool_opens += 1;
                    }
                } else if (tooling_presentation.isWebSearchName(name)) {
                    self.web_searches += 1;
                    if (record.outcome == null) self.web_searches_running += 1;
                    self.web_search_site = self.web_search_site.add(try self.searchSites(scratch, record));
                } else if (std.mem.eql(u8, name, "web_fetch")) {
                    self.web_reads += 1;
                } else if (try moreOutputHandle(scratch, record) != null) {
                    self.output_reads += 1;
                } else if (try storySearchKey(scratch, record)) |key| {
                    try addDistinct(&self.search_keys, scratch, key);
                } else {
                    self.unkeyed_searches += 1;
                }
            },
            .subagent => {
                self.subagent_calls += 1;
                if (record.subagent_report) {
                    self.subagent_updates += 1;
                    return;
                }
                if (!storyHasArgs(record)) return;
                switch (subagentTarget(scratch, record)) {
                    .named => |agent| try addDistinct(&self.subagent_names, scratch, agent),
                    .many => |agents| for (agents) |agent_name| try addDistinct(&self.subagent_names, scratch, agent_name),
                    .none, .unknown => {},
                }
            },
            .mcp => self.mcp_calls += 1,
            .open => self.opens += 1,
            .ask => {},
        }
    }

    fn searchSites(self: *const StoryTally, scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
        if (self.search_sites) |read| if (read.at.get(record.entry_id)) |index| return read.sites[index];
        const subject = try webSearchSubject(scratch, record) orelse return null;
        return subject.site;
    }

    fn sessionsFollowed(self: StoryTally) usize {
        return self.followed_sessions.items.len + self.unnamed_session_calls;
    }

    fn reads(self: StoryTally) usize {
        return self.read_paths.items.len + self.unnamed_reads;
    }

    fn changedFiles(self: StoryTally) usize {
        return if (self.changed_paths.items.len > 0) self.changed_paths.items.len else self.change_calls;
    }

    fn uniformNonLocalPlacement(self: StoryTally) ?types.CommandPlacement {
        if (self.commands == 0) return null;
        if (self.commands_remote == self.commands) return .remote;
        if (self.commands_isolated == self.commands) return .isolated;
        return null;
    }

    fn isMixedRunner(self: StoryTally) bool {
        return self.uniformNonLocalPlacement() == null and
            (self.commands_remote > 0 or self.commands_isolated > 0);
    }

    fn mixedRunnerNote(self: StoryTally, scratch: std.mem.Allocator) ![]const u8 {
        if (!self.isMixedRunner()) return "";
        var out: std.Io.Writer.Allocating = .init(scratch);
        try out.writer.writeAll(" (");
        var wrote_any = false;
        if (self.commands_remote > 0) {
            try writeCount(&out.writer, "", self.commands_remote, " on remote");
            wrote_any = true;
        }
        if (self.commands_isolated > 0) {
            if (wrote_any) try out.writer.writeAll(", ");
            try writeCount(&out.writer, "", self.commands_isolated, " on isolated");
        }
        try out.writer.writeByte(')');
        return out.written();
    }
};

fn toolboxOpensSkill(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    if (storyArgString(scratch, record, "kind")) |kind| return std.mem.eql(u8, kind, "skill");
    const target = storyArgString(scratch, record, "open") orelse return false;
    if (std.mem.startsWith(u8, target, "skill:") or std.Io.Dir.path.isAbsolute(target)) return true;
    if (record.toolbox_opened_skill) return true;
    const result = record.result orelse return false;
    return std.mem.startsWith(u8, result, skill_invocation.content_name_prefix);
}

test "a toolbox open of a skill counts as a skill in its group's header" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Searched toolbox signature account\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched toolbox settings\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran MCP mcp_bloop_get_account\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Opened ste-english\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "● Read /w/a.zig\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("toolbox"), .activity_kind = .read, .arguments_json = @constCast("{\"search\":\"signature account\"}"), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("toolbox"), .activity_kind = .read, .arguments_json = @constCast("{\"search\":\"settings\"}"), .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .arguments_json = @constCast("{\"run\":\"mcp_bloop_get_account\",\"arguments\":{}}"), .outcome = .completed },
        .{ .entry_id = 4, .tool_name = @constCast("toolbox"), .activity_kind = .read, .arguments_json = @constCast("{\"open\":\"ste-english\"}"), .result = @constCast("<skill_content name=\"ste-english\" resource=\"SKILL.md\">\n---\nname: ste-english\n"), .outcome = .completed },
        .{ .entry_id = 5, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/a.zig\"}"), .outcome = .completed },
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("skill:\n{s}\n", .{text});
    try std.testing.expectEqualStrings("● Searched the toolbox, used an MCP tool, opened a skill, and more", firstLineForTest(text));
    try std.testing.expect(std.mem.find(u8, text, "├ Opened ste-english\n") != null);

    details[3].arguments_json = @constCast("{\"open\":\"linear\",\"kind\":\"mcp_server\"}");
    details[3].result = @constCast("{\"server\":\"linear\",\"tools\":[]}");
    const tool = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(tool);
    try std.testing.expectEqualStrings("● Searched the toolbox, used an MCP tool, opened a tool, and more", firstLineForTest(tool));
}

const SubagentDeed = enum { start, message, wait, other };

const SubagentRowTally = struct {
    starts: usize = 0,
    messages: usize = 0,
    waits: usize = 0,
    others: usize = 0,
    starting: bool = false,
    messaging: bool = false,
    waiting: bool = false,
    waited_names: std.ArrayList([]const u8) = .empty,
    waited_unnamed: bool = false,

    fn note(self: *SubagentRowTally, scratch: std.mem.Allocator, rows: []const StoryRow) !void {
        for (rows) |*row| {
            const deed = try subagentRowDeed(scratch, row) orelse continue;
            const running = row.detail.?.outcome == null;
            switch (deed) {
                .start => {
                    self.starts += 1;
                    self.starting = self.starting or running;
                },
                .message => {
                    self.messages += 1;
                    self.messaging = self.messaging or running;
                },
                .wait => {
                    self.waits += 1;
                    self.waiting = self.waiting or running;
                    try self.noteWaitNames(scratch, row);
                },
                .other => self.others += 1,
            }
        }
    }

    fn noteWaitNames(self: *SubagentRowTally, scratch: std.mem.Allocator, row: *const StoryRow) !void {
        if (row.identity.kind == .subagent) return StoryTally.addDistinct(&self.waited_names, scratch, row.identity.key);
        const roster = waitRoster(try entryStatus(scratch, row.entry) orelse "") orelse {
            self.waited_unnamed = true;
            return;
        };
        var names = std.mem.splitSequence(u8, roster, ", ");
        while (names.next()) |name| try StoryTally.addDistinct(&self.waited_names, scratch, name);
    }

    fn onlyWaited(self: SubagentRowTally) bool {
        return self.waits > 0 and self.starts == 0 and self.messages == 0 and self.others == 0;
    }

    fn waitedForOne(self: SubagentRowTally) bool {
        return !self.waited_unnamed and self.waited_names.items.len == 1;
    }
};

fn subagentRowDeed(scratch: std.mem.Allocator, row: *const StoryRow) !?SubagentDeed {
    const record = row.detail orelse return null;
    if (!std.mem.eql(u8, record.tool_name, "subagent") or record.subagent_report) return null;
    if (record.outcome) |outcome| if (outcome != .completed) return null;
    if (storyCallFailed(row.detail)) return null;
    const action = storyArgString(scratch, record, "action") orelse if (record.outcome == null)
        (runningSubagentCall(scratch, try entryStatus(scratch, row.entry) orelse "", record) orelse return null).action
    else
        return null;
    if (std.mem.eql(u8, action, "message")) return if (row.starts) .start else .message;
    if (std.mem.eql(u8, action, "wait")) return .wait;
    if (std.mem.eql(u8, action, "status") and row.identity.kind == .subagent_wait) return .wait;
    return .other;
}

const wait_leads = [_][]const u8{ "waited for ", "waiting for ", stopped_wait_lead };

const stopped_wait_lead = "Cancelled ";

fn stoppedWaitNames(scratch: std.mem.Allocator, record: *const ToolDetailRecord, lead: []const u8) ?[]const u8 {
    if (record.outcome != .cancelled or !isWaitAction(scratch, record)) return null;
    if (!std.mem.startsWith(u8, lead, stopped_wait_lead)) return null;
    const names = lead[stopped_wait_lead.len..];
    return if (names.len == 0) null else names;
}

const unnamed_wait_roster = "subagents";

fn waitRoster(phrase: []const u8) ?[]const u8 {
    const lead = if (std.mem.find(u8, phrase, " · ")) |at| phrase[0..at] else phrase;
    for (wait_leads) |verb| if (std.mem.startsWith(u8, lead, verb)) {
        const roster = std.mem.trim(u8, lead[verb.len..], " ");
        if (roster.len == 0 or std.mem.eql(u8, roster, unnamed_wait_roster)) return null;
        return roster;
    };
    return null;
}

fn isShellCommandCall(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .command) return false;
    if (record.command_display != null) return true;
    if (std.mem.eql(u8, record.tool_name, "shell") or std.mem.eql(u8, record.tool_name, "run_command")) return true;
    return storyArgString(scratch, record, "command") != null or storyArgString(scratch, record, "session_id") != null;
}

fn isSessionFollowUp(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    const action = storyArgString(scratch, record, "action") orelse return false;
    return std.mem.eql(u8, action, "interact") or std.mem.eql(u8, action, "stop");
}

fn storyCommandArg(scratch: std.mem.Allocator, record: *const ToolDetailRecord) ?[]const u8 {
    if (isSessionFollowUp(scratch, record)) return null;
    return storyArgString(scratch, record, "command");
}

const check_running_label = "Waiting for";
const check_returned_label = "Observed";
const check_waited_label = "Waited for";

fn isSessionCheck(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    const action = storyArgString(scratch, record, "action") orelse return false;
    return std.mem.eql(u8, action, "interact") and storyArgString(scratch, record, "chars") == null;
}

fn turnEndedAfter(entries: []const TranscriptEntry, status_index: usize) bool {
    for (entries[status_index + 1 ..]) |entry| switch (entry) {
        .raw_bytes => |raw| if (raw.class == .turn_summary or raw.class == .turn_cancellation) return true,
        else => {},
    };
    return false;
}

fn checkRowPhrase(scratch: std.mem.Allocator, row: *const StoryRow, phrase: []const u8) !?[]const u8 {
    const record = row.detail orelse return null;
    if (record.outcome != .completed or !isSessionCheck(scratch, record)) return null;
    const own_label = check_returned_label ++ " ";
    if (!std.mem.startsWith(u8, phrase, own_label)) return null;
    const label = if (record.check_found_command_ended) "Ran" else if (row.turn_ended) check_waited_label else check_running_label;
    if (record.check_found_command_ended and row.identity.kind != .commands) {
        if (row.background) |bg| {
            if (bg.command_placement) |placement| {
                if (placement.runnerPhrase()) |suffix| {
                    return try std.mem.concat(scratch, u8, &.{ label, " ", suffix, " ", phrase[own_label.len..] });
                }
            }
        }
    }
    return try std.mem.concat(scratch, u8, &.{ label, " ", phrase[own_label.len..] });
}

fn rechecksEndedCommand(scratch: std.mem.Allocator, latest: ?*const ToolDetailRecord, check: ?*const ToolDetailRecord) bool {
    const ended = latest orelse return false;
    const record = check orelse return false;
    return ended.check_found_command_ended and record.outcome == null and isSessionCheck(scratch, record);
}

test "a check of a command an earlier check found ended keeps the row on that end while it runs" {
    const alloc = std.testing.allocator;
    const command = "fx-cloud run zig build test";
    var run = storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"fx-cloud run zig build test\"}", 0, null);
    run.command_process_presentation = null;
    run.command_display = @constCast(command);
    var ended = storyCommandDetail(2, "{\"action\":\"interact\",\"session_id\":\"shell-4\"}", 0, null);
    ended.command_process_presentation = null;
    ended.command_display = @constCast(command);
    ended.check_found_command_ended = true;
    var recheck = ended;
    recheck.entry_id = 3;
    recheck.outcome = null;
    recheck.check_found_command_ended = false;
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Still running " ++ command ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Observed " ++ command ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Waiting for " ++ command ++ "\n", .class = .tool_status } },
    };
    const Case = struct {
        name: []const u8,
        ended_status: []const u8,
        ended_outcome: types.ToolOutcomeKind = .completed,
        ended_exit_code: ?i64 = null,
        found_ended: bool = true,
        want: []const u8,
    };
    const cases = [_]Case{
        .{ .name = "passed", .ended_status = "● Observed " ++ command ++ "\n", .want = "● Ran " ++ command ++ " · 3 calls ✓" },
        .{ .name = "failed", .ended_status = "● Exited 1 " ++ command ++ "\n", .ended_outcome = .failed, .ended_exit_code = 1, .want = "● Exited 1 " ++ command ++ " · 3 calls" },
        .{ .name = "still running", .ended_status = "● Observed " ++ command ++ "\n", .found_ended = false, .want = "● Waiting for " ++ command ++ " · 3 calls" },
    };
    for (cases) |case| {
        entries[1].raw_bytes.bytes = case.ended_status;
        ended.outcome = case.ended_outcome;
        ended.command_process_presentation = if (case.ended_exit_code) |code| .{ .exit_code = code } else null;
        ended.check_found_command_ended = case.found_ended;
        const text = try groupTextForTest(alloc, &entries, &.{ run, ended, recheck });
        defer alloc.free(text);
        errdefer std.debug.print("{s}:\n{s}\n", .{ case.name, text });
        try std.testing.expectEqualStrings(case.want, firstLineForTest(text));
    }
}

test "a command check row keeps one verb while its command runs" {
    const alloc = std.testing.allocator;
    var run = storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"fx-cloud run zig build test\"}", 0, null);
    run.command_process_presentation = null;
    run.command_display = @constCast("fx-cloud run zig build test");
    var check = storyCommandDetail(2, "{\"action\":\"interact\",\"session_id\":\"shell-4\"}", 0, null);
    check.command_process_presentation = null;
    check.command_display = run.command_display;
    check.command_action_label = @constCast(check_returned_label);
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Still running fx-cloud run zig build test\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Observed fx-cloud run zig build test\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "  2m 4s\n", .class = .turn_summary } },
    };
    const Case = struct {
        name: []const u8,
        status: []const u8,
        outcome: ?types.ToolOutcomeKind = .completed,
        ended: bool = false,
        exit_code: ?i64 = null,
        turn_ended: bool = false,
        want: []const u8,
    };
    const cases = [_]Case{
        .{ .name = "run", .status = "", .want = "● Still running fx-cloud run zig build test" },
        .{ .name = "check running", .status = "● Waiting for fx-cloud run zig build test\n", .outcome = null, .want = "● Waiting for fx-cloud run zig build test · 2 calls" },
        .{ .name = "check back", .status = "● Observed fx-cloud run zig build test\n", .want = "● Waiting for fx-cloud run zig build test · 2 calls" },
        .{ .name = "turn ended", .status = "● Observed fx-cloud run zig build test\n", .turn_ended = true, .want = "● Waited for fx-cloud run zig build test · 2 calls" },
        .{ .name = "passed", .status = "● Observed fx-cloud run zig build test\n", .ended = true, .turn_ended = true, .want = "● Ran fx-cloud run zig build test · 2 calls ✓" },
        .{ .name = "failed", .status = "● Exited 1 fx-cloud run zig build test\n", .outcome = .failed, .ended = true, .exit_code = 1, .want = "● Exited 1 fx-cloud run zig build test · 2 calls" },
    };
    for (cases) |case| {
        entries[1].raw_bytes.bytes = case.status;
        check.outcome = case.outcome;
        check.check_found_command_ended = case.ended;
        check.command_process_presentation = if (case.exit_code) |code| .{ .exit_code = code } else null;
        const shown: []const TranscriptEntry = if (case.status.len == 0) entries[0..1] else if (case.turn_ended) entries[0..] else entries[0..2];
        const text = try groupTextForTest(alloc, shown, &.{ run, check });
        defer alloc.free(text);
        errdefer std.debug.print("{s}:\n{s}\n", .{ case.name, text });
        try std.testing.expectEqualStrings(case.want, firstLineForTest(text));
    }

    entries[1].raw_bytes.bytes = "● Sent input to fx-cloud run zig build test\n";
    check.arguments_json = @constCast("{\"action\":\"interact\",\"session_id\":\"shell-4\",\"chars\":\"y\\n\"}");
    check.outcome = .completed;
    check.check_found_command_ended = false;
    check.command_process_presentation = null;
    const sent = try groupTextForTest(alloc, entries[0..2], &.{ run, check });
    defer alloc.free(sent);
    errdefer std.debug.print("sent:\n{s}\n", .{sent});
    try std.testing.expectEqualStrings("● Sent input to fx-cloud run zig build test · 2 calls ✓", std.mem.trim(u8, sent, "\n"));
}

fn pluralWord(count: usize, singular: []const u8, plural_form: []const u8) []const u8 {
    return if (count == 1) singular else plural_form;
}

fn writeDiffTotals(writer: *std.Io.Writer, diff: DiffTotals, style: SummaryStyle) !void {
    if (diff.added > 0) try writeDiffCount(writer, "+", diff.added, ui_render.diff_added_marker_style, style);
    if (diff.removed > 0) try writeDiffCount(writer, "-", diff.removed, ui_render.diff_removed_marker_style, style);
}

fn writeDiffCount(writer: *std.Io.Writer, sign: []const u8, count: usize, accent: []const u8, style: SummaryStyle) !void {
    try writer.writeByte(' ');
    try writer.writeAll(accent);
    try writeCount(writer, sign, count, if (accent.len == 0) "" else "\x1b[0m");
    if (accent.len > 0) try writer.writeAll(style.text_style);
}

fn writeResultMark(writer: *std.Io.Writer, tally: StoryTally, style: SummaryStyle) !void {
    const latest_failed = tally.last_command_failed orelse return;
    if (latest_failed) {
        try writeFailureMark(writer, style);
    } else if (tally.commands_running == 0 and tally.commands_still_running == 0) {
        try writer.writeAll(" ✓");
    }
}

fn writeFailureMark(writer: *std.Io.Writer, style: SummaryStyle) !void {
    try writer.writeByte(' ');
    try writeInFailureStyle(writer, "✗", style);
}

fn writeInFailureStyle(writer: *std.Io.Writer, text: []const u8, style: SummaryStyle) !void {
    if (style.failure_style.len == 0) return writer.writeAll(text);
    try writer.writeAll(style.failure_style);
    try writer.writeAll(text);
    try writer.writeAll(style.reset_style);
    try writer.writeAll(style.text_style);
}

fn inFailureStyle(scratch: std.mem.Allocator, text: []const u8, style: SummaryStyle) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    writeInFailureStyle(&out.writer, text, style) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const StoryHeader = struct {
    lead: []u8,
    parts: []const []const u8,
    mark: []const u8,
    mark_part: ?usize,
    states: []const u8,
    states_without_mark: []const u8,
};

const WorkKind = enum {
    edits,
    subagents,
    commands,
    sessions,
    mcp,
    web_pages,
    web_searches,
    tool_opens,
    skill_opens,
    toolbox_searches,
    reads,
    output_reads,
    searches,
    opens,
    other_calls,
};

const header_max_parts = 3;

fn workAmount(tally: StoryTally, kind: WorkKind) usize {
    return switch (kind) {
        .edits => tally.changedFiles(),
        .subagents => if (tally.subagent_calls == 0)
            0
        else if (tally.subagent_rows.starts + tally.subagent_rows.messages > 0)
            tally.subagent_rows.starts + tally.subagent_rows.messages
        else if (tally.subagent_updates > 0)
            tally.subagent_updates
        else if (tally.subagent_names.items.len > 0)
            tally.subagent_names.items.len
        else
            tally.subagent_calls,
        .commands => tally.commands,
        .sessions => if (tally.commands > 0) 0 else tally.sessionsFollowed(),
        .mcp => tally.mcp_calls,
        .web_pages => tally.web_reads,
        .web_searches => tally.web_searches,
        .tool_opens => tally.tool_opens,
        .skill_opens => tally.skill_opens,
        .toolbox_searches => tally.toolbox_searches,
        .reads => tally.reads(),
        .output_reads => tally.output_reads,
        .searches => tally.search_keys.items.len + tally.unkeyed_searches,
        .opens => tally.opens,
        .other_calls => tally.other_calls,
    };
}

fn workPhrase(scratch: std.mem.Allocator, tally: StoryTally, kind: WorkKind) ![]const u8 {
    const one = workAmount(tally, kind) == 1;
    return switch (kind) {
        .edits => blk: {
            const writes_only = tally.write_calls == tally.change_calls;
            if (tally.changes_running > 0) {
                if (writes_only) break :blk if (one) "writing a file" else "writing files";
                break :blk if (one) "editing a file" else "editing files";
            }
            if (writes_only) break :blk if (one) "wrote a file" else "wrote files";
            break :blk if (one) "edited a file" else "edited files";
        },
        .subagents => subagentWorkPhrase(tally, one),
        .commands => blk: {
            const running = tally.commands_running == tally.commands;
            if (tally.uniformNonLocalPlacement()) |placement| switch (placement) {
                .remote => break :blk if (running)
                    (if (one) "running a command on remote" else "running commands on remote")
                else if (one) "ran a command on remote" else "ran commands on remote",
                .isolated => break :blk if (running)
                    (if (one) "running a command on isolated" else "running commands on isolated")
                else if (one) "ran a command on isolated" else "ran commands on isolated",
                .local => {},
            };
            break :blk if (running)
                (if (one) "running a command" else "running commands")
            else if (one) "ran a command" else "ran commands";
        },
        .sessions => if (one) "checked a shell session" else "checked shell sessions",
        .mcp => if (one) "used an MCP tool" else "used MCP tools",
        .web_pages => if (one) "read a web page" else "read web pages",
        .web_searches => try webSearchWorkPhrase(scratch, tally),
        .tool_opens => if (one) "opened a tool" else "opened tools",
        .skill_opens => if (one) "opened a skill" else "opened skills",
        .toolbox_searches => "searched the toolbox",
        .reads => if (one) "read a file" else "read files",
        .output_reads => "read more output",
        .searches => "searched",
        .opens => if (one) "opened a file" else "opened files",
        .other_calls => if (one) "used a tool" else "used tools",
    };
}

fn subagentWorkPhrase(tally: StoryTally, one: bool) []const u8 {
    const rows = tally.subagent_rows;
    if (rows.starts > 0) {
        if (rows.starting) return if (rows.starts == 1) "starting a subagent" else "starting subagents";
        return if (rows.starts == 1) "started a subagent" else "started subagents";
    }
    if (rows.messages > 0) {
        if (rows.messaging) return if (rows.messages == 1) "messaging a subagent" else "messaging subagents";
        return if (rows.messages == 1) "messaged a subagent" else "messaged subagents";
    }
    if (tally.subagent_updates > 0) return if (one) "got a subagent update" else "got subagent updates";
    if (rows.onlyWaited()) {
        if (rows.waiting) return if (rows.waitedForOne()) "waiting for a subagent" else "waiting for subagents";
        return if (rows.waitedForOne()) "waited for a subagent" else "waited for subagents";
    }
    return if (one) "used a subagent" else "used subagents";
}

const whole_web_label = "the web";

const web_search_query_argument = "query";

const WebSearchSite = union(enum) {
    none_yet,
    shared: []const u8,
    the_web,

    fn add(self: WebSearchSite, sites: ?[]const u8) WebSearchSite {
        const named = sites orelse return .the_web;
        return switch (self) {
            .none_yet => .{ .shared = named },
            .shared => |shared| if (std.mem.eql(u8, shared, named)) self else .the_web,
            .the_web => .the_web,
        };
    }
};

fn webSearchWorkPhrase(scratch: std.mem.Allocator, tally: StoryTally) ![]const u8 {
    const verb = if (tally.web_searches_running > 0) "searching " else "searched ";
    const sites = switch (tally.web_search_site) {
        .shared => |shared| shared,
        .none_yet, .the_web => whole_web_label,
    };
    const count = if (tally.web_searches > 1) try countNote(scratch, " · ", tally.web_searches, " queries") else "";
    return std.mem.concat(scratch, u8, &.{ verb, sites, count });
}

const SearchSite = struct {
    host: []const u8,
    word: ?[]const u8 = null,
    name: []const u8,
};

const known_search_sites = [_]SearchSite{
    .{ .host = "github.com", .word = "github", .name = "GitHub" },
    .{ .host = "gitlab.com", .word = "gitlab", .name = "GitLab" },
    .{ .host = "stackoverflow.com", .word = "stackoverflow", .name = "Stack Overflow" },
    .{ .host = "reddit.com", .word = "reddit", .name = "Reddit" },
    .{ .host = "wikipedia.org", .word = "wikipedia", .name = "Wikipedia" },
    .{ .host = "youtube.com", .word = "youtube", .name = "YouTube" },
    .{ .host = "arxiv.org", .word = "arxiv", .name = "arXiv" },
    .{ .host = "news.ycombinator.com", .word = "hackernews", .name = "Hacker News" },
    .{ .host = "pypi.org", .name = "PyPI" },
    .{ .host = "npmjs.com", .name = "npm" },
};

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn searchSiteAt(scratch: std.mem.Allocator, host: []const u8) !?SearchSite {
    const bare = if (startsWithIgnoreCase(host, "www.")) host["www.".len..] else host;
    if (bare.len == 0) return null;
    for (known_search_sites) |site| if (std.ascii.eqlIgnoreCase(site.host, bare)) return site;
    return .{ .host = bare, .name = try terminalSafeOrSame(scratch, bare) };
}

fn filterSearchSites(scratch: std.mem.Allocator, field: ?JsonField) ![]const SearchSite {
    const raw = switch (field orelse return &.{}) {
        .array => |raw| raw,
        else => return &.{},
    };
    if (plainSite(raw)) |host| {
        const site = try searchSiteAt(scratch, host) orelse return &.{};
        const one = try scratch.alloc(SearchSite, 1);
        one[0] = site;
        return one;
    }
    if (json_depth.exceeds(raw)) return &.{};
    const hosts = json_decode.parseFromSliceLeaky([]const []const u8, scratch, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var sites: std.ArrayList(SearchSite) = .empty;
    next: for (hosts) |host| {
        const site = try searchSiteAt(scratch, host) orelse continue;
        for (sites.items) |named| if (std.ascii.eqlIgnoreCase(named.host, site.host)) continue :next;
        try sites.append(scratch, site);
    }
    return sites.items;
}

fn plainSite(raw: []const u8) ?[]const u8 {
    const open = skipJsonSpace(raw, 1);
    if (open >= raw.len or raw[open] != '"') return null;
    const end = skipJsonString(raw, open) orelse return null;
    const site = raw[open + 1 .. end - 1];
    if (site.len == 0) return null;
    for (site) |byte| if (byte < 0x20 or byte >= 0x7f or byte == '\\') return null;
    const close = skipJsonSpace(raw, end);
    return if (close + 1 == raw.len and raw[close] == ']') site else null;
}

fn unquotedSearchWord(scratch: std.mem.Allocator, word: []const u8) ![]const u8 {
    const marks = [_][]const u8{ "\"", "“", "”" };
    var quoted = false;
    for (marks) |mark| quoted = quoted or std.mem.find(u8, word, mark) != null;
    if (!quoted) return word;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    next: while (index < word.len) {
        for (marks) |mark| if (std.mem.startsWith(u8, word[index..], mark)) {
            index += mark.len;
            continue :next;
        };
        try out.append(scratch, word[index]);
        index += 1;
    }
    return out.items;
}

fn isSearchSyntax(word: []const u8) bool {
    return std.mem.eql(u8, word, "OR") or std.mem.eql(u8, word, "AND") or startsWithIgnoreCase(word, "site:");
}

fn namesSearchSite(word: []const u8, sites: []const SearchSite) bool {
    for (sites) |site| {
        if (std.ascii.eqlIgnoreCase(word, site.host)) return true;
        if (site.word) |site_word| if (std.ascii.eqlIgnoreCase(word, site_word)) return true;
    }
    return false;
}

fn querySearchSite(scratch: std.mem.Allocator, words: []const []const u8) !?SearchSite {
    for (words) |word| if (startsWithIgnoreCase(word, "site:")) {
        if (try searchSiteAt(scratch, std.mem.trimEnd(u8, word["site:".len..], "/"))) |site| return site;
    };
    for (words) |word| for (known_search_sites) |site| if (site.word) |site_word| {
        if (std.ascii.eqlIgnoreCase(word, site_word)) return site;
    };
    return null;
}

const WebSearchSubject = struct {
    words: ?[]const u8,
    site: ?[]const u8,
};

fn webSearchSubject(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?WebSearchSubject {
    if (!tooling_presentation.isWebSearchName(record.tool_name)) return null;
    const json = record.arguments_json orelse return null;
    const site_argument = tooling_presentation.webSearchSiteArgument(record.tool_name);
    const both = [_][]const u8{ web_search_query_argument, site_argument orelse "" };
    const keys = if (site_argument != null) both[0..] else both[0..1];
    var values: [both.len]?JsonField = @splat(null);
    jsonFields(scratch, json, keys, values[0..keys.len]);
    const query: []const u8 = if (values[0]) |field| switch (field) {
        .string => |text| text,
        else => "",
    } else "";
    var query_words: std.ArrayList([]const u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (tokens.next()) |token| {
        const word = try unquotedSearchWord(scratch, token);
        if (word.len > 0) try query_words.append(scratch, word);
    }
    var sites = try filterSearchSites(scratch, values[1]);
    if (sites.len == 0) if (try querySearchSite(scratch, query_words.items)) |site| {
        const one = try scratch.alloc(SearchSite, 1);
        one[0] = site;
        sites = one;
    };
    var kept: std.ArrayList([]const u8) = .empty;
    var plain: std.ArrayList([]const u8) = .empty;
    for (query_words.items) |word| {
        if (isSearchSyntax(word)) continue;
        try plain.append(scratch, word);
        if (!namesSearchSite(word, sites)) try kept.append(scratch, word);
    }
    const shown = if (kept.items.len > 0) kept.items else plain.items;
    var names: std.ArrayList(u8) = .empty;
    for (sites, 0..) |site, index| {
        if (index > 0) try names.appendSlice(scratch, ", ");
        try names.appendSlice(scratch, site.name);
    }
    return .{
        .words = if (shown.len == 0) null else try terminalSafeOrSame(scratch, try std.mem.join(scratch, " ", shown)),
        .site = if (names.items.len == 0) null else names.items,
    };
}

const WebSearchCall = struct {
    words: ?[]const u8,
    site: ?[]const u8,
    running: bool,
};

fn webSearchCall(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?WebSearchCall {
    if (!tooling_presentation.isWebSearchName(record.tool_name)) return null;
    if (storyCallFailed(record)) return null;
    const running = if (record.outcome) |outcome| switch (outcome) {
        .completed => false,
        else => return null,
    } else true;
    const subject = try webSearchSubject(scratch, record) orelse return null;
    if (subject.words == null and subject.site == null) return null;
    return .{ .words = subject.words, .site = subject.site, .running = running };
}

const WebSearchRowForm = union(enum) {
    lone,
    child: struct {
        verb: bool,
        sites_in_header: bool,
    },
};

const WebSearchRowText = struct { phrase: []const u8, sites: []const u8, words_start: usize };

fn webSearchRowText(scratch: std.mem.Allocator, call: WebSearchCall, form: WebSearchRowForm) !WebSearchRowText {
    const verb = if (call.running) "Searching " else "Searched ";
    switch (form) {
        .lone => {
            const site = call.site orelse whole_web_label;
            const words = call.words orelse return .{ .phrase = try std.mem.concat(scratch, u8, &.{ verb, site }), .sites = "", .words_start = verb.len };
            const head = try std.mem.concat(scratch, u8, &.{ verb, site, " for " });
            return .{ .phrase = try std.mem.concat(scratch, u8, &.{ head, words }), .sites = "", .words_start = head.len };
        },
        .child => |child| {
            const head = if (child.verb) verb else "";
            const words = call.words orelse return .{ .phrase = try std.mem.concat(scratch, u8, &.{ head, call.site orelse whole_web_label }), .sites = "", .words_start = head.len };
            const named_site = if (child.sites_in_header) null else call.site;
            return .{
                .phrase = try std.mem.concat(scratch, u8, &.{ head, words }),
                .sites = if (named_site) |site| try std.mem.concat(scratch, u8, &.{ " · ", site }) else "",
                .words_start = head.len,
            };
        },
    }
}

const SearchSites = struct {
    at: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    sites: []?[]const u8 = &.{},
};

fn readWebSearches(scratch: std.mem.Allocator, rows: []StoryRow, read: *SearchSites) !void {
    read.sites = try scratch.alloc(?[]const u8, rows.len);
    try read.at.ensureTotalCapacity(scratch, @intCast(rows.len));
    for (rows, 0..) |*row, index| {
        const record = row.detail orelse continue;
        row.web_search = try webSearchCall(scratch, record);
        if (row.web_search) |call| {
            read.sites[index] = call.site;
            try read.at.put(scratch, record.entry_id, index);
        }
    }
}

fn webSearchChildForm(rows: []const StoryRow, sites_in_header: bool) WebSearchRowForm {
    const only_searches = for (rows) |*row| {
        if (row.web_search != null) continue;
        const record = row.detail orelse break false;
        if (!tooling_presentation.isWebSearchName(record.tool_name)) break false;
    } else true;
    return .{ .child = .{ .verb = !only_searches, .sites_in_header = sites_in_header } };
}

fn headerNamesSearchSite(scratch: std.mem.Allocator, header: []const u8, tally: StoryTally) !bool {
    const site = switch (tally.web_search_site) {
        .shared => |shared| shared,
        .none_yet, .the_web => return false,
    };
    var plain: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < header.len) {
        if (header[index] == 0x1b and index + 1 < header.len and header[index + 1] == '[') {
            index += 2;
            while (index < header.len and !(header[index] >= 0x40 and header[index] <= 0x7e)) index += 1;
            index += 1;
            continue;
        }
        try plain.append(scratch, header[index]);
        index += 1;
    }
    for ([_][]const u8{ "earched ", "earching " }) |verb| {
        const phrase = try std.mem.concat(scratch, u8, &.{ verb, site });
        var from: usize = 0;
        while (std.mem.find(u8, plain.items[from..], phrase)) |at| {
            const end = from + at + phrase.len;
            if (end == plain.items.len or plain.items[end] == ' ' or plain.items[end] == ',') return true;
            from = end;
        }
    }
    return false;
}

fn firstUnclosedParen(text: []const u8, from: usize) ?usize {
    var depth: usize = 0;
    var outer: ?usize = null;
    for (text[from..], from..) |byte, at| switch (byte) {
        '(' => {
            if (depth == 0) outer = at;
            depth += 1;
        },
        ')' => if (depth > 0) {
            depth -= 1;
        },
        else => {},
    };
    return if (depth > 0) outer else null;
}

const cut_end_words = [_][]const u8{ "a", "an", "the", "and", "or", "for", "of", "to", "in", "on", "with", "by", "from", "at", "as", "vs", "via", "behind" };

fn isCutEndWord(word: []const u8) bool {
    for (cut_end_words) |small| if (std.ascii.eqlIgnoreCase(word, small)) return true;
    return false;
}

fn clipAtWordEnd(scratch: std.mem.Allocator, lead: []const u8, body: []const u8, words_start: usize, tail: []const u8, cols: u16, restyle: []const u8) ![]const u8 {
    const whole = try std.mem.concat(scratch, u8, &.{ lead, body, tail });
    if (display_width.visibleWidthIgnoringAnsi(whole) <= cols) return whole;
    const tail_width = display_width.visibleWidthIgnoringAnsi(tail);
    const lead_width = display_width.visibleWidthIgnoringAnsi(lead);
    const column_cut = clipKeepingTail(scratch, try std.mem.concat(scratch, u8, &.{ lead, body }), tail, cols, restyle);
    if (tail_width * 2 > cols or cols <= tail_width + lead_width + 1) return column_cut;
    const body_cols = cols - tail_width - lead_width - 1;
    var cut = display_width.prefixByWidthIgnoringAnsi(body, body_cols);
    if (cut.len <= words_start) return column_cut;
    if (cut.len < body.len and body[cut.len] != ' ') {
        const space = std.mem.findScalarLast(u8, cut, ' ') orelse return column_cut;
        if (space < words_start) return column_cut;
        cut = cut[0..space];
    }
    while (true) {
        const before = cut.len;
        cut = std.mem.trimEnd(u8, cut, " ,;:-");
        if (cut.len <= words_start) return column_cut;
        if (firstUnclosedParen(cut, words_start)) |open| cut = cut[0..open];
        if (std.mem.findScalarLast(u8, cut, ' ')) |space| {
            if (space >= words_start and isCutEndWord(cut[space + 1 ..])) cut = cut[0..space];
        }
        if (cut.len == before) break;
    }
    return std.mem.concat(scratch, u8, &.{ lead, cut, "…", tail });
}

fn formatStoryHeader(scratch: std.mem.Allocator, tally: StoryTally, summary: Summary, style: SummaryStyle, collapsed: bool) !?StoryHeader {
    var kinds: std.ArrayList(WorkKind) = .empty;
    for (std.enums.values(WorkKind)) |kind| {
        const amount = workAmount(tally, kind);
        if (amount == 0) continue;
        var at = kinds.items.len;
        if (kind != .edits) {
            while (at > 0 and kinds.items[at - 1] != .edits and workAmount(tally, kinds.items[at - 1]) < amount) at -= 1;
        }
        try kinds.insert(scratch, at, kind);
    }

    var lead: std.Io.Writer.Allocating = .init(scratch);
    try lead.writer.writeAll("● ");
    var parts: std.ArrayList([]const u8) = .empty;
    var lead_says_failed = false;
    var mark_shown = true;
    var mark_part: ?usize = null;
    if (kinds.items.len > 0) {
        const first = try workPhrase(scratch, tally, kinds.items[0]);
        try lead.writer.writeByte(std.ascii.toUpper(first[0]));
        try lead.writer.writeAll(first[1..]);
        if (collapsed and kinds.items[0] == .edits) try writeDiffTotals(&lead.writer, tally.diff, style);
        const named = @min(kinds.items.len, header_max_parts);
        for (kinds.items[1..named]) |kind| {
            if (kind == .commands) mark_part = parts.items.len;
            try parts.append(scratch, try std.mem.concat(scratch, u8, &.{ ", ", try workPhrase(scratch, tally, kind) }));
        }
        if (kinds.items.len > named) try parts.append(scratch, ", and more");
        for (kinds.items[named..]) |kind| if (kind == .commands) {
            mark_shown = false;
        };
    } else if (tally.other_failures > 0) {
        try writeCount(&lead.writer, "", tally.other_failures, pluralWord(tally.other_failures, " call failed", " calls failed"));
        lead_says_failed = true;
    } else if (tally.deferred > 0) {
        try lead.writer.writeAll(std.mem.trimEnd(u8, types.context_deferred_tool_status_label, ":"));
    } else {
        return null;
    }

    const runner_note = try tally.mixedRunnerNote(scratch);
    var mark: std.Io.Writer.Allocating = .init(scratch);
    if (mark_shown) {
        if (runner_note.len > 0) try mark.writer.writeAll(runner_note);
        try writeResultMark(&mark.writer, tally, style);
    }
    const turn_ending: usize = if (collapsed) tally.turn_ending_failures else 0;
    const failed = if (lead_says_failed) 0 else tally.earlier_command_failures + turn_ending;
    const last_failed: usize = if (tally.last_command_row_failed) 1 else 0;
    const states = try formatHeaderStates(scratch, if (failed > 0) failed + last_failed else 0, summary);
    const states_without_mark = try formatHeaderStates(scratch, failed + last_failed, summary);
    return .{
        .lead = lead.written(),
        .parts = parts.items,
        .mark = mark.written(),
        .mark_part = mark_part,
        .states = if (mark_shown) states else states_without_mark,
        .states_without_mark = states_without_mark,
    };
}

fn formatHeaderStates(scratch: std.mem.Allocator, failed: usize, summary: Summary) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    try appendSegment(&out.writer, failed, "failed");
    try appendSegment(&out.writer, summary.completion_unreported, "unreported");
    try appendSegment(&out.writer, summary.not_executed, "not executed");
    try appendSegment(&out.writer, summary.timed_out, "timed out");
    try appendSegment(&out.writer, summary.denied, "denied");
    try appendSegment(&out.writer, summary.cancelled, "cancelled");
    return out.written();
}

fn clipStoryHeader(scratch: std.mem.Allocator, header: StoryHeader, cols: u16) ![]const u8 {
    var kept = header.parts.len;
    while (true) {
        const mark_shows = if (header.mark_part) |part| part < kept else true;
        const line = try std.mem.concat(scratch, u8, &.{
            header.lead,
            try std.mem.concat(scratch, u8, header.parts[0..kept]),
            if (kept < header.parts.len) " …" else "",
            if (mark_shows) header.mark else "",
            if (mark_shows) header.states else header.states_without_mark,
        });
        if (display_width.visibleWidthIgnoringAnsi(line) <= cols) return line;
        if (kept == 0) break;
        kept -= 1;
    }
    const tail = if (header.mark_part == null)
        try std.mem.concat(scratch, u8, &.{ header.mark, header.states })
    else
        header.states_without_mark;
    return clipKeepingTail(scratch, header.lead, tail, cols, "");
}

fn clipKeepingTail(scratch: std.mem.Allocator, body: []const u8, tail: []const u8, cols: u16, restyle: []const u8) ![]const u8 {
    const whole = try std.mem.concat(scratch, u8, &.{ body, tail });
    if (display_width.visibleWidthIgnoringAnsi(whole) <= cols) return whole;
    const tail_width = display_width.visibleWidthIgnoringAnsi(tail);
    if (tail_width * 2 > cols) return try clipSummary(scratch, whole, cols);
    const clipped = try clipSummary(scratch, body, cols - @as(u16, @intCast(tail_width)));
    const reset = std.mem.endsWith(u8, clipped, "\x1b[0m") and !std.mem.endsWith(u8, body, "\x1b[0m");
    return try std.mem.concat(scratch, u8, &.{ clipped, if (reset) restyle else "", tail });
}

const StoryRowKind = enum {
    single,
    command,
    session,
    read,
    more_output,
    output_search,
    fetch,
    subagent,
    subagent_wait,
    search,
    edit,
    commands,
    mcp,
    reopened,
};

const StoryIdentity = struct {
    kind: StoryRowKind = .single,
    key: []const u8 = "",
    alias: []const u8 = "",
};

const StoryRow = struct {
    entry: TranscriptEntry,
    entry_id: u32,
    detail: ?*const ToolDetailRecord,
    identity: StoryIdentity,
    count: usize = 1,
    failures: usize = 0,
    search_paths: std.ArrayList([]const u8) = .empty,
    combined: std.ArrayList(*const ToolDetailRecord) = .empty,
    notices: std.ArrayList([]const u8) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    diff: DiffTotals = .{},
    writes: usize = 0,
    named_paths: std.ArrayList([]const u8) = .empty,
    resolved_path: ?[]const u8 = null,
    read_links: std.ArrayList(NameLink) = .empty,
    tries: usize = 0,
    status_index: usize = 0,
    ends_turn: bool = false,
    session: []const u8 = "",
    background: ?*const ToolDetailRecord = null,
    mcp_server: []const u8 = "",
    mcp_tool: ?types.McpToolName = null,
    launch_command: ?[]const u8 = null,
    turn_ended: bool = false,
    starts: bool = false,
    received_messages: usize = 0,
    joined_calls: usize = 0,
    web_search: ?WebSearchCall = null,
    web_search_form: WebSearchRowForm = .lone,
};

fn storyRowName(identity: StoryIdentity) ?[]const u8 {
    return switch (identity.kind) {
        .read, .more_output => identity.key,
        .search, .fetch => if (findByte(identity.key, 0)) |at| identity.key[at + 1 ..] else identity.key,
        .output_search => outputSearchQuery(identity.key),
        else => null,
    };
}

const NameLink = struct { name: []const u8, path: []const u8 };

fn completedResolvedPath(detail: ?*const ToolDetailRecord) ?[]const u8 {
    const record = detail orelse return null;
    if (record.outcome != .completed) return null;
    return record.resolved_path;
}

fn setReadLink(links: *std.ArrayList(NameLink), scratch: std.mem.Allocator, name: []const u8, path: []const u8) !void {
    for (links.items) |*link| if (std.mem.eql(u8, link.name, name)) {
        link.path = path;
        return;
    };
    try links.append(scratch, .{ .name = name, .path = path });
}

fn readLink(row: *const StoryRow, name: []const u8) ?[]const u8 {
    for (row.read_links.items) |link| if (std.mem.eql(u8, link.name, name)) return link.path;
    return null;
}

fn storySearchTool(key: []const u8) []const u8 {
    return if (findByte(key, 0)) |at| key[0..at] else key;
}

fn rowListsNames(row: *const StoryRow) bool {
    return switch (row.identity.kind) {
        .read, .search, .more_output, .output_search, .fetch => row.names.items.len > 1,
        else => false,
    };
}

fn commandRowLabel(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord) !?[]const u8 {
    const record = detail orelse return null;
    if (record.activity_kind != .command) return null;
    const command = rowCommandDisplay(record) orelse return null;
    const status = try entryStatus(scratch, entry) orelse return null;
    const phrase = try reprojectTruncatedCommandPhrase(scratch, status, record) orelse status;
    return commandPhraseLabel(phrase, command);
}

fn rowCommandDisplay(record: *const ToolDetailRecord) ?[]const u8 {
    const display = std.mem.trimEnd(u8, record.command_display orelse return null, status_blank_bytes);
    return if (display.len == 0) null else display;
}

fn commandPhraseLabel(phrase: []const u8, command: []const u8) ?[]const u8 {
    const body = std.mem.trimEnd(u8, phrase, status_blank_bytes);
    if (body.len <= command.len or !std.mem.endsWith(u8, body, command)) return null;
    const label = body[0 .. body.len - command.len];
    return if (label[label.len - 1] == ' ') label else null;
}

fn baseCommandLabel(label: []const u8) []const u8 {
    for ([_][]const u8{ "on remote ", "on isolated " }) |suffix| {
        if (label.len > suffix.len and std.mem.endsWith(u8, label, suffix) and label[label.len - suffix.len - 1] == ' ') {
            return label[0 .. label.len - suffix.len];
        }
    }
    return label;
}

fn uniformCombinedPlacement(scratch: std.mem.Allocator, combined: []const *const ToolDetailRecord) ?types.CommandPlacement {
    var seen: ?types.CommandPlacement = null;
    for (combined) |record| {
        if (isSessionFollowUp(scratch, record)) continue;
        const placement = record.command_placement orelse .local;
        if (placement == .local) return null;
        if (seen) |first| {
            if (first != placement) return null;
        } else {
            seen = placement;
        }
    }
    return seen;
}

fn combinedCommandRowLabel(scratch: std.mem.Allocator, label: []const u8, combined: []const *const ToolDetailRecord) ![]const u8 {
    const base = baseCommandLabel(label);
    if (ranFamily(base)) {
        if (uniformCombinedPlacement(scratch, combined)) |placement| {
            if (placement.runnerPhrase()) |suffix| {
                return std.mem.concat(scratch, u8, &.{ base, suffix, " " });
            }
        }
    }
    return base;
}

fn joinsCommandRow(scratch: std.mem.Allocator, last: *const StoryRow, entry: TranscriptEntry, detail: ?*const ToolDetailRecord) !bool {
    if (detail == null or storyCallFailed(detail)) return false;
    switch (last.identity.kind) {
        .commands => {},
        .command => if (last.count != 1 or last.failures != 0 or storyCallFailed(last.detail)) return false,
        else => return false,
    }
    const label = try commandRowLabel(scratch, entry, detail) orelse return false;
    const last_label = try commandRowLabel(scratch, last.entry, last.detail) orelse return false;
    const base_label = baseCommandLabel(label);
    const base_last = baseCommandLabel(last_label);
    if (std.mem.eql(u8, base_label, base_last)) return true;
    if (!ranFamily(base_label) or !ranFamily(base_last)) return false;
    return !(std.mem.eql(u8, base_label, "Ran ") and std.mem.eql(u8, base_last, still_running_label ++ " "));
}

fn ranFamily(label: []const u8) bool {
    return std.mem.eql(u8, label, "Ran ") or std.mem.eql(u8, label, "Running ") or
        std.mem.eql(u8, label, still_running_label ++ " ");
}

fn sameFilePath(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const long, const short = if (a.len > b.len) .{ a, b } else .{ b, a };
    return short.len > 0 and std.mem.endsWith(u8, long, short) and long[long.len - short.len - 1] == '/';
}

fn joinsByArgument(record: *const ToolDetailRecord) bool {
    const names = [_][]const u8{ "read_file", "grep_files", "glob_files", "edit_file", "write_file", "subagent" };
    for (names) |name| if (std.mem.eql(u8, record.tool_name, name)) return true;
    return false;
}

fn saysNothingYet(scratch: std.mem.Allocator, entry: TranscriptEntry, record: *const ToolDetailRecord) !bool {
    if (!record.streaming or record.outcome != null or storyHasArgs(record)) return false;
    const phrase = std.mem.trim(u8, try entryStatus(scratch, entry) orelse return false, " ");
    return phrase.len > 0 and std.mem.findScalar(u8, phrase, ' ') == null;
}

fn awaitsStatus(scratch: std.mem.Allocator, entry: TranscriptEntry, record: *const ToolDetailRecord) !bool {
    if (record.outcome != null) return false;
    const phrase = try entryStatus(scratch, entry) orelse return false;
    return std.mem.eql(u8, phrase, record.tool_name);
}

test "a started call that still reads as its tool's name has no row and leaves its row as it was" {
    const alloc = std.testing.allocator;
    const edit_args = "{\"path\":\"/w/src/tool_host.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const grep_args = "{\"action\":\"run\",\"command\":\"grep -n wait src/tool_host.zig\"}";
    {
        var entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran grep\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Editing /w/src/tool_host.zig\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● edit_file\x1b[0m\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            storyCommandDetail(1, grep_args, 0, null),
            .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(edit_args) },
            .{ .entry_id = 3, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(edit_args) },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("edit:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "edit_file") == null);
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, text, "\n"), "└ Editing tool_host.zig"));

        entries[2].raw_bytes.bytes = "● Editing /w/src/tool_host.zig\n";
        const named = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(named);
        errdefer std.debug.print("named edit:\n{s}\n", .{named});
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, named, "\n"), "└ Editing tool_host.zig · 2 edits"));
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Wrote /tmp/commit-msg.txt +9\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● write_file\x1b[0m\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("write_file"), .activity_kind = .write, .arguments_json = @constCast("{\"path\":\"/tmp/commit-msg.txt\"}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("write_file"), .activity_kind = .write, .arguments_json = @constCast("{\"path\":\"/tmp/pr-body.md\"}") },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("write:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "write_file") == null);
        const row = std.mem.trim(u8, text, "\n");
        try std.testing.expect(std.mem.findScalar(u8, row, '\n') == null);
        try std.testing.expect(std.mem.startsWith(u8, row, "● Wrote ") and std.mem.endsWith(u8, row, "commit-msg.txt +9"));
    }
    {
        const send_args = "{\"action\":\"interact\",\"session_id\":\"shell-7\",\"chars\":\"y\\n\"}";
        const check_args = "{\"action\":\"interact\",\"session_id\":\"shell-7\"}";
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Sent input to fx-cloud run zig build\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● shell\x1b[0m\n", .class = .tool_status } },
        };
        var send = storyCommandDetail(1, send_args, 0, null);
        send.command_process_presentation = null;
        send.command_display = @constCast("fx-cloud run zig build");
        const check: ToolDetailRecord = .{ .entry_id = 2, .tool_name = @constCast("shell"), .activity_kind = .command, .arguments_json = @constCast(check_args), .command_display = @constCast("fx-cloud run zig build") };
        const lone = try groupTextForTest(alloc, entries[1..], &.{check});
        defer alloc.free(lone);
        errdefer std.debug.print("lone:\n{s}\n", .{lone});
        try std.testing.expectEqualStrings("", std.mem.trim(u8, lone, "\n"));

        const joined = try groupTextForTest(alloc, &entries, &.{ send, check });
        defer alloc.free(joined);
        errdefer std.debug.print("joined:\n{s}\n", .{joined});
        try std.testing.expect(std.mem.find(u8, joined, "shell") == null);
        try std.testing.expectEqualStrings("● Sent input to fx-cloud run zig build ✓", std.mem.trim(u8, joined, "\n"));
    }
}

fn pendingCallRow(scratch: std.mem.Allocator, rows: []StoryRow, entry: TranscriptEntry, record: *const ToolDetailRecord) !?*StoryRow {
    const name = record.tool_name;
    if (std.mem.eql(u8, name, "read_file")) {
        for (rows) |*row| if (row.identity.kind == .read) return row;
    } else if (std.mem.eql(u8, name, "grep_files") or std.mem.eql(u8, name, "glob_files")) {
        for (rows) |*row| if (row.identity.kind == .search and std.mem.eql(u8, storySearchTool(row.identity.key), name)) return row;
    } else if (std.mem.eql(u8, name, "subagent")) {
        if (tooling_presentation.subagentStreamedAgent(record.arguments_json orelse "")) |agent| {
            for (rows) |*row| if (row.identity.kind == .subagent and std.mem.eql(u8, row.identity.key, agent)) return row;
            return null;
        }
        const phrase = std.mem.trim(u8, try entryStatus(scratch, entry) orelse "", " ");
        if (std.mem.findScalar(u8, phrase, ' ') != null) return null;
    } else if (std.mem.eql(u8, name, "edit_file") or std.mem.eql(u8, name, "write_file")) {
        const phrase = try entryStatus(scratch, entry) orelse "";
        if (std.mem.findScalar(u8, phrase, ' ')) |space| {
            const target = phrase[space + 1 ..];
            for (rows) |*row| if (row.identity.kind == .edit and sameFilePath(row.identity.key, target)) return row;
            return null;
        }
    }
    if (joinsByArgument(record)) {
        var index = rows.len;
        while (index > 0) {
            index -= 1;
            const row = &rows[index];
            const row_record = row.detail orelse continue;
            if (std.mem.eql(u8, row_record.tool_name, name) and (!storyCallFailed(row.detail) or std.mem.eql(u8, name, "subagent"))) return row;
        }
        return null;
    }
    if (rows.len == 0) return null;
    const last = &rows[rows.len - 1];
    const last_record = last.detail orelse return null;
    if (!std.mem.eql(u8, last_record.tool_name, name) or storyCallFailed(last.detail)) return null;
    return switch (last.identity.kind) {
        .command, .commands => last,
        else => null,
    };
}

fn combinedCommandSteps(scratch: std.mem.Allocator, records: []const *const ToolDetailRecord) !ShortCommand {
    var ran: std.ArrayList([]const u8) = .empty;
    for (records) |record| {
        const source = storyCommandArg(scratch, record) orelse record.command_display orelse continue;
        const before = ran.items.len;
        var raw_steps: usize = 0;
        if (!try collectShortSteps(scratch, source, &ran, &raw_steps, 0) or ran.items.len == before) {
            ran.shrinkRetainingCapacity(before);
            try ran.append(scratch, unnamedCommandName((try shortText(scratch, source)).text));
        }
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var all: std.ArrayList([]const u8) = .empty;
    var index = ran.items.len;
    while (index > 0) {
        index -= 1;
        if ((try seen.getOrPut(scratch, ran.items[index])).found_existing) continue;
        try all.append(scratch, ran.items[index]);
    }
    std.mem.reverse([]const u8, all.items);
    const kept = @min(all.items.len, short_command_max_steps);
    return .{ .steps = all.items[all.items.len - kept ..], .more = 0, .earlier = all.items.len - kept };
}

const link_close = "\x1b]8;;\x1b\\";

fn writeFileUrlPath(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '-' or byte == '.' or byte == '_' or byte == '~') {
            try writer.writeByte(byte);
        } else {
            const hex = "0123456789ABCDEF";
            try writer.writeAll(&[_]u8{ '%', hex[byte >> 4], hex[byte & 0xf] });
        }
    }
}

fn storyArgInt(scratch: std.mem.Allocator, record: *const ToolDetailRecord, key: []const u8) ?i64 {
    const json = record.arguments_json orelse return null;
    return switch (jsonField(scratch, json, key) orelse return null) {
        .integer => |value| value,
        else => null,
    };
}

fn withoutSuffix(text: []const u8, suffix: []const u8) ?[]const u8 {
    if (text.len <= suffix.len or !std.mem.endsWith(u8, text, suffix)) return null;
    return text[0 .. text.len - suffix.len];
}

fn withoutPrefix(text: []const u8, prefix: []const u8) ?[]const u8 {
    if (text.len <= prefix.len or !std.mem.startsWith(u8, text, prefix)) return null;
    return text[prefix.len..];
}

const SubagentRewording = struct { match: []const u8, reads: []const u8 };

const sent_lead = "sent to ";

const message_rewordings = [_]SubagentRewording{
    .{ .match = sent_lead, .reads = "Messaged *" },
    .{ .match = " busy; message not sent", .reads = "Couldn't message * (busy)" },
    .{ .match = " failed", .reads = "Couldn't message *" },
    .{ .match = " interrupted", .reads = "Cancelled message to *" },
    .{ .match = " feedback not applied", .reads = "Feedback to * not applied" },
    .{ .match = " feedback queued", .reads = "Sent feedback to *" },
    .{ .match = " feedback applied", .reads = "Sent feedback to *" },
};

const report_rewordings = [_]SubagentRewording{
    .{ .match = "from ", .reads = "Message from *" },
    .{ .match = "report from ", .reads = "Report from *" },
    .{ .match = " completed", .reads = "* finished" },
    .{ .match = " cancelled", .reads = "* was cancelled" },
    .{ .match = " interrupted", .reads = "* was interrupted" },
    .{ .match = " lost", .reads = "* was lost" },
};

fn rewordSubagentLead(lead: []const u8, rewordings: []const SubagentRewording) ?SubagentRowParts {
    for (rewordings) |rewording| {
        const match = rewording.match;
        const name = if (match[match.len - 1] == ' ')
            (if (std.mem.startsWith(u8, lead, match)) lead[match.len..] else null)
        else
            withoutSuffix(lead, match);
        if (name) |agent| {
            const star = findByte(rewording.reads, '*').?;
            return .{ .before = rewording.reads[0..star], .names = agent, .after = rewording.reads[star + 1 ..] };
        }
    }
    return null;
}

const SubagentRowParts = struct {
    before: []const u8,
    names: []const u8 = "",
    after: []const u8 = "",

    fn plain(self: SubagentRowParts, scratch: std.mem.Allocator) ![]const u8 {
        if (self.names.len == 0 and self.after.len == 0) return self.before;
        return std.mem.concat(scratch, u8, &.{ self.before, self.names, self.after });
    }

    fn styled(self: SubagentRowParts, scratch: std.mem.Allocator, restyle: []const u8) ![]const u8 {
        const theme = shared_theme.current();
        var any = false;
        var check = std.mem.splitSequence(u8, self.names, ", ");
        while (check.next()) |name| if (agentNameStyle(theme, name).len > 0) {
            any = true;
            break;
        };
        if (!any) return self.plain(scratch);
        var out: std.Io.Writer.Allocating = .init(scratch);
        writeStyledAgentNames(&out.writer, theme, self, restyle) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
};

fn agentNameStyle(theme: shared_theme.Theme, name: []const u8) []const u8 {
    if (!subagent_domain.validAgentName(name)) return "";
    return shared_theme.agentStyle(theme, name);
}

fn writeStyledAgentNames(writer: *std.Io.Writer, theme: shared_theme.Theme, parts: SubagentRowParts, restyle: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(parts.before);
    var names = std.mem.splitSequence(u8, parts.names, ", ");
    var first = true;
    while (names.next()) |name| {
        if (!first) try writer.writeAll(", ");
        first = false;
        const open = agentNameStyle(theme, name);
        if (open.len == 0) {
            try writer.writeAll(name);
            continue;
        }
        try writer.writeAll(open);
        try writer.writeAll(name);
        try writer.writeAll(shared_theme.closingFor(open));
        try writer.writeAll(restyle);
    }
    try writer.writeAll(parts.after);
}

fn namedLeadParts(lead: []const u8, agent: ?[]const u8) SubagentRowParts {
    const name = agent orelse return .{ .before = lead };
    if (std.mem.eql(u8, lead, name)) return .{ .before = "", .names = lead };
    if (lead.len > name.len and std.mem.startsWith(u8, lead, name) and lead[name.len] == ' ')
        return .{ .before = "", .names = lead[0..name.len], .after = lead[name.len..] };
    if (lead.len > name.len and std.mem.endsWith(u8, lead, name) and lead[lead.len - name.len - 1] == ' ')
        return .{ .before = lead[0 .. lead.len - name.len], .names = lead[lead.len - name.len ..] };
    return .{ .before = lead };
}

fn subagentRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord, started: bool) !?[]const u8 {
    const parts = try subagentRowPhraseParts(scratch, phrase, record, started) orelse return null;
    return try parts.plain(scratch);
}

fn subagentRowPhraseParts(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord, started: bool) !?SubagentRowParts {
    if (!std.mem.eql(u8, record.tool_name, "subagent")) return null;
    const lead = if (std.mem.find(u8, phrase, " · ")) |at| phrase[0..at] else phrase;
    if (lead.len == 0) return null;
    const action = storyArgString(scratch, record, "action");
    const agent = storyArgString(scratch, record, "agent");
    if (action) |name| if (std.mem.eql(u8, name, "message")) {
        if (started and std.mem.startsWith(u8, lead, sent_lead)) return .{ .before = "Started ", .names = lead[sent_lead.len..] };
        if (rewordSubagentLead(lead, &message_rewordings)) |ended| return ended;
        if (record.outcome == null) return try runningSubagentParts(scratch, phrase, record, started) orelse namedLeadParts(lead, agent);
        return namedLeadParts(lead, agent);
    };
    if (action == null and record.outcome == null and !record.subagent_report) {
        if (try runningSubagentParts(scratch, phrase, record, started)) |running| return running;
    }
    if (action == null) return rewordSubagentLead(lead, &report_rewordings) orelse
        namedLeadParts(lead, lead[0 .. findByte(lead, ' ') orelse lead.len]);
    if (stoppedWaitNames(scratch, record, lead)) |names| return .{ .before = "Stopped waiting for ", .names = names };
    const verbs = [_][]const u8{ "waited ", "waiting ", "checked ", "checking ", "stopped ", "stopping ", "closed ", "closing ", "couldn't " };
    for (verbs) |verb| if (std.mem.startsWith(u8, lead, verb)) {
        const capital = try scratch.dupe(u8, lead);
        capital[0] = std.ascii.toUpper(capital[0]);
        var target = capital[verb.len..];
        for ([_][]const u8{ "wait for ", "check ", "stop ", "close ", "for " }) |word| {
            if (std.mem.startsWith(u8, target, word)) {
                target = target[word.len..];
                break;
            }
        }
        const unlisted = std.mem.eql(u8, target, "subagents") and
            !(agent != null and std.mem.eql(u8, agent.?, "subagents"));
        if (unlisted) return .{ .before = capital };
        return .{ .before = capital[0 .. capital.len - target.len], .names = target };
    };
    if (record.outcome == null) {
        if (try runningSubagentParts(scratch, phrase, record, started)) |running| return running;
        if (std.mem.findScalar(u8, lead, ' ') == null) if (try activeSubagentLead(scratch, record)) |active| return .{ .before = active };
    }
    return namedLeadParts(lead, agent);
}

fn activeSubagentLead(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    const call: types.ToolCall = .{ .id = "", .name = record.tool_name, .arguments_json = record.arguments_json orelse return null };
    const action = try tooling_presentation.subagentAction(scratch, call, .active) orelse return null;
    if (action.label.len == 0) return null;
    action.label[0] = std.ascii.toUpper(action.label[0]);
    return action.label;
}

const streaming_subagent_verbs = [_]struct { action: []const u8, verb: []const u8 }{
    .{ .action = "wait", .verb = "Waiting for " },
    .{ .action = "status", .verb = "Checking " },
    .{ .action = "stop", .verb = "Stopping " },
    .{ .action = "close", .verb = "Closing " },
};

const RunningSubagentCall = struct { action: []const u8, agent: []const u8 };

fn runningSubagentCall(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord) ?RunningSubagentCall {
    const agent = if (record.arguments_json) |json|
        storyArgString(scratch, record, "agent") orelse tooling_presentation.subagentStreamedAgent(json) orelse return null
    else
        streamingStatusAgent(phrase) orelse return null;
    const action = storyArgString(scratch, record, "action") orelse
        tooling_presentation.subagentStreamedAction(record.arguments_json orelse "") orelse "message";
    return .{ .action = action, .agent = agent };
}

fn runningSubagentParts(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord, started: bool) !?SubagentRowParts {
    const call = runningSubagentCall(scratch, phrase, record) orelse return null;
    const verb = if (std.mem.eql(u8, call.action, "message"))
        (if (started) "Starting " else "Messaging ")
    else for (streaming_subagent_verbs) |entry| {
        if (std.mem.eql(u8, entry.action, call.action)) break entry.verb;
    } else return null;
    return .{ .before = verb, .names = try terminalSafeText(scratch, call.agent) };
}

fn streamingStatusAgent(phrase: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, phrase, " \t\r\n");
    const space = std.mem.findScalar(u8, trimmed, ' ') orelse return null;
    const name = trimmed[space + 1 ..];
    if (name.len == 0 or std.mem.findAny(u8, name, " \t") != null) return null;
    return name;
}

const new_subagent_result_marker = "starts with no history";

fn messageStarts(scratch: std.mem.Allocator, details: []const ToolDetailRecord, entry: TranscriptEntry, detail: ?*const ToolDetailRecord) !bool {
    const record = detail orelse return false;
    if (!std.mem.eql(u8, record.tool_name, "subagent") or record.subagent_report) return false;
    if (record.subagent_started) return true;
    if (record.outcome != null) {
        const result = record.result orelse return false;
        return record.outcome == .completed and std.mem.find(u8, result, new_subagent_result_marker) != null;
    }
    const call = runningSubagentCall(scratch, try entryStatus(scratch, entry) orelse "", record) orelse return false;
    if (!std.mem.eql(u8, call.action, "message")) return false;
    return !subagentOpenBefore(scratch, details, record.entry_id, call.agent);
}

fn subagentOpenBefore(scratch: std.mem.Allocator, details: []const ToolDetailRecord, before: u32, agent: []const u8) bool {
    var latest_entry_id: ?u32 = null;
    var open = false;
    for (details) |*earlier| {
        if (earlier.entry_id >= before or earlier.outcome != .completed) continue;
        if (!std.mem.eql(u8, earlier.tool_name, "subagent") or earlier.subagent_report) continue;
        const json = earlier.arguments_json orelse continue;
        if (std.mem.find(u8, json, agent) == null) continue;
        const action = storyArgString(scratch, earlier, "action") orelse continue;
        const leaves_open = if (std.mem.eql(u8, action, "message"))
            true
        else if (std.mem.eql(u8, action, "close"))
            false
        else
            continue;
        const matches = switch (subagentTarget(scratch, earlier)) {
            .named => |named| std.mem.eql(u8, named, agent),
            .many => |agents| !leaves_open and blk: {
                for (agents) |name| if (std.mem.eql(u8, name, agent)) break :blk true;
                break :blk false;
            },
            .none, .unknown => false,
        };
        if (!matches) continue;
        if (latest_entry_id) |latest| if (earlier.entry_id < latest) continue;
        latest_entry_id = earlier.entry_id;
        open = leaves_open;
    }
    return open;
}

fn moreOutputHandle(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result")) return null;
    return try read_tool_result_presentation.rangeReadHandle(scratch, record.arguments_json orelse return null);
}

const OutputSources = std.StringHashMapUnmanaged(usize);

fn collectOutputSources(alloc: std.mem.Allocator, details: []const ToolDetailRecord, checkpoint: ?*build_checkpoint.BuildCheckpoint) !OutputSources {
    var sources: OutputSources = .empty;
    errdefer sources.deinit(alloc);
    for (details, 0..) |record, index| {
        try build_checkpoint.tick(checkpoint);
        if (record.result_handle) |handle| try sources.put(alloc, handle, index);
        if (record.command_artifact_handle) |handle| try sources.put(alloc, handle, index);
        if (record.command_output_replay) |replay| switch (replay) {
            .available => |descriptor| try sources.put(alloc, descriptor.handle, index),
            .unavailable => {},
        };
    }
    return sources;
}

const more_output_marker = "more output from ";

fn moreOutputSource(phrase: []const u8) ?[]const u8 {
    const at = std.mem.find(u8, phrase, more_output_marker) orelse return null;
    const source = std.mem.trim(u8, phrase[at + more_output_marker.len ..], " ");
    return if (source.len == 0) null else source;
}

const UrlParts = struct { host: []const u8, path: []const u8 };

fn urlParts(url: []const u8) ?UrlParts {
    const authority = text_utils.urlAuthority(url) orelse return null;
    const scheme = url[0 .. authority.start - "://".len];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return null;
    for (url[authority.start..authority.end]) |byte| if (byte < 0x20 or byte == 0x7f or byte == '\\') return null;
    const host = url[authority.host_start..authority.end];
    if (!hostHasNumericPort(host)) return null;
    const after_host = url[authority.end..];
    return .{ .host = host, .path = after_host[0 .. std.mem.findAny(u8, after_host, "?#") orelse after_host.len] };
}

fn hostHasNumericPort(host: []const u8) bool {
    const name_end = if (std.mem.startsWith(u8, host, "["))
        (std.mem.findScalar(u8, host, ']') orelse return false) + 1
    else
        std.mem.findScalar(u8, host, ':') orelse host.len;
    if (name_end == 0 or std.mem.eql(u8, host[0..name_end], "[]")) return false;
    const port = host[name_end..];
    if (port.len == 0) return true;
    if (port.len == 1 or port[0] != ':') return false;
    for (port[1..]) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn urlHost(url: []const u8) ?[]const u8 {
    return (urlParts(url) orelse return null).host;
}

fn pathFileName(path: []const u8) ?[]const u8 {
    const name = std.Io.Dir.path.basenamePosix(std.mem.trimEnd(u8, path, "/"));
    return if (name.len > 0) name else null;
}

const OutputSourceName = struct { full: []const u8, short: []const u8 };

fn outputSourceName(scratch: std.mem.Allocator, source: *const ToolDetailRecord) !?OutputSourceName {
    if (isShellCommandCall(scratch, source)) {
        const command = storyCommandArg(scratch, source) orelse source.command_display orelse return null;
        const trimmed = std.mem.trim(u8, command, " \t\r\n");
        return .{ .full = trimmed, .short = try shortCommand(scratch, command) orelse trimmed };
    }
    if (storyArgString(scratch, source, "path")) |path| return .{ .full = path, .short = pathFileName(path) orelse return null };
    if (storyArgString(scratch, source, "url")) |url| return .{ .full = url, .short = urlHost(url) orelse return null };
    return null;
}

fn phraseSourceName(scratch: std.mem.Allocator, source: []const u8, handle: []const u8) !?OutputSourceName {
    if (std.mem.endsWith(u8, source, "...") or std.mem.endsWith(u8, source, "\u{2026}")) return null;
    if (command_replay_store.isReplayHandle(handle)) return .{ .full = source, .short = try shortCommand(scratch, source) orelse source };
    if (urlHost(source)) |host| return .{ .full = source, .short = host };
    return .{ .full = source, .short = pathFileName(source) orelse source };
}

fn savedOutputName(
    scratch: std.mem.Allocator,
    handle: []const u8,
    phrase_source: ?[]const u8,
    details: []const ToolDetailRecord,
    output_sources: *const OutputSources,
) !?OutputSourceName {
    if (output_sources.get(handle)) |index| if (try outputSourceName(scratch, &details[index])) |name| return name;
    return try phraseSourceName(scratch, phrase_source orelse return null, handle);
}

const searched_output_marker = " output for ";

fn searchedOutputSource(phrase: []const u8, noun: []const u8, quoted_query: []const u8) ?[]const u8 {
    const before_query = withoutSuffix(phrase, quoted_query) orelse return null;
    const lead = withoutSuffix(before_query, searched_output_marker) orelse return null;
    const space = findByte(lead, ' ') orelse return null;
    const source = lead[space + 1 ..];
    if (source.len == 0 or std.mem.eql(u8, source, noun)) return null;
    return source;
}

fn savedOutputIdentity(
    scratch: std.mem.Allocator,
    entry: TranscriptEntry,
    detail: ?*const ToolDetailRecord,
    details: []const ToolDetailRecord,
    output_sources: *const OutputSources,
    inner: StoryIdentity,
) !StoryIdentity {
    const record = detail orelse return inner;
    if (storyCallFailed(detail)) return inner;
    const cancelled = record.outcome == .cancelled;
    if (record.outcome) |outcome| if (outcome != .completed and !cancelled) return inner;
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result")) return inner;
    const arguments_json = record.arguments_json orelse return inner;
    const shared = try sharedSavedOutputIdentity(scratch, try entryStatus(scratch, entry) orelse "", arguments_json, details, output_sources) orelse return inner;
    if (cancelled) return .{ .key = try savedOutputRowTarget(scratch, shared) };
    return shared;
}

fn sharedSavedOutputIdentity(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    arguments_json: []const u8,
    details: []const ToolDetailRecord,
    output_sources: *const OutputSources,
) !?StoryIdentity {
    if (try read_tool_result_presentation.rangeReadHandle(scratch, arguments_json)) |handle| {
        const name = try savedOutputName(scratch, handle, moreOutputSource(phrase), details, output_sources) orelse return null;
        return .{ .kind = .more_output, .key = try std.mem.concat(scratch, u8, &.{ name.full, "\x00", name.short }) };
    }
    const search = try read_tool_result_presentation.outputSearch(scratch, arguments_json) orelse return null;
    const noun = read_tool_result_presentation.savedOutputNoun(search.handle);
    const output = try searchedOutputName(scratch, search.handle, searchedOutputSource(phrase, noun, search.quoted_query), details, output_sources);
    return .{ .kind = .output_search, .key = try std.mem.concat(scratch, u8, &.{ output.full, "\x00", output.short, "\x00", try rowQuotedQuery(scratch, search.quoted_query) }) };
}

const web_results_label = "web results";

const output_search_marker = " for ";

fn searchedOutputName(
    scratch: std.mem.Allocator,
    handle: []const u8,
    phrase_source: ?[]const u8,
    details: []const ToolDetailRecord,
    output_sources: *const OutputSources,
) !OutputSourceName {
    if (output_sources.get(handle)) |index| {
        const tool = details[index].tool_name;
        if (tooling_presentation.isWebSearchName(tool)) return .{ .full = handle, .short = web_results_label };
    }
    const name = try savedOutputName(scratch, handle, phrase_source, details, output_sources) orelse
        OutputSourceName{ .full = handle, .short = read_tool_result_presentation.savedOutputNoun(handle) };
    return .{ .full = name.full, .short = try std.mem.concat(scratch, u8, &.{ name.short, " output" }) };
}

fn rowQuotedQuery(scratch: std.mem.Allocator, quoted_query: []const u8) ![]const u8 {
    if (quoted_query.len < 2) return quoted_query;
    const query = quoted_query[1 .. quoted_query.len - 1];
    if (findByte(query, '"') == null) return quoted_query;
    return std.mem.concat(scratch, u8, &.{ "\u{201C}", query, "\u{201D}" });
}

fn moreOutputShortName(key: []const u8) []const u8 {
    const source = outputSearchSource(key);
    return if (findByte(source, 0)) |at| source[at + 1 ..] else source;
}

fn outputSearchSource(key: []const u8) []const u8 {
    const first = findByte(key, 0) orelse return key;
    const second = std.mem.findScalarPos(u8, key, first + 1, 0) orelse return key;
    return key[0..second];
}

fn outputSearchQuery(key: []const u8) []const u8 {
    const source = outputSearchSource(key);
    return if (source.len < key.len) key[source.len + 1 ..] else "";
}

const SavedReadWords = struct { verb: []const u8, target: []const u8 };

fn savedReadWords(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?SavedReadWords {
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result") or storyCallFailed(record)) return null;
    const State = enum { running, done, cancelled };
    const state: State = if (record.outcome) |outcome| switch (outcome) {
        .completed => .done,
        .cancelled => .cancelled,
        else => return null,
    } else .running;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, record.arguments_json orelse return null, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const words = read_tool_result_presentation.presentation(parsed.object) orelse return null;
    const verb = switch (state) {
        .running => words.action_label,
        .done => words.completed_action_label,
        .cancelled => cancelled_label,
    };
    return .{ .verb = verb, .target = words.label_arg_default };
}

fn savedReadVerb(scratch: std.mem.Allocator, row: *const StoryRow, fallback: []const u8) ![]const u8 {
    const record = row.detail orelse return fallback;
    const words = try savedReadWords(scratch, record) orelse return fallback;
    return words.verb;
}

fn outputSearchHead(scratch: std.mem.Allocator, verb: []const u8, key: []const u8) ![]const u8 {
    return std.mem.concat(scratch, u8, &.{ verb, " ", try terminalSafeText(scratch, moreOutputShortName(key)), output_search_marker });
}

fn savedOutputRowTarget(scratch: std.mem.Allocator, identity: StoryIdentity) ![]const u8 {
    const source = try terminalSafeText(scratch, moreOutputShortName(identity.key));
    return switch (identity.kind) {
        .output_search => std.mem.concat(scratch, u8, &.{ source, output_search_marker, outputSearchQuery(identity.key) }),
        else => std.mem.concat(scratch, u8, &.{ more_output_marker, source }),
    };
}

fn savedReadRowPhrase(scratch: std.mem.Allocator, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    if (try reopenedRowPhrase(scratch, row)) |phrase| return phrase;
    const words = try savedReadWords(scratch, record) orelse return null;
    const target = switch (row.identity.kind) {
        .more_output, .output_search => try savedOutputRowTarget(scratch, row.identity),
        .single => if (row.identity.key.len > 0) row.identity.key else words.target,
        else => return null,
    };
    return try std.mem.concat(scratch, u8, &.{ words.verb, " ", target });
}

const ReopenedCall = struct { phrase: []const u8, id: []const u8 };

fn reopenedRecordNoun(kind: read_tool_result_presentation.OpenedRecordId.Kind) []const u8 {
    return switch (kind) {
        .tool_call => "an earlier tool call",
        .turn => "an earlier turn",
        .compaction => "an earlier summary",
    };
}

fn reopenedCallWords(scratch: std.mem.Allocator, saved: types.OpenedRecord) !?[]const u8 {
    const target = saved.target;
    return switch (saved.kind) {
        .read => try reopenedFileWords(scratch, "read of ", target),
        .edit => try reopenedFileWords(scratch, "edit of ", target),
        .write => try reopenedFileWords(scratch, "write of ", target),
        .search => try std.mem.concat(scratch, u8, &.{
            "search for ",
            try rowQuotedQuery(scratch, try std.mem.concat(scratch, u8, &.{ "\"", try terminalSafeText(scratch, target), "\"" })),
        }),
        .run => try std.mem.concat(scratch, u8, &.{ "run of ", try shortCommand(scratch, target) orelse try terminalSafeText(scratch, target) }),
        .fetch => try std.mem.concat(scratch, u8, &.{ "fetch of ", try fetchTargetText(scratch, target) }),
        .mcp => try std.mem.concat(scratch, u8, &.{ "use of ", try mcpToolWords(scratch, target, "") orelse unnamed_mcp_tool }),
    };
}

fn reopenedFileWords(scratch: std.mem.Allocator, action: []const u8, path: []const u8) !?[]const u8 {
    const name = pathFileName(path) orelse return null;
    return try std.mem.concat(scratch, u8, &.{ action, try terminalSafeText(scratch, name) });
}

fn reopenedCall(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?ReopenedCall {
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result")) return null;
    const opened = try read_tool_result_presentation.openedRecordId(scratch, record.arguments_json orelse return null) orelse return null;
    const noun = reopenedRecordNoun(opened.kind);
    const phrase = if (storyCallFailed(record))
        try std.mem.concat(scratch, u8, &.{ "Couldn't reopen ", noun })
    else if (record.outcome) |outcome| switch (outcome) {
        .completed => named: {
            if (opened.kind == .tool_call) if (record.opened_record) |saved| if (try reopenedCallWords(scratch, saved)) |words| {
                break :named try std.mem.concat(scratch, u8, &.{ "Reopened earlier ", words });
            };
            break :named try std.mem.concat(scratch, u8, &.{ "Reopened ", noun });
        },
        .cancelled => try std.mem.concat(scratch, u8, &.{ cancelled_label, " reopening ", noun }),
        else => return null,
    } else try std.mem.concat(scratch, u8, &.{ "Reopening ", noun });
    return .{ .phrase = phrase, .id = opened.id };
}

fn reopenedRowPhrase(scratch: std.mem.Allocator, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    if (row.identity.kind == .reopened and row.count > 1) {
        if (record.outcome == null) return try countNote(scratch, "Re-reading ", row.count, " earlier results");
        return try countNote(scratch, "Re-read ", row.count, " earlier results from before compaction");
    }
    return if (try reopenedCall(scratch, record)) |call| call.phrase else null;
}

fn reopenedRecordIdentity(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    const record = detail orelse return identity;
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result") or storyCallFailed(detail)) return identity;
    if (record.outcome) |outcome| if (outcome != .completed) return identity;
    _ = try read_tool_result_presentation.openedRecordId(scratch, record.arguments_json orelse return identity) orelse return identity;
    return .{ .kind = .reopened };
}

const saved_page_for_test = ToolDetailRecord{
    .entry_id = 90,
    .tool_name = @constCast("web_fetch"),
    .activity_kind = .read,
    .arguments_json = @constCast("{\"url\":\"https://github.com/example/project\"}"),
    .outcome = .completed,
    .result_handle = @constCast("result-14acc.txt"),
};

fn savedSearchForTest(entry_id: u32, comptime query: []const u8, outcome: ?types.ToolOutcomeKind) ToolDetailRecord {
    const arguments = "{\"handle\":\"result-14acc.txt\",\"query\":\"" ++ query ++ "\"}";
    return .{ .entry_id = entry_id, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast(arguments), .outcome = outcome, .streaming = outcome == null };
}

test "searches of one saved output share one row that names the source by its short name and each search once" {
    const alloc = std.testing.allocator;
    const page = "https://github.com/example/project";
    const finished = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Searched " ++ page ++ " output for \"npx\"\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched " ++ page ++ " output for \" fx\"\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Searched " ++ page ++ " output for \"terminal\"\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        saved_page_for_test,
        savedSearchForTest(1, "npx", .completed),
        savedSearchForTest(2, " fx", .completed),
        savedSearchForTest(3, "terminal", .completed),
    };
    const text = try groupTextForTest(alloc, &finished, &details);
    defer alloc.free(text);
    errdefer std.debug.print("finished:\n{s}\n", .{text});
    try std.testing.expectEqualStrings("● Searched github.com output for \"npx\", \" fx\", \"terminal\"", std.mem.trim(u8, text, "\n"));

    const other = [_]TranscriptEntry{
        finished[0],
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Searched /w/notes.md output for \"todo\"\n", .class = .tool_status } },
        finished[1],
    };
    const other_details = [_]ToolDetailRecord{
        saved_page_for_test,
        .{ .entry_id = 91, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/notes.md\"}"), .outcome = .completed, .result_handle = @constCast("result-2222.txt") },
        savedSearchForTest(1, "npx", .completed),
        .{ .entry_id = 4, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"result-2222.txt\",\"query\":\"todo\"}"), .outcome = .completed },
        savedSearchForTest(2, " fx", .completed),
    };
    const two = try groupTextForTest(alloc, &other, &other_details);
    defer alloc.free(two);
    errdefer std.debug.print("two outputs:\n{s}\n", .{two});
    try std.testing.expect(std.mem.find(u8, two, "├ Searched github.com output for \"npx\", \" fx\"\n") != null);
    try std.testing.expect(std.mem.find(u8, two, "└ Searched notes.md output for \"todo\"") != null);
    try std.testing.expect(std.mem.find(u8, two, page) == null);

    var narrow = try build(alloc, &finished, &details, 54);
    defer narrow.deinit(alloc);
    const narrow_row = std.mem.trimEnd(u8, narrow.entry_actions.items[0].override.bytes, "\n");
    errdefer std.debug.print("narrow: {s}\n", .{narrow_row});
    try std.testing.expectEqualStrings("● Searched github.com output for +1, \" fx\", \"terminal\"", narrow_row);

    var wide_details = details;
    wide_details[3] = savedSearchForTest(3, "検索語", .completed);
    var wide = try build(alloc, &finished, &wide_details, 54);
    defer wide.deinit(alloc);
    const wide_row = std.mem.trimEnd(u8, wide.entry_actions.items[0].override.bytes, "\n");
    errdefer std.debug.print("wide: {s}\n", .{wide_row});
    try std.testing.expectEqualStrings("● Searched github.com output for +1, \" fx\", \"検索語\"", wide_row);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(wide_row) <= 54);
}

test "a group that searches the web, fetches two pages, and searches the saved results keeps its header" {
    const alloc = std.testing.allocator;
    const handle = "result-a228d.txt";
    const refused = "http://127.0.0.1/protocol/v1/prompt-turn";
    const denied = "https://agentclientprotocol.com/protocol/v1/slash-commands";
    const entries = [_]TranscriptEntry{
        fetchEntryForTest(1, "● Searched Agent Client Protocol prompt turn\n"),
        fetchEntryForTest(2, "● Failed " ++ refused ++ ": web_fetch refuses private network addresses\n"),
        fetchEntryForTest(3, "● Denied " ++ denied ++ "\n"),
        fetchEntryForTest(4, "● Searched saved output for \"\"url\":\"https://agentclientprotocol.com\"\n"),
    };
    const search = ToolDetailRecord{ .entry_id = 4, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"" ++ handle ++ "\",\"query\":\"\\\"url\\\":\\\"https://agentclientprotocol.com\"}"), .outcome = .completed };
    const Case = struct { tool: []const u8, header: []const u8 };
    const cases = [_]Case{
        .{ .tool = "exa_search", .header = "● Searched the web, searched · 1 denied" },
        .{ .tool = "web_search", .header = "● Searched the web, searched · 1 denied" },
    };
    for (cases) |case| {
        const web_search = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast(case.tool), .activity_kind = .read, .arguments_json = @constCast("{\"query\":\"Agent Client Protocol prompt turn\"}"), .outcome = .completed, .result_handle = @constCast(handle) };
        const text = try groupTextForTest(alloc, &entries, &.{ web_search, fetchDetailForTest(2, refused, .failed), fetchDetailForTest(3, denied, .denied), search });
        defer alloc.free(text);
        errdefer std.debug.print("{s}:\n{s}\n", .{ case.tool, text });
        try std.testing.expectEqualStrings(case.header, firstLineForTest(text));
        try std.testing.expect(std.mem.find(u8, text, "└ Searched web results for “\"url\":\"https://agentclientprotocol.com”") != null);
    }
}

test "a row and its Ctrl+O line show a control byte in core's status as its escape, a search's query or a command's" {
    const alloc = std.testing.allocator;
    const searched = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● Searched a\xc2\x9b31mred\n", .class = .tool_status } };
    const ran = TranscriptEntry{ .raw_bytes = .{ .id = 2, .bytes = "● Ran printf a\xc2\x9b31mred\n", .class = .tool_status } };
    const labelled = TranscriptEntry{ .raw_bytes = .{ .id = 3, .bytes = "● Ran\xc2\x9b31m printf ok\n", .class = .tool_status } };
    const Case = struct { entry: TranscriptEntry, detail: ToolDetailRecord, row: ?[]const u8, shown: []const u8 };
    const cases = [_]Case{
        .{ .entry = searched, .detail = .{ .entry_id = 1, .tool_name = @constCast("exa_search"), .activity_kind = .read, .arguments_json = @constCast("{\"query\":\"a\\u009b31mred\"}"), .outcome = .completed }, .row = "● Searched the web for a\\u{009b}31mred", .shown = "a\\u{009b}31mred" },
        .{ .entry = searched, .detail = .{ .entry_id = 1, .tool_name = @constCast("web_search"), .activity_kind = .read, .arguments_json = @constCast("{\"query\":\"a\\u009b31mred\"}"), .outcome = .completed }, .row = "● Searched the web for a\\u{009b}31mred", .shown = "a\\u{009b}31mred" },
        .{ .entry = ran, .detail = storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"printf a\\u009b31mred\"}", 0, null), .row = null, .shown = "a\\u{009b}31mred" },
        .{ .entry = labelled, .detail = storyCommandDetail(3, "{\"action\":\"run\",\"command\":\"printf ok\"}", 0, null), .row = null, .shown = "Ran\\u{009b}31m printf" },
    };
    for (cases) |case| {
        const row = try groupTextForTest(alloc, &.{case.entry}, &.{case.detail});
        defer alloc.free(row);
        const line = try formatExpandedChild(alloc, case.entry, &case.detail);
        defer alloc.free(line);
        errdefer std.debug.print("{s}:\nrow: {f}\nCtrl+O: {f}\n", .{ case.detail.tool_name, text_utils.terminalSafe(row), text_utils.terminalSafe(line) });
        if (case.row) |shown| try std.testing.expectEqualStrings(shown, std.mem.trim(u8, row, "\n"));
        var scratch_state = std.heap.ArenaAllocator.init(alloc);
        defer scratch_state.deinit();
        for ([_][]const u8{ row, line }) |drawn| try std.testing.expect(std.mem.find(u8, drawn, "\xc2\x9b") == null);
        const visible = (try normalizeStatusPhrase(scratch_state.allocator(), std.mem.trim(u8, line, "\n"))).?;
        try std.testing.expect(std.mem.find(u8, visible, case.shown) != null);
    }
}

const SearchCallForTest = struct { entry: TranscriptEntry, detail: ToolDetailRecord };

fn webSearchCallForTest(
    comptime id: u32,
    comptime tool: []const u8,
    comptime query: []const u8,
    comptime other_arguments: []const u8,
    comptime core_filter: []const u8,
    comptime outcome: ?types.ToolOutcomeKind,
) SearchCallForTest {
    const core_query = if (query.len <= 120) query else query[0..117] ++ "...";
    const verb = if (outcome == null) "Searching" else "Searched";
    return .{
        .entry = .{ .raw_bytes = .{ .id = id, .bytes = "● " ++ verb ++ " " ++ core_query ++ core_filter ++ "\n", .class = .tool_status } },
        .detail = .{
            .entry_id = id,
            .tool_name = @constCast(tool),
            .activity_kind = .read,
            .arguments_json = @constCast("{\"query\":\"" ++ query ++ "\"" ++ other_arguments ++ "}"),
            .outcome = outcome,
        },
    };
}

fn expectSearchRowsForTest(alloc: std.mem.Allocator, calls: []const SearchCallForTest, cols: u16, want: []const u8) !void {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const entries = try scratch.alloc(TranscriptEntry, calls.len);
    const resumed = try scratch.alloc(ToolDetailRecord, calls.len);
    const live = try scratch.alloc(ToolDetailRecord, calls.len);
    for (calls, entries, resumed, live) |call, *entry, *resumed_detail, *live_detail| {
        entry.* = call.entry;
        resumed_detail.* = call.detail;
        live_detail.* = call.detail;
        live_detail.presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 };
    }
    var expected: std.Io.Writer.Allocating = .init(scratch);
    var actual: std.Io.Writer.Allocating = .init(scratch);
    for ([_]struct { name: []const u8, details: []const ToolDetailRecord }{ .{ .name = "live", .details = live }, .{ .name = "resumed", .details = resumed } }) |view| {
        const painted = try paintedGroupForTest(scratch, entries, view.details, cols);
        const text = try visibleLinesForTest(scratch, painted, cols);
        try expected.writer.print("{d} {s}:\n{s}\n", .{ cols, view.name, want });
        try actual.writer.print("{d} {s}:\n{s}\n", .{ cols, view.name, std.mem.trim(u8, text, "\n") });
    }
    try std.testing.expectEqualStrings(expected.written(), actual.written());
}

const github_queries_for_test = [_][]const u8{
    "github zaubacorp scraper python Indian company registry MCA data CIN directors",
    "github scraper import export shipment records bill of lading buyer supplier free open source India customs data",
    "github open source Indian company data API MCA21 company master data free dataset OpenCorporates alternative",
    "github free open source tool fetch web pages behind Cloudflare JavaScript challenge for AI agents (crawl4ai, firecrawl, camoufox)",
};
const github_filter_for_test = ",\"num_results\":8,\"include_domains\":[\"github.com\"]";

fn githubSearchesForTest(comptime outcome: ?types.ToolOutcomeKind) [github_queries_for_test.len]SearchCallForTest {
    var calls: [github_queries_for_test.len]SearchCallForTest = undefined;
    inline for (github_queries_for_test, 0..) |query, index| {
        calls[index] = webSearchCallForTest(index + 1, "exa_search", query, github_filter_for_test, "", outcome);
    }
    return calls;
}

test "a group of web searches kept to one site names the site and counts the searches, and each row shows its query's own words" {
    const alloc = std.testing.allocator;
    const done = githubSearchesForTest(.completed);
    const running = githubSearchesForTest(null);
    try expectSearchRowsForTest(alloc, &done, 120,
        \\● Searched GitHub · 4 queries
        \\├ zaubacorp scraper python Indian company registry MCA data CIN directors
        \\├ scraper import export shipment records bill of lading buyer supplier free open source India customs data
        \\├ open source Indian company data API MCA21 company master data free dataset OpenCorporates alternative
        \\└ free open source tool fetch web pages behind Cloudflare JavaScript challenge for AI agents…
    );
    try expectSearchRowsForTest(alloc, &done, 80,
        \\● Searched GitHub · 4 queries
        \\├ zaubacorp scraper python Indian company registry MCA data CIN directors
        \\├ scraper import export shipment records bill of lading buyer supplier free…
        \\├ open source Indian company data API MCA21 company master data free dataset…
        \\└ free open source tool fetch web pages behind Cloudflare JavaScript challenge…
    );
    try expectSearchRowsForTest(alloc, &done, 40,
        \\● Searched GitHub · 4 queries
        \\├ zaubacorp scraper python Indian…
        \\├ scraper import export shipment…
        \\├ open source Indian company data API…
        \\└ free open source tool fetch web pages…
    );
    try expectSearchRowsForTest(alloc, &running, 120,
        \\● Searching GitHub · 4 queries
        \\├ zaubacorp scraper python Indian company registry MCA data CIN directors
        \\├ scraper import export shipment records bill of lading buyer supplier free open source India customs data
        \\├ open source Indian company data API MCA21 company master data free dataset OpenCorporates alternative
        \\└ free open source tool fetch web pages behind Cloudflare JavaScript challenge for AI agents…
    );
    const half_done = [_]SearchCallForTest{ done[0], done[1], running[2], running[3] };
    try expectSearchRowsForTest(alloc, &half_done, 40,
        \\● Searching GitHub · 4 queries
        \\├ zaubacorp scraper python Indian…
        \\├ scraper import export shipment…
        \\├ open source Indian company data API…
        \\└ free open source tool fetch web pages…
    );
}

test "a single web search names the site it was kept to, or the web, and its query's own words" {
    const alloc = std.testing.allocator;
    const Case = struct { call: SearchCallForTest, cols: u16, row: []const u8 };
    const cases = [_]Case{
        .{ .call = webSearchCallForTest(1, "exa_search", github_queries_for_test[1], github_filter_for_test, "", .completed), .cols = 120, .row = "● Searched GitHub for scraper import export shipment records bill of lading buyer supplier free open source India…" },
        .{ .call = webSearchCallForTest(1, "exa_search", github_queries_for_test[1], github_filter_for_test, "", .completed), .cols = 40, .row = "● Searched GitHub for scraper import…" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", "", "", .completed), .cols = 120, .row = "● Searched the web for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", "", "", null), .cols = 120, .row = "● Searching the web for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", ",\"include_domains\":[\"github.com\",\"gitlab.com\"]", "", .completed), .cols = 120, .row = "● Searched GitHub, GitLab for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", ",\"include_domains\":[\"git\\u0068ub.com\"]", "", .completed), .cols = 120, .row = "● Searched GitHub for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", ",\"include_domains\": [ \"github.com\" , \"\" ,\"gitlab.com\" ]", "", .completed), .cols = 120, .row = "● Searched GitHub, GitLab for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", ",\"include_domains\":[\"github.com\",7]", "", .completed), .cols = 120, .row = "● Searched the web for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", ",\"include_domains\":[\"github.com\",]", "", .completed), .cols = 120, .row = "● Searched the web for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17", ",\"include_domains\":[\"www.ziglang.org\"]", "", .completed), .cols = 120, .row = "● Searched ziglang.org for zig 0.17" },
        .{ .call = webSearchCallForTest(1, "web_search", "zig 0.17 release notes", ",\"allowed_domains\":[\"github.com\"]", " | allowed: github.com", .completed), .cols = 120, .row = "● Searched GitHub for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "web_search", "zig 0.17 release notes", ",\"blocked_domains\":[\"spam.example\"]", " | blocked: spam.example", .completed), .cols = 120, .row = "● Searched the web for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "perplexity_search", "zig 0.17 release notes", ",\"include_domains\":[\"github.com\"]", "", .completed), .cols = 120, .row = "● Searched the web for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "parallel_search", "zig 0.17 release notes", ",\"include_domains\":[\"github.com\"]", "", .completed), .cols = 120, .row = "● Searched the web for zig 0.17 release notes" },
    };
    for (cases) |case| try expectSearchRowsForTest(alloc, &.{case.call}, case.cols, case.row);
}

test "a web search with no site filter names a site its query names, and its row drops the search syntax" {
    const alloc = std.testing.allocator;
    const Case = struct { query: []const u8, row: []const u8 };
    const cases = [_]Case{
        .{ .query = "\\\"zig 0.17\\\" release notes site:ziglang.org", .row = "● Searched ziglang.org for zig 0.17 release notes" },
        .{ .query = "zig use after free OR double free AND arena", .row = "● Searched the web for zig use after free double free arena" },
        .{ .query = "zig arena allocator reset stackoverflow", .row = "● Searched Stack Overflow for zig arena allocator reset" },
        .{ .query = "GitHub zig tls client", .row = "● Searched GitHub for zig tls client" },
        .{ .query = "npm install error", .row = "● Searched the web for npm install error" },
        .{ .query = "github", .row = "● Searched GitHub for github" },
        .{ .query = "site:github.com", .row = "● Searched GitHub" },
        .{ .query = "site:www. github zig", .row = "● Searched GitHub for zig" },
    };
    inline for (cases) |case| try expectSearchRowsForTest(alloc, &.{webSearchCallForTest(1, "exa_search", case.query, "", "", .completed)}, 120, case.row);
    const cut_cases = [_]struct { query: []const u8, cols: u16, row: []const u8 }{
        .{ .query = "zig allocator for arena pools", .cols = 40, .row = "● Searched the web for zig allocator…" },
        .{ .query = "zig tls client, server and proxy setup", .cols = 40, .row = "● Searched the web for zig tls client…" },
        .{ .query = "zig agents (crawl4ai, firecrawl, camoufox)", .cols = 40, .row = "● Searched the web for zig agents…" },
        .{ .query = "zaubacorpscrapercinlookupdirectoryexport", .cols = 40, .row = "● Searched the web for zaubacorpscraper…" },
    };
    inline for (cut_cases) |case| try expectSearchRowsForTest(alloc, &.{webSearchCallForTest(1, "exa_search", case.query, "", "", .completed)}, case.cols, case.row);
    try expectSearchRowsForTest(alloc, &.{webSearchCallForTest(1, "exa_search", "zig agents (crawl4ai (python) firecrawl camoufox)", "", "", .completed)}, 55, "● Searched the web for zig agents…");
    try expectSearchRowsForTest(alloc, &.{webSearchCallForTest(1, "exa_search", "zig agents (crawl4ai (python)) firecrawl camoufox and more tools", "", "", .completed)}, 60, "● Searched the web for zig agents (crawl4ai (python))…");
}

test "a cut search row whose words open with a parenthesis or a dash keeps a word, alone or among other work" {
    const alloc = std.testing.allocator;
    const paren = "(crawl4ai (python) firecrawl camoufox playwright)";
    const dash = "- supercalifragilisticexpialidociousandsomemore words";
    try expectSearchRowsForTest(alloc, &.{webSearchCallForTest(1, "exa_search", paren, "", "", .completed)}, 45, "● Searched the web for (crawl4ai (python) fi…");
    try expectSearchRowsForTest(alloc, &.{webSearchCallForTest(1, "exa_search", dash, "", "", .completed)}, 45, "● Searched the web for - supercalifragilisti…");
    const read = SearchCallForTest{ .entry = .{ .raw_bytes = .{ .id = 1, .bytes = "● Read src/main.zig\n", .class = .tool_status } }, .detail = storyReadDetailForTest(1, "src/main.zig") };
    try expectSearchRowsForTest(alloc, &.{ read, webSearchCallForTest(2, "exa_search", paren, "", "", .completed) }, 40, "● Searched the web, read a file\n├ Read main.zig\n└ Searched (crawl4ai (python) firecrawl…");
    try expectSearchRowsForTest(alloc, &.{ read, webSearchCallForTest(2, "exa_search", dash, "", "", .completed) }, 40, "● Searched the web, read a file\n├ Read main.zig\n└ Searched - supercalifragilisticexpial…");
}

test "a site filter names each site once, and a host that is only www. names none" {
    const alloc = std.testing.allocator;
    const Case = struct { domains: []const u8, row: []const u8 };
    const cases = [_]Case{
        .{ .domains = ",\"include_domains\":[\"www.\",\"github.com\"]", .row = "● Searched GitHub for zig tls" },
        .{ .domains = ",\"include_domains\":[\"www.\",\"www.\"]", .row = "● Searched the web for zig tls" },
        .{ .domains = ",\"include_domains\":[\"github.com\",\"www.github.com\",\"GitHub.com\"]", .row = "● Searched GitHub for zig tls" },
    };
    inline for (cases) |case| try expectSearchRowsForTest(alloc, &.{webSearchCallForTest(1, "exa_search", "zig tls", case.domains, "", .completed)}, 120, case.row);
}

test "a search row names its site whenever the header it is drawn under does not" {
    const alloc = std.testing.allocator;
    const read = "● Read src/main.zig\n";
    const reads = [_]SearchCallForTest{
        .{ .entry = .{ .raw_bytes = .{ .id = 1, .bytes = read, .class = .tool_status } }, .detail = storyReadDetailForTest(1, "src/main.zig") },
        .{ .entry = .{ .raw_bytes = .{ .id = 2, .bytes = "● Read src/net.zig\n", .class = .tool_status } }, .detail = storyReadDetailForTest(2, "src/net.zig") },
    };
    const page = "https://ziglang.org/download/";
    const fetch = SearchCallForTest{ .entry = fetchEntryForTest(4, "● Fetched " ++ page ++ "\n"), .detail = fetchDetailForTest(4, page, .completed) };
    const search = webSearchCallForTest(5, "exa_search", "zig tls client", ",\"include_domains\":[\"github.com\"]", "", .completed);
    const command = SearchCallForTest{ .entry = .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran sh check.sh\n", .class = .tool_status } }, .detail = storyCommandDetail(3, "{\"action\":\"run\",\"command\":\"sh check.sh\"}", 0, null) };
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const Case = struct { calls: []const SearchCallForTest, cols: u16 };
    const cases = [_]Case{
        .{ .calls = &.{ reads[0], reads[1], command, fetch, search }, .cols = 120 },
        .{ .calls = &.{ fetch, search }, .cols = 30 },
    };
    for (cases) |case| for ([_]bool{ true, false }) |live| {
        const entries = try scratch.alloc(TranscriptEntry, case.calls.len);
        const details = try scratch.alloc(ToolDetailRecord, case.calls.len);
        for (case.calls, entries, details) |call, *entry, *detail| {
            entry.* = call.entry;
            detail.* = call.detail;
            if (live) detail.presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 };
        }
        const text = try visibleLinesForTest(scratch, try paintedGroupForTest(scratch, entries, details, case.cols), case.cols);
        errdefer std.debug.print("{d} cols:\n{s}\n", .{ case.cols, text });
        var lines = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\n"), '\n');
        const header = lines.first();
        try std.testing.expect(std.mem.find(u8, header, "GitHub") == null);
        var named = false;
        while (lines.next()) |line| if (std.mem.find(u8, line, "Searched zig") != null) {
            named = std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " "), " · GitHub");
        };
        try std.testing.expect(named);
    };
}

test "web searches kept to different sites name the web, and each row names its own site" {
    const alloc = std.testing.allocator;
    const calls = [_]SearchCallForTest{
        webSearchCallForTest(1, "exa_search", github_queries_for_test[1], github_filter_for_test, "", .completed),
        webSearchCallForTest(2, "exa_search", "mca21 company master data client", ",\"include_domains\":[\"pypi.org\"]", "", .completed),
        webSearchCallForTest(3, "exa_search", "indian company registry data", "", "", .completed),
    };
    try expectSearchRowsForTest(alloc, &calls, 120,
        \\● Searched the web · 3 queries
        \\├ scraper import export shipment records bill of lading buyer supplier free open source India customs data · GitHub
        \\├ mca21 company master data client · PyPI
        \\└ indian company registry data
    );
    try expectSearchRowsForTest(alloc, &calls, 40,
        \\● Searched the web · 3 queries
        \\├ scraper import export… · GitHub
        \\├ mca21 company master data… · PyPI
        \\└ indian company registry data
    );
}

test "a web search with no words reads by the site it kept to, and counts its site in the header" {
    const alloc = std.testing.allocator;
    const calls = [_]SearchCallForTest{
        webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", ",\"include_domains\":[\"github.com\"]", "", .completed),
        webSearchCallForTest(2, "exa_search", "", ",\"include_domains\":[\"gitlab.com\"]", "", .completed),
    };
    try expectSearchRowsForTest(alloc, &calls, 120,
        \\● Searched the web · 2 queries
        \\├ zig 0.17 release notes · GitHub
        \\└ GitLab
    );
}

test "web searches in a group with other work keep their verb, and the header counts only the searches" {
    const alloc = std.testing.allocator;
    const readme = "https://github.com/example/scraper/blob/main/README.md";
    const fetch = SearchCallForTest{ .entry = fetchEntryForTest(9, "● Fetched " ++ readme ++ "\n"), .detail = fetchDetailForTest(9, readme, .completed) };
    const first = webSearchCallForTest(1, "exa_search", github_queries_for_test[0], github_filter_for_test, "", .completed);
    const second = webSearchCallForTest(2, "exa_search", github_queries_for_test[2], github_filter_for_test, "", .completed);
    try expectSearchRowsForTest(alloc, &.{ first, second, fetch }, 120,
        \\● Searched GitHub · 2 queries, read a web page
        \\├ Searched zaubacorp scraper python Indian company registry MCA data CIN directors
        \\├ Searched open source Indian company data API MCA21 company master data free dataset OpenCorporates alternative
        \\└ Fetched README.md · github.com
    );
    try expectSearchRowsForTest(alloc, &.{ first, second, fetch }, 40,
        \\● Searched GitHub · 2 queries …
        \\├ Searched zaubacorp scraper python…
        \\├ Searched open source Indian company…
        \\└ Fetched README.md · github.com
    );
    const pypi = webSearchCallForTest(2, "exa_search", "mca21 client", ",\"include_domains\":[\"pypi.org\"]", "", .completed);
    try expectSearchRowsForTest(alloc, &.{ first, fetch }, 120,
        \\● Read a web page, searched GitHub
        \\├ Searched zaubacorp scraper python Indian company registry MCA data CIN directors
        \\└ Fetched README.md · github.com
    );
    try expectSearchRowsForTest(alloc, &.{ first, pypi, fetch }, 120,
        \\● Searched the web · 2 queries, read a web page
        \\├ Searched zaubacorp scraper python Indian company registry MCA data CIN directors · GitHub
        \\├ Searched mca21 client · PyPI
        \\└ Fetched README.md · github.com
    );
}

test "a web search the model made again shows once with its calls counted, and the header counts every search" {
    const alloc = std.testing.allocator;
    const notes = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", github_filter_for_test, "", .completed);
    var again = notes;
    again.entry.raw_bytes.id = 2;
    again.detail.entry_id = 2;
    try expectSearchRowsForTest(alloc, &.{ notes, again }, 120, "● Searched GitHub for zig 0.17 release notes · 2 calls");
    const changelog = webSearchCallForTest(3, "exa_search", "zig 0.17 changelog", github_filter_for_test, "", .completed);
    try expectSearchRowsForTest(alloc, &.{ notes, again, changelog }, 120,
        \\● Searched GitHub · 3 queries
        \\├ zig 0.17 release notes · 2 calls
        \\└ zig 0.17 changelog
    );
}

test "a web search's Ctrl+O line names its site and all of its words, which core's status cuts" {
    const alloc = std.testing.allocator;
    const Case = struct { call: SearchCallForTest, line: []const u8 };
    const cases = [_]Case{
        .{ .call = webSearchCallForTest(1, "exa_search", github_queries_for_test[3], github_filter_for_test, "", .completed), .line = "● Searched GitHub for " ++ github_queries_for_test[3]["github ".len..] },
        .{ .call = webSearchCallForTest(1, "exa_search", github_queries_for_test[3], github_filter_for_test, "", null), .line = "● Searching GitHub for " ++ github_queries_for_test[3]["github ".len..] },
        .{ .call = webSearchCallForTest(1, "web_search", "zig 0.17 release notes", ",\"allowed_domains\":[\"github.com\"]", " | allowed: github.com", .completed), .line = "● Searched GitHub for zig 0.17 release notes" },
        .{ .call = webSearchCallForTest(1, "exa_search", "zig 0.17 release notes", "", "", .completed), .line = "● Searched the web for zig 0.17 release notes" },
    };
    for (cases) |case| {
        const line = try formatExpandedChild(alloc, case.call.entry, &case.call.detail);
        defer alloc.free(line);
        try std.testing.expectEqualStrings(case.line, line);
    }
}

test "a search of a web search's saved results names them web results, and a search with a straight quote goes in curly quotes" {
    const alloc = std.testing.allocator;
    const handle = "result-a228d.txt";
    const search = ToolDetailRecord{
        .entry_id = 1,
        .tool_name = @constCast("read_tool_result"),
        .activity_kind = .read,
        .arguments_json = @constCast("{\"handle\":\"" ++ handle ++ "\",\"query\":\"\\\"url\\\":\\\"https://agentclientprotocol.com\"}"),
        .outcome = .completed,
    };
    const searched = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● Searched saved output for \"\"url\":\"https://agentclientprotocol.com\"\n", .class = .tool_status } };
    for ([_][]const u8{ "exa_search", "web_search", "web_search_preview" }) |tool| {
        const web_search = ToolDetailRecord{ .entry_id = 90, .tool_name = @constCast(tool), .activity_kind = .read, .arguments_json = @constCast("{\"query\":\"Agent Client Protocol slash commands\"}"), .outcome = .completed, .result_handle = @constCast(handle) };
        const text = try groupTextForTest(alloc, &.{searched}, &.{ web_search, search });
        defer alloc.free(text);
        errdefer std.debug.print("{s}:\n{s}\n", .{ tool, text });
        try std.testing.expectEqualStrings("● Searched web results for “\"url\":\"https://agentclientprotocol.com”", std.mem.trim(u8, text, "\n"));
    }
    const web_search = ToolDetailRecord{ .entry_id = 90, .tool_name = @constCast("exa_search"), .activity_kind = .read, .arguments_json = @constCast("{\"query\":\"Agent Client Protocol\"}"), .outcome = .completed, .result_handle = @constCast(handle) };
    var running = search;
    running.outcome = null;
    const searching = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● Searching saved output for \"\"url\":\"https://agentclientprotocol.com\"\n", .class = .tool_status } };
    const running_text = try groupTextForTest(alloc, &.{searching}, &.{ web_search, running });
    defer alloc.free(running_text);
    try std.testing.expectEqualStrings("● Searching web results for “\"url\":\"https://agentclientprotocol.com”", std.mem.trim(u8, running_text, "\n"));

    const Case = struct { entries: []const TranscriptEntry, details: []const ToolDetailRecord, row: []const u8 };
    const notes = ToolDetailRecord{ .entry_id = 91, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/notes.md\"}"), .outcome = .completed, .result_handle = @constCast("result-2222.txt") };
    const mcp = ToolDetailRecord{ .entry_id = 92, .tool_name = @constCast("mcp_linear_list_issues"), .activity_kind = .mcp, .arguments_json = @constCast("{}"), .outcome = .completed, .result_handle = @constCast("result-3333.txt") };
    const cases = [_]Case{
        .{
            .entries = &.{
                .{ .raw_bytes = .{ .id = 1, .bytes = "● Searched saved output for \"\"url\"\"\n", .class = .tool_status } },
                .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched saved output for \"docs\"\n", .class = .tool_status } },
            },
            .details = &.{
                web_search,
                .{ .entry_id = 1, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"" ++ handle ++ "\",\"query\":\"\\\"url\\\"\"}"), .outcome = .completed },
                .{ .entry_id = 2, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"" ++ handle ++ "\",\"query\":\"docs\"}"), .outcome = .completed },
            },
            .row = "● Searched web results for “\"url\"”, \"docs\"",
        },
        .{
            .entries = &.{.{ .raw_bytes = .{ .id = 1, .bytes = "● Searched /w/notes.md output for \"say \"hi\"\"\n", .class = .tool_status } }},
            .details = &.{ notes, .{ .entry_id = 1, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"result-2222.txt\",\"query\":\"say \\\"hi\\\"\"}"), .outcome = .completed } },
            .row = "● Searched notes.md output for “say \"hi\"”",
        },
        .{
            .entries = &.{.{ .raw_bytes = .{ .id = 1, .bytes = "● Searched saved output for \"\"a\"\"\n", .class = .tool_status } }},
            .details = &.{.{ .entry_id = 1, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"result-9999.txt\",\"query\":\"\\\"a\\\"\"}"), .outcome = .completed }},
            .row = "● Searched saved output for “\"a\"”",
        },
        .{
            .entries = &.{.{ .raw_bytes = .{ .id = 1, .bytes = "● Searched mcp_linear_list_issues output for \"bug\"\n", .class = .tool_status } }},
            .details = &.{ mcp, .{ .entry_id = 1, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"result-3333.txt\",\"query\":\"bug\"}"), .outcome = .completed } },
            .row = "● Searched mcp_linear_list_issues output for \"bug\"",
        },
    };
    for (cases) |case| {
        const text = try groupTextForTest(alloc, case.entries, case.details);
        defer alloc.free(text);
        errdefer std.debug.print("rows:\n{s}\n", .{text});
        try std.testing.expectEqualStrings(case.row, std.mem.trim(u8, text, "\n"));
    }
}

test "a search of a long command's saved output names the command by the short form its own row shows" {
    const alloc = std.testing.allocator;
    const command = "gh api repos/vercel-labs/fx-factory/git/trees/HEAD?recursive=1 --jq '.tree[] | \"\\(.type)\\t\\(.path)\"'";
    const replay = "fx-command-replay-5e1d-0b7a.bin";
    const arguments = try std.json.Stringify.valueAlloc(alloc, .{ .command = command }, .{});
    defer alloc.free(arguments);
    const search_arguments = "{\"handle\":\"" ++ replay ++ "\",\"query\":\"blob\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran " ++ command ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched " ++ command ++ " output for \"blob\"\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        storyCommandDetail(1, arguments, 0, null),
        .{ .entry_id = 2, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast(search_arguments), .outcome = .completed },
    };
    details[0].command_display = @constCast(command);
    details[0].command_artifact_handle = @constCast(replay);
    for ([_]?[]u8{ details[0].command_artifact_handle, null }) |handle| {
        details[0].command_artifact_handle = handle;
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("search of a command's output:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "├ Ran gh api\n") != null);
        try std.testing.expect(std.mem.find(u8, text, "└ Searched gh api output for \"blob\"") != null);
        try std.testing.expect(std.mem.find(u8, text, "fx-factory") == null);
    }
}

test "a look into saved output has its finished row's words and name from the moment its arguments arrive" {
    const alloc = std.testing.allocator;
    const streaming = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Reading result-14acc.txt\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Reading result-14acc.txt\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Reading result-14acc.txt\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        saved_page_for_test,
        savedSearchForTest(1, "npx", null),
        savedSearchForTest(2, " fx", null),
        savedSearchForTest(3, "terminal", null),
    };
    const text = try groupTextForTest(alloc, &streaming, &details);
    defer alloc.free(text);
    errdefer std.debug.print("streaming:\n{s}\n", .{text});
    try std.testing.expectEqualStrings("● Searching github.com output for \"npx\", \" fx\", \"terminal\"", std.mem.trim(u8, text, "\n"));

    const Case = struct { phrase: []const u8, arguments: []const u8, outcome: ?types.ToolOutcomeKind, row: []const u8 };
    const replay = "fx-command-replay-2f7c86d07623-28a7.bin";
    const cases = [_]Case{
        .{ .phrase = "● Reading " ++ replay ++ "\n", .arguments = "{\"handle\":\"" ++ replay ++ "\",\"query\":\"FUZZ_\"}", .outcome = null, .row = "● Searching command output for \"FUZZ_\"" },
        .{ .phrase = "● Searching command output for \"FUZZ_\"\n", .arguments = "{\"handle\":\"" ++ replay ++ "\",\"query\":\"FUZZ_\"}", .outcome = null, .row = "● Searching command output for \"FUZZ_\"" },
        .{ .phrase = "● Searched command output for \"FUZZ_\"\n", .arguments = "{\"handle\":\"" ++ replay ++ "\",\"query\":\"FUZZ_\"}", .outcome = .completed, .row = "● Searched command output for \"FUZZ_\"" },
        .{ .phrase = "● Reading T5\n", .arguments = "{\"handle\":\"T5\"}", .outcome = null, .row = "● Reopening an earlier tool call" },
        .{ .phrase = "● Opened earlier tool call T5\n", .arguments = "{\"handle\":\"T5\"}", .outcome = .completed, .row = "● Reopened an earlier tool call" },
        .{ .phrase = "● Reading result-14acc.txt\n", .arguments = "{\"handle\":\"result-14acc.txt\",\"start_byte\":4096}", .outcome = null, .row = "● Reading more output from github.com" },
    };
    for (cases) |case| {
        const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = case.phrase, .class = .tool_status } }};
        const case_details = [_]ToolDetailRecord{
            saved_page_for_test,
            .{ .entry_id = 1, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast(case.arguments), .outcome = case.outcome, .streaming = case.outcome == null },
        };
        const row = try groupTextForTest(alloc, &entries, &case_details);
        defer alloc.free(row);
        errdefer std.debug.print("{s}=> {s}\n", .{ case.phrase, row });
        try std.testing.expectEqualStrings(case.row, std.mem.trim(u8, row, "\n"));
    }
}

test "a cancelled look into saved output names what it read as its running row does" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "▪ Cancelled result-14acc.txt" ++ cancellation_follow_up, .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "▪ Cancelled https://github.com/example/project output for \"terminal\"" ++ cancellation_follow_up, .class = .tool_status } },
    };
    var streamed = savedSearchForTest(1, "npx", .cancelled);
    streamed.streaming = true;
    const details = [_]ToolDetailRecord{ saved_page_for_test, streamed, savedSearchForTest(2, "terminal", .cancelled) };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("cancelled:\n{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, "├ Cancelled github.com output for \"npx\"\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "└ Cancelled github.com output for \"terminal\"\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "▪ Cancelled github.com output for \"npx\"" ++ cancellation_follow_up) != null);
    try std.testing.expect(std.mem.find(u8, text, "▪ Cancelled github.com output for \"terminal\"" ++ cancellation_follow_up) != null);
    try std.testing.expect(std.mem.find(u8, text, "result-14acc") == null);
    try std.testing.expect(std.mem.find(u8, text, "https://") == null);

    const Case = struct { handle: []const u8, arguments: []const u8, row: []const u8 };
    const cases = [_]Case{
        .{ .handle = "result-14acc.txt", .arguments = "{\"handle\":\"result-14acc.txt\",\"start_byte\":4096}", .row = "Cancelled more output from github.com" },
        .{ .handle = "T5", .arguments = "{\"handle\":\"T5\"}", .row = "Cancelled reopening an earlier tool call" },
    };
    for (cases) |case| {
        const phrase = try std.mem.concat(alloc, u8, &.{ "▪ Cancelled ", case.handle, cancellation_follow_up });
        defer alloc.free(phrase);
        const one = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = phrase, .class = .tool_status } }};
        const one_details = [_]ToolDetailRecord{
            saved_page_for_test,
            .{ .entry_id = 1, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast(case.arguments), .outcome = .cancelled, .streaming = true },
        };
        const row = try groupTextForTest(alloc, &one, &one_details);
        defer alloc.free(row);
        errdefer std.debug.print("{s}=> {s}\n", .{ case.arguments, row });
        const header = try std.mem.concat(alloc, u8, &.{ "● ", case.row, "\n" });
        defer alloc.free(header);
        const notice = try std.mem.concat(alloc, u8, &.{ "▪ ", case.row, cancellation_follow_up });
        defer alloc.free(notice);
        try std.testing.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, row, "\n"), header));
        try std.testing.expect(std.mem.find(u8, row, notice) != null);
    }
}

fn reopenForTest(entry_id: u32, arguments: []const u8, outcome: ?types.ToolOutcomeKind, saved: ?types.OpenedRecord) ToolDetailRecord {
    return .{ .entry_id = entry_id, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast(arguments), .outcome = outcome, .opened_record = saved };
}

fn reopenEntryForTest(id: u32, status: []const u8) TranscriptEntry {
    return .{ .raw_bytes = .{ .id = id, .bytes = status, .class = .tool_status } };
}

test "reads of saved calls next to each other share one row, and each names what its saved call did" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        reopenEntryForTest(1, "● Opened earlier tool call T2270\n"),
        reopenEntryForTest(2, "● Opened earlier tool call T2271\n"),
    };
    var details = [_]ToolDetailRecord{
        reopenForTest(1, "{\"handle\":\"T2270\"}", .completed, .{ .kind = .read, .target = "src/client.rs" }),
        reopenForTest(2, "{\"handle\":\"T2271\"}", .completed, .{ .kind = .search, .target = "ws.ping" }),
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("● Re-read 2 earlier results from before compaction", std.mem.trim(u8, text, "\n"));

    var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 120, null);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings("● Reopened earlier read of client.rs (T2270)", projection.entry_actions.items[0].override.bytes);
    try std.testing.expectEqualStrings("● Reopened earlier search for \"ws.ping\" (T2271)", projection.entry_actions.items[1].override.bytes);

    for (entries, details, [_][]const u8{ "● Reopened earlier read of client.rs", "● Reopened earlier search for \"ws.ping\"" }) |entry, detail, row| {
        const one = try groupTextForTest(alloc, &[_]TranscriptEntry{entry}, &[_]ToolDetailRecord{detail});
        defer alloc.free(one);
        try std.testing.expectEqualStrings(row, std.mem.trim(u8, one, "\n"));
    }

    const running_entries = [_]TranscriptEntry{ entries[0], reopenEntryForTest(2, "● Opening earlier tool call T2271\n") };
    details[1].outcome = null;
    details[1].opened_record = null;
    const running = try groupTextForTest(alloc, &running_entries, &details);
    defer alloc.free(running);
    try std.testing.expectEqualStrings("● Re-reading 2 earlier results", std.mem.trim(u8, running, "\n"));
}

test "reads of saved calls apart keep their own rows, and a failed one keeps its own" {
    const alloc = std.testing.allocator;
    const read = [_]TranscriptEntry{reopenEntryForTest(2, "● Read notes.md\n")};
    const read_detail = ToolDetailRecord{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"notes.md\"}"), .outcome = .completed };
    const entries = [_]TranscriptEntry{
        reopenEntryForTest(1, "● Opened earlier tool call T51\n"),
        read[0],
        reopenEntryForTest(3, "● Opened earlier tool call T51\n"),
        reopenEntryForTest(4, "● Failed earlier tool call T52: read_tool_result failed for handle compacted-T52.txt: ResultHandleNotFound\n"),
        reopenEntryForTest(5, "● Opened earlier turn M3\n"),
    };
    const saved: types.OpenedRecord = .{ .kind = .read, .target = "src/client.rs" };
    const details = [_]ToolDetailRecord{
        reopenForTest(1, "{\"handle\":\"T51\"}", .completed, saved),
        read_detail,
        reopenForTest(3, "{\"handle\":\"T51\"}", .completed, saved),
        reopenForTest(4, "{\"handle\":\"T52\"}", .failed, null),
        reopenForTest(5, "{\"handle\":\"M3\"}", .completed, null),
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    const rows = std.mem.trim(u8, text, "\n");
    for ([_][]const u8{
        "├ Reopened earlier read of client.rs\n",
        "├ Read notes.md\n",
        "├ Reopened earlier read of client.rs\n",
        "├ Couldn't reopen an earlier tool call\n",
        "└ Reopened an earlier turn",
    }) |row| try std.testing.expect(std.mem.find(u8, rows, row) != null);
    try std.testing.expect(std.mem.find(u8, rows, "T5") == null);
    try std.testing.expect(std.mem.find(u8, rows, "M3") == null);
}

test "a reopened record's row names its saved call in its own row's words, and Ctrl+O adds the record's ID" {
    const alloc = std.testing.allocator;
    const Case = struct { arguments: []const u8, outcome: ?types.ToolOutcomeKind, saved: ?types.OpenedRecord = null, row: []const u8, id: []const u8 };
    const cases = [_]Case{
        .{ .arguments = "{\"handle\":\"T51\"}", .outcome = .completed, .saved = .{ .kind = .read, .target = "src/client.rs" }, .row = "Reopened earlier read of client.rs", .id = "T51" },
        .{ .arguments = "{\"handle\":\"t7\",\"query\":\"ping\"}", .outcome = .completed, .saved = .{ .kind = .search, .target = "ws.ping" }, .row = "Reopened earlier search for \"ws.ping\"", .id = "T7" },
        .{ .arguments = "{\"request\":{\"handle\":\"T9\",\"start_byte\":4097}}", .outcome = .completed, .saved = .{ .kind = .run, .target = "git log" }, .row = "Reopened earlier run of git log", .id = "T9" },
        .{ .arguments = "{\"handle\":\"T11\"}", .outcome = .completed, .saved = .{ .kind = .fetch, .target = "https://agentclientprotocol.com/protocol/v1/prompt-turn" }, .row = "Reopened earlier fetch of prompt-turn · agentclientprotocol.com", .id = "T11" },
        .{ .arguments = "{\"handle\":\"T12\"}", .outcome = .completed, .saved = .{ .kind = .edit, .target = "src/client.rs" }, .row = "Reopened earlier edit of client.rs", .id = "T12" },
        .{ .arguments = "{\"handle\":\"T13\"}", .outcome = .completed, .saved = .{ .kind = .write, .target = "src/new.rs" }, .row = "Reopened earlier write of new.rs", .id = "T13" },
        .{ .arguments = "{\"handle\":\"T14\"}", .outcome = .completed, .saved = .{ .kind = .mcp, .target = "mcp_linear_getIssue" }, .row = "Reopened earlier use of Linear to get issue", .id = "T14" },
        .{ .arguments = "{\"handle\":\"T15\"}", .outcome = .completed, .saved = .{ .kind = .mcp, .target = "mcp_team_notes_search" }, .row = "Reopened earlier use of an MCP tool", .id = "T15" },
        .{ .arguments = "{\"handle\":\"T16\"}", .outcome = .completed, .row = "Reopened an earlier tool call", .id = "T16" },
        .{ .arguments = "{\"handle\":\"T17\"}", .outcome = .completed, .saved = .{ .kind = .read, .target = "/" }, .row = "Reopened an earlier tool call", .id = "T17" },
        .{ .arguments = "{\"handle\":\"m3\"}", .outcome = .completed, .row = "Reopened an earlier turn", .id = "M3" },
        .{ .arguments = "{\"handle\":\"L2\"}", .outcome = .completed, .row = "Reopened an earlier summary", .id = "L2" },
        .{ .arguments = "{\"handle\":\"M4\"}", .outcome = .completed, .saved = .{ .kind = .read, .target = "src/client.rs" }, .row = "Reopened an earlier turn", .id = "M4" },
        .{ .arguments = "{\"handle\":\"T18\"}", .outcome = null, .row = "Reopening an earlier tool call", .id = "T18" },
        .{ .arguments = "{\"handle\":\"L3\"}", .outcome = null, .row = "Reopening an earlier summary", .id = "L3" },
        .{ .arguments = "{\"handle\":\"T19\"}", .outcome = .failed, .row = "Couldn't reopen an earlier tool call", .id = "T19" },
        .{ .arguments = "{\"handle\":\"M5\"}", .outcome = .failed, .row = "Couldn't reopen an earlier turn", .id = "M5" },
    };
    for (cases) |case| {
        const entries = [_]TranscriptEntry{reopenEntryForTest(1, if (case.outcome == .failed) "● Failed earlier tool call X: not found\n" else "● Opened earlier tool call X\n")};
        const details = [_]ToolDetailRecord{reopenForTest(1, case.arguments, case.outcome, case.saved)};
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        const row = try std.mem.concat(alloc, u8, &.{ "● ", case.row });
        defer alloc.free(row);
        try std.testing.expectEqualStrings(row, std.mem.trim(u8, text, "\n"));
        var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 120, null);
        defer projection.deinit(alloc);
        const full = try std.mem.concat(alloc, u8, &.{ case.row, " (", case.id, ")" });
        defer alloc.free(full);
        try std.testing.expect(std.mem.endsWith(u8, projection.entry_actions.items[0].override.bytes, full));
    }
}

test "a reopened run names its command by the short form the command's own row shows" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "git log --oneline",
        "cd /repo && zig build test 2>&1 | tail -20",
        "cat > notes.md <<'EOF'\nThe model's notes\nEOF\nwc -l notes.md",
    }) |command| {
        const arguments = try std.json.Stringify.valueAlloc(alloc, .{ .action = "run", .command = command }, .{});
        defer alloc.free(arguments);
        const display = try alloc.dupe(u8, command);
        defer alloc.free(display);
        std.mem.replaceScalar(u8, display, '\n', ' ');
        const status = try std.mem.concat(alloc, u8, &.{ "● Ran ", display, "\n" });
        defer alloc.free(status);
        var live_details = [_]ToolDetailRecord{storyCommandDetail(1, arguments, 0, null)};
        live_details[0].command_display = display;
        const live = try groupTextForTest(alloc, &[_]TranscriptEntry{reopenEntryForTest(1, status)}, &live_details);
        defer alloc.free(live);
        const live_row = withoutSuffix(std.mem.trim(u8, live, "\n"), " ✓") orelse return error.TestExpectedExitMark;
        const short = withoutPrefix(live_row, "● Ran ") orelse return error.TestExpectedRanRow;

        const details = [_]ToolDetailRecord{reopenForTest(1, "{\"handle\":\"T3\"}", .completed, .{ .kind = .run, .target = command })};
        const text = try groupTextForTest(alloc, &[_]TranscriptEntry{reopenEntryForTest(1, "● Opened earlier tool call T3\n")}, &details);
        defer alloc.free(text);
        const row = try std.mem.concat(alloc, u8, &.{ "● Reopened earlier run of ", short });
        defer alloc.free(row);
        try std.testing.expectEqualStrings(row, std.mem.trim(u8, text, "\n"));
    }
}

test "a reopened record's saved call reaches its row terminal-safe" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{reopenEntryForTest(1, "● Opened earlier tool call T1\n")};
    for ([_]types.OpenedRecord{
        .{ .kind = .read, .target = "src/\x1b[31mred\x07.rs" },
        .{ .kind = .search, .target = "\x1b]8;;x\x1b\\\"quoted\" ping\r\n" },
        .{ .kind = .run, .target = "printf '\x1b[2J'; ls" },
        .{ .kind = .mcp, .target = "mcp_\x1b[0m_x" },
    }) |saved| {
        const details = [_]ToolDetailRecord{reopenForTest(1, "{\"handle\":\"T1\"}", .completed, saved)};
        const painted = try paintedGroupForTest(alloc, &entries, &details, 120);
        defer alloc.free(painted);
        var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 120, null);
        defer projection.deinit(alloc);
        for ([_][]const u8{ painted, projection.entry_actions.items[0].override.bytes }) |shown| {
            try std.testing.expect(std.mem.find(u8, shown, "Reopened earlier ") != null);
            for ([_][]const u8{ "\x1b[31m", "\x07", "\x1b]8", "\x1b\\", "\x1b[2J", "\x1b[0m_", "\r" }) |sequence| {
                try std.testing.expect(std.mem.find(u8, shown, sequence) == null);
            }
        }
    }
}

const escaped_mcp_tools_for_test = [_]struct { alias: []const u8, words: []const u8 }{
    .{ .alias = "mcp_s_\x1b[31mboom", .words = "S to \\x1b[31mboom" },
    .{ .alias = "mcp_s_\x1b]8;;https://evil.example\x07click\x1b]8;;\x07", .words = "S to \\x1b]8;;https://evil.example\\x07click\\x1b]8;;\\x07" },
    .{ .alias = "mcp_s_\xc2\x9b31mboom", .words = "S to \\u{009b}31mboom" },
};

fn expectNoRawMcpEscapesForTest(shown: []const u8) !void {
    errdefer std.debug.print("shown: {f}\n", .{text_utils.terminalSafe(shown)});
    for ([_][]const u8{ "\x1b[31m", "\x1b]8;;https", "\x07", "\xc2\x9b" }) |sequence| {
        try std.testing.expect(std.mem.find(u8, shown, sequence) == null);
    }
}

test "a reopened MCP record names its tool terminal-safe in its row and in Ctrl+O" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{reopenEntryForTest(1, "● Opened earlier tool call T1\n")};
    for (escaped_mcp_tools_for_test) |tool| {
        const details = [_]ToolDetailRecord{reopenForTest(1, "{\"handle\":\"T1\"}", .completed, .{ .kind = .mcp, .target = tool.alias })};
        const words = try std.mem.concat(alloc, u8, &.{ "Reopened earlier use of ", tool.words });
        defer alloc.free(words);
        const painted = try paintedGroupForTest(alloc, &entries, &details, 120);
        defer alloc.free(painted);
        var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 120, null);
        defer projection.deinit(alloc);
        for ([_][]const u8{ painted, projection.entry_actions.items[0].override.bytes }) |shown| {
            try expectNoRawMcpEscapesForTest(shown);
            try std.testing.expect(std.mem.find(u8, shown, words) != null);
        }
    }
}

test "a reopened provider web search reads as a search for its query" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const head = "T3 exa_search: zig 0.17\nCall ID: seed-exa\n\nArguments:\n{\"query\":\"zig 0.17\"}\n\nResult:\n";
    const saved = try read_tool_result_presentation.openedRecord(arena_state.allocator(), head);
    const entries = [_]TranscriptEntry{reopenEntryForTest(1, "● Opened earlier tool call T3\n")};
    const details = [_]ToolDetailRecord{reopenForTest(1, "{\"handle\":\"T3\"}", .completed, saved)};
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("● Reopened earlier search for \"zig 0.17\"", std.mem.trim(u8, text, "\n"));
}

test "an MCP row names a tool terminal-safe whatever its name holds, run or not" {
    const alloc = std.testing.allocator;
    for (escaped_mcp_tools_for_test) |tool| {
        const Case = struct { label: []const u8, outcome: types.ToolOutcomeKind, before: []const u8, after: []const u8 };
        for ([_]Case{
            .{ .label = "Ran MCP ", .outcome = .completed, .before = "● Used ", .after = "" },
            .{ .label = "Failed ", .outcome = .failed, .before = "● Couldn't use ", .after = "" },
            .{ .label = "Denied ", .outcome = .denied, .before = "● Didn't use ", .after = " · denied" },
        }) |case| {
            const phrase = try std.mem.concat(alloc, u8, &.{ "● ", case.label, tool.alias, "\n" });
            defer alloc.free(phrase);
            const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = phrase, .class = .tool_status } }};
            const details = [_]ToolDetailRecord{.{ .entry_id = 1, .tool_name = @constCast(tool.alias), .activity_kind = .mcp, .outcome = case.outcome }};
            const text = try groupTextForTest(alloc, &entries, &details);
            defer alloc.free(text);
            const row = try std.mem.concat(alloc, u8, &.{ case.before, tool.words, case.after });
            defer alloc.free(row);
            try expectNoRawMcpEscapesForTest(text);
            if (std.mem.find(u8, tool.alias, "\x1b") == null) try std.testing.expectEqualStrings(row, std.mem.trim(u8, text, "\n"));
        }
    }
}

test "a reopened record's row fits a narrow terminal, with wide and combining characters" {
    const alloc = std.testing.allocator;
    const fold_entries = [_]TranscriptEntry{
        reopenEntryForTest(1, "● Opened earlier tool call T2270\n"),
        reopenEntryForTest(2, "● Opened earlier tool call T2271\n"),
    };
    const fold_details = [_]ToolDetailRecord{
        reopenForTest(1, "{\"handle\":\"T2270\"}", .completed, .{ .kind = .read, .target = "src/日本語ファイル.rs" }),
        reopenForTest(2, "{\"handle\":\"T2271\"}", .completed, .{ .kind = .search, .target = "cafe\u{301} ws.ping" }),
    };
    const fold_row = "● Re-read 2 earlier results from before compaction";
    for ([_]u16{ 120, 40, 24 }) |cols| {
        for ([_]struct { entries: []const TranscriptEntry, details: []const ToolDetailRecord, row: []const u8 }{
            .{ .entries = &fold_entries, .details = &fold_details, .row = fold_row },
            .{ .entries = fold_entries[0..1], .details = fold_details[0..1], .row = "● Reopened earlier read of 日本語ファイル.rs" },
            .{ .entries = fold_entries[1..], .details = fold_details[1..], .row = "● Reopened earlier search for \"cafe\u{301} ws.ping\"" },
        }) |case| {
            const painted = try paintedGroupForTest(alloc, case.entries, case.details, cols);
            defer alloc.free(painted);
            const lines = try visibleLinesForTest(alloc, painted, cols);
            defer alloc.free(lines);
            const shown = firstLineForTest(lines);
            try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
            if (display_width.visibleWidthIgnoringAnsi(case.row) <= cols) {
                try std.testing.expectEqualStrings(case.row, shown);
            } else {
                const kept = withoutSuffix(shown, "…") orelse return error.TestExpectedEllipsis;
                try std.testing.expect(std.mem.startsWith(u8, case.row, std.mem.trimEnd(u8, kept, " ")));
            }
        }
    }
}

const fetch_host_separator = " · ";

fn phraseVerb(phrase: []const u8) ?[]const u8 {
    const space = findByte(phrase, ' ') orelse return null;
    if (space == 0 or space + 1 == phrase.len) return null;
    for (phrase[0..space]) |byte| if (!std.ascii.isAlphabetic(byte)) return null;
    return phrase[0..space];
}

fn fetchedUrl(scratch: std.mem.Allocator, entry: TranscriptEntry, record: *const ToolDetailRecord) !?[]const u8 {
    if (!std.mem.eql(u8, record.tool_name, "web_fetch")) return null;
    if (storyArgString(scratch, record, "url")) |url| return std.mem.trim(u8, url, " \t\r\n");
    const status = try entryStatus(scratch, entry) orelse return null;
    const phrase = if (splitFailedPhrase(status, record)) |split| split.row else status;
    const verb = phraseVerb(phrase) orelse return null;
    const after_verb = phrase[verb.len + 1 ..];
    return after_verb[0 .. findByte(after_verb, ' ') orelse after_verb.len];
}

fn fetchPageName(parts: UrlParts) []const u8 {
    return pathFileName(parts.path) orelse parts.host;
}

fn pathLastTwoParts(path: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const last_slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return null;
    const parent_slash = std.mem.findScalarLast(u8, trimmed[0..last_slash], '/') orelse return null;
    return trimmed[parent_slash + 1 ..];
}

fn fetchPageNames(scratch: std.mem.Allocator, urls: []const []const u8) ![]const []const u8 {
    const names = try scratch.alloc([]const u8, urls.len);
    for (urls, names) |url, *name| {
        name.* = if (urlParts(url)) |parts| fetchPageName(parts) else try text_utils.redactUrlWithNoHost(scratch, url);
    }
    const shown = try scratch.dupe([]const u8, names);
    for (urls, names, shown, 0..) |url, name, *show, index| {
        const clashes = for (names, 0..) |other, other_index| {
            if (other_index != index and std.mem.eql(u8, other, name)) break true;
        } else false;
        if (!clashes) continue;
        const parts = urlParts(url) orelse continue;
        show.* = pathLastTwoParts(parts.path) orelse name;
    }
    return shown;
}

fn fetchTargetText(scratch: std.mem.Allocator, url: []const u8) ![]const u8 {
    const parts = urlParts(url) orelse return terminalSafeText(scratch, try text_utils.redactUrlWithNoHost(scratch, url));
    const host = try terminalSafeText(scratch, parts.host);
    const page = fetchPageName(parts);
    if (std.mem.eql(u8, page, parts.host)) return host;
    return try std.mem.concat(scratch, u8, &.{ try terminalSafeText(scratch, page), fetch_host_separator, host });
}

fn fetchKeyHost(key: []const u8) []const u8 {
    return key[0 .. findByte(key, 0) orelse key.len];
}

fn fetchIdentity(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    const record = detail orelse return identity;
    if (storyCallFailed(detail)) return identity;
    if (record.outcome) |outcome| if (outcome != .completed) return identity;
    const url = try fetchedUrl(scratch, entry, record) orelse return identity;
    const parts = urlParts(url) orelse return identity;
    return .{ .kind = .fetch, .key = try std.mem.concat(scratch, u8, &.{ parts.host, "\x00", url }) };
}

fn fetchRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    const url = try fetchedUrl(scratch, row.entry, record) orelse return null;
    const verb = phraseVerb(phrase) orelse return null;
    return try std.mem.concat(scratch, u8, &.{ verb, " ", try fetchTargetText(scratch, url) });
}

fn liveFetchStatusForTest(comptime url: []const u8) []const u8 {
    return "● Fetched\x1b[0m \x1b[38;5;245m" ++ url ++ "\x1b[0m \x1b[38;5;245m| " ++ url ++ " | 48213 bytes | HTTP 200 | 412ms | fetched | artifact stored\x1b[0m\n";
}

fn fetchDetailForTest(entry_id: u32, comptime url: []const u8, outcome: ?types.ToolOutcomeKind) ToolDetailRecord {
    return .{ .entry_id = entry_id, .tool_name = @constCast("web_fetch"), .activity_kind = .read, .arguments_json = @constCast("{\"url\":\"" ++ url ++ "\"}"), .outcome = outcome };
}

fn fetchEntryForTest(id: u32, status: []const u8) TranscriptEntry {
    return .{ .raw_bytes = .{ .id = id, .bytes = status, .class = .tool_status } };
}

test "a fetch row names the page and its host, the same live and after a resume, in every state" {
    const alloc = std.testing.allocator;
    const url = "https://agentclientprotocol.com/protocol/v1/prompt-turn";
    const turn_ended = TranscriptEntry{ .raw_bytes = .{ .id = 99, .bytes = "  2s", .class = .turn_summary } };
    var streaming = fetchDetailForTest(1, url, null);
    streaming.arguments_json = null;
    streaming.streaming = true;
    var unstarted = fetchDetailForTest(1, url, .failed);
    unstarted.arguments_json = null;
    const failed_status = "● Failed " ++ url ++ ": web_fetch target returned HTTP 404\n";
    const Case = struct { entries: []const TranscriptEntry, detail: ToolDetailRecord, row: []const u8 };
    const cases = [_]Case{
        .{ .entries = &.{fetchEntryForTest(1, liveFetchStatusForTest(url))}, .detail = fetchDetailForTest(1, url, .completed), .row = "● Fetched prompt-turn · agentclientprotocol.com" },
        .{ .entries = &.{fetchEntryForTest(1, "● Fetched " ++ url ++ "\n")}, .detail = fetchDetailForTest(1, url, .completed), .row = "● Fetched prompt-turn · agentclientprotocol.com" },
        .{ .entries = &.{fetchEntryForTest(1, "● Fetching " ++ url ++ "\n")}, .detail = fetchDetailForTest(1, url, null), .row = "● Fetching prompt-turn · agentclientprotocol.com" },
        .{ .entries = &.{fetchEntryForTest(1, "● Fetching " ++ url ++ "\n")}, .detail = streaming, .row = "● Fetching prompt-turn · agentclientprotocol.com" },
        .{ .entries = &.{fetchEntryForTest(1, failed_status)}, .detail = fetchDetailForTest(1, url, .failed), .row = "● Couldn't fetch prompt-turn · agentclientprotocol.com" },
        .{ .entries = &.{ fetchEntryForTest(1, failed_status), turn_ended }, .detail = fetchDetailForTest(1, url, .failed), .row = "● Couldn't fetch prompt-turn · agentclientprotocol.com · web_fetch target returned HTTP 404" },
        .{ .entries = &.{fetchEntryForTest(1, "● Failed " ++ url ++ "\n")}, .detail = unstarted, .row = "● Couldn't fetch prompt-turn · agentclientprotocol.com" },
        .{ .entries = &.{fetchEntryForTest(1, "● Denied " ++ url ++ "\n")}, .detail = fetchDetailForTest(1, url, .denied), .row = "● Denied prompt-turn · agentclientprotocol.com" },
    };
    for (cases) |case| {
        const text = try groupTextForTest(alloc, case.entries, &.{case.detail});
        defer alloc.free(text);
        errdefer std.debug.print("{s} =>\n{s}\n", .{ case.entries[0].raw_bytes.bytes, text });
        try std.testing.expectEqualStrings(case.row, firstLineForTest(text));
    }

    const cancelled = try groupTextForTest(alloc, &.{fetchEntryForTest(1, "▪ Cancelled " ++ url ++ cancellation_follow_up ++ "\n")}, &.{fetchDetailForTest(1, url, .cancelled)});
    defer alloc.free(cancelled);
    errdefer std.debug.print("cancelled:\n{s}\n", .{cancelled});
    try std.testing.expectEqualStrings("● Cancelled prompt-turn · agentclientprotocol.com", firstLineForTest(cancelled));
    try std.testing.expect(std.mem.find(u8, cancelled, "▪ Cancelled prompt-turn · agentclientprotocol.com" ++ cancellation_follow_up) != null);
    try std.testing.expect(std.mem.find(u8, cancelled, "https://") == null);
}

test "a fetch row names the last part of the URL's path, or the host for a URL with no path, terminal-safe" {
    const alloc = std.testing.allocator;
    const Case = struct { url: []const u8, row: []const u8 };
    const cases = [_]Case{
        .{ .url = "https://agentclientprotocol.com", .row = "● Fetched agentclientprotocol.com" },
        .{ .url = "https://agentclientprotocol.com/?tab=1#top", .row = "● Fetched agentclientprotocol.com" },
        .{ .url = "https://agentclientprotocol.com/protocol/v1/prompt-turn/?tab=1#top", .row = "● Fetched prompt-turn · agentclientprotocol.com" },
        .{ .url = "https://agentclientprotocol.com:8443/docs#intro", .row = "● Fetched docs · agentclientprotocol.com:8443" },
        .{ .url = "https://user:secret@agentclientprotocol.com/docs", .row = "● Fetched docs · agentclientprotocol.com" },
        .{ .url = " https://agentclientprotocol.com/docs\n", .row = "● Fetched docs · agentclientprotocol.com" },
        .{ .url = "https://agentclientprotocol.com/a\x1b[31mred", .row = "● Fetched a\\x1b[31mred · agentclientprotocol.com" },
        .{ .url = "https://bücher.example/katalog", .row = "● Fetched katalog · bücher.example" },
        .{ .url = "agentclientprotocol.com/docs", .row = "● Fetched agentclientprotocol.com/docs" },
    };
    for (cases) |case| {
        const arguments = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(case.url, .{})});
        defer alloc.free(arguments);
        const status = try std.mem.concat(alloc, u8, &.{ "● Fetched ", std.mem.trim(u8, case.url, " \n"), "\n" });
        defer alloc.free(status);
        const detail = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("web_fetch"), .activity_kind = .read, .arguments_json = arguments, .outcome = .completed };
        const text = try groupTextForTest(alloc, &.{fetchEntryForTest(1, status)}, &.{detail});
        defer alloc.free(text);
        errdefer std.debug.print("{s} =>\n{s}\n", .{ case.url, text });
        try std.testing.expectEqualStrings(case.row, firstLineForTest(text));
    }
}

test "a fetch row never shows a user name or password, with or without the call's arguments" {
    const alloc = std.testing.allocator;
    const Case = struct { url: []const u8, row: []const u8 };
    const cases = [_]Case{
        .{ .url = "https://user:secret@/docs", .row = "● Couldn't fetch https://[redacted]@/docs" },
        .{ .url = "user:secret@agentclientprotocol.com/docs", .row = "● Couldn't fetch [redacted]@agentclientprotocol.com/docs" },
        .{ .url = "https://user:pa/ss@127.0.0.1/x", .row = "● Couldn't fetch https://[redacted]@127.0.0.1/x" },
        .{ .url = "https://user:pass?x@host/", .row = "● Couldn't fetch https://[redacted]@host/" },
        .{ .url = "https://user:pa#ss@host/", .row = "● Couldn't fetch https://[redacted]@host/" },
        .{ .url = "https://user:p@ss@127.0.0.1/x", .row = "● Couldn't fetch x · 127.0.0.1" },
        .{ .url = "https://user:secret@agentclientprotocol.com/docs?token=abc", .row = "● Couldn't fetch docs · agentclientprotocol.com" },
        .{ .url = "ftp://user:secret@agentclientprotocol.com/x", .row = "● Couldn't fetch ftp://[redacted]@agentclientprotocol.com/x" },
        .{ .url = "https://evil.test\\@example.com/spoof", .row = "● Couldn't fetch https://[redacted]@example.com/spoof" },
        .{ .url = "https://agentclientprotocol.com:abc/x", .row = "● Couldn't fetch https://agentclientprotocol.com:[redacted]/x" },
        .{ .url = "https://agent\x00client.com/x", .row = "● Couldn't fetch https://agent\\x00client.com/x" },
        .{ .url = "file://srv/share/x", .row = "● Couldn't fetch file://srv/share/x" },
        .{ .url = "javascript://agentclientprotocol.com/%0aalert(1)", .row = "● Couldn't fetch javascript://agentclientprotocol.com/%0aalert(1)" },
    };
    const credentials = [_][]const u8{ "secret", "user:", "pa/ss", "p@ss", "pass", "pa#ss" };
    for (cases) |case| {
        const arguments = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(case.url, .{})});
        defer alloc.free(arguments);
        const status = try alloc.print("● Failed {f}: web_fetch refuses credential-bearing URLs\n", .{text_utils.terminalSafe(case.url)});
        defer alloc.free(status);
        for ([_]?[]u8{ arguments, null }) |arguments_json| {
            const detail = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("web_fetch"), .activity_kind = .read, .arguments_json = arguments_json, .outcome = .failed };
            const text = try groupTextForTest(alloc, &.{fetchEntryForTest(1, status)}, &.{detail});
            defer alloc.free(text);
            errdefer std.debug.print("{s} =>\n{s}\n", .{ case.url, text });
            try std.testing.expectEqualStrings(case.row, firstLineForTest(text));
            for (credentials) |credential| try std.testing.expect(std.mem.find(u8, text, credential) == null);
        }
    }

    const cancelled = try groupTextForTest(alloc, &.{fetchEntryForTest(1, "▪ Cancelled https://user:secret@/docs" ++ cancellation_follow_up ++ "\n")}, &.{fetchDetailForTest(1, "https://user:secret@/docs", .cancelled)});
    defer alloc.free(cancelled);
    errdefer std.debug.print("cancelled:\n{s}\n", .{cancelled});
    try std.testing.expectEqualStrings("● Cancelled https://[redacted]@/docs", firstLineForTest(cancelled));
    try std.testing.expect(std.mem.find(u8, cancelled, "▪ Cancelled https://[redacted]@/docs" ++ cancellation_follow_up) != null);
    try std.testing.expect(std.mem.find(u8, cancelled, "secret") == null);
}

test "fetches from one host share a row that names each page once, and another host keeps its own" {
    const alloc = std.testing.allocator;
    const site = "https://agentclientprotocol.com/protocol/v1/";
    const prompt_turn = site ++ "prompt-turn";
    const slash = site ++ "slash-commands";
    const prompt_turn_v2 = "https://agentclientprotocol.com/protocol/v2/prompt-turn";
    const other = "https://docs.example.dev/guide/install";
    const Case = struct { entries: []const TranscriptEntry, details: []const ToolDetailRecord, rows: []const u8 };
    var streaming = fetchDetailForTest(2, slash, null);
    streaming.arguments_json = null;
    streaming.streaming = true;
    const cases = [_]Case{
        .{
            .entries = &.{ fetchEntryForTest(1, liveFetchStatusForTest(prompt_turn)), fetchEntryForTest(2, liveFetchStatusForTest(slash)) },
            .details = &.{ fetchDetailForTest(1, prompt_turn, .completed), fetchDetailForTest(2, slash, .completed) },
            .rows = "● Fetched prompt-turn, slash-commands · agentclientprotocol.com",
        },
        .{
            .entries = &.{ fetchEntryForTest(1, liveFetchStatusForTest(prompt_turn)), fetchEntryForTest(2, liveFetchStatusForTest(other)), fetchEntryForTest(3, liveFetchStatusForTest(slash)), fetchEntryForTest(4, liveFetchStatusForTest(prompt_turn)) },
            .details = &.{ fetchDetailForTest(1, prompt_turn, .completed), fetchDetailForTest(2, other, .completed), fetchDetailForTest(3, slash, .completed), fetchDetailForTest(4, prompt_turn, .completed) },
            .rows = "● Read web pages\n├ Fetched slash-commands, prompt-turn · agentclientprotocol.com\n└ Fetched install · docs.example.dev",
        },
        .{
            .entries = &.{ fetchEntryForTest(1, liveFetchStatusForTest(prompt_turn)), fetchEntryForTest(2, liveFetchStatusForTest(prompt_turn_v2)), fetchEntryForTest(3, liveFetchStatusForTest(slash)) },
            .details = &.{ fetchDetailForTest(1, prompt_turn, .completed), fetchDetailForTest(2, prompt_turn_v2, .completed), fetchDetailForTest(3, slash, .completed) },
            .rows = "● Fetched v1/prompt-turn, v2/prompt-turn, slash-commands · agentclientprotocol.com",
        },
        .{
            .entries = &.{ fetchEntryForTest(1, liveFetchStatusForTest(prompt_turn)), fetchEntryForTest(2, "● Fetched " ++ prompt_turn ++ "\n") },
            .details = &.{ fetchDetailForTest(1, prompt_turn, .completed), fetchDetailForTest(2, prompt_turn, .completed) },
            .rows = "● Fetched prompt-turn · agentclientprotocol.com · 2 calls",
        },
        .{
            .entries = &.{ fetchEntryForTest(1, liveFetchStatusForTest(prompt_turn)), fetchEntryForTest(2, "● Fetching " ++ slash ++ "\n") },
            .details = &.{ fetchDetailForTest(1, prompt_turn, .completed), fetchDetailForTest(2, slash, null) },
            .rows = "● Fetching prompt-turn, slash-commands · agentclientprotocol.com",
        },
        .{
            .entries = &.{ fetchEntryForTest(1, liveFetchStatusForTest(prompt_turn)), fetchEntryForTest(2, "● Fetching " ++ slash ++ "\n") },
            .details = &.{ fetchDetailForTest(1, prompt_turn, .completed), streaming },
            .rows = "● Fetching prompt-turn, slash-commands · agentclientprotocol.com",
        },
    };
    for (cases) |case| {
        const text = try groupTextForTest(alloc, case.entries, case.details);
        defer alloc.free(text);
        errdefer std.debug.print("rows:\n{s}\n", .{text});
        try std.testing.expectEqualStrings(case.rows, std.mem.trim(u8, text, "\n"));
    }
}

test "a narrow row of fetched pages leaves out the oldest pages first, and one too narrow for a page clips at its end" {
    const alloc = std.testing.allocator;
    const site = "https://agentclientprotocol.com/protocol/v1/";
    const pages = [_][]const u8{ "overview", "initialization", "prompt-turn", "slash-commands" };
    var entries: [pages.len]TranscriptEntry = undefined;
    var details: [pages.len]ToolDetailRecord = undefined;
    var status_bufs: [pages.len][128]u8 = undefined;
    var json_bufs: [pages.len][128]u8 = undefined;
    for (pages, 0..) |page, index| {
        const id: u32 = @intCast(index + 1);
        entries[index] = fetchEntryForTest(id, try std.mem.print(&status_bufs[index], "● Fetched {s}{s}\n", .{ site, page }));
        details[index] = .{ .entry_id = id, .tool_name = @constCast("web_fetch"), .activity_kind = .read, .arguments_json = try std.mem.print(&json_bufs[index], "{{\"url\":\"{s}{s}\"}}", .{ site, page }), .outcome = .completed };
    }
    const Case = struct { cols: u16, row: []const u8 };
    const cases = [_]Case{
        .{ .cols = 120, .row = "● Fetched overview, initialization, prompt-turn, slash-commands · agentclientprotocol.com" },
        .{ .cols = 72, .row = "● Fetched +2, prompt-turn, slash-commands · agentclientprotocol.com" },
        .{ .cols = 60, .row = "● Fetched +3, slash-commands · agentclientprotocol.com" },
    };
    for (cases) |case| {
        const painted = try paintedGroupForTest(alloc, &entries, &details, case.cols);
        defer alloc.free(painted);
        const text = try visibleLinesForTest(alloc, painted, case.cols);
        defer alloc.free(text);
        errdefer std.debug.print("cols {d}:\n{s}\n", .{ case.cols, text });
        try std.testing.expectEqualStrings(case.row, std.mem.trim(u8, text, "\n"));
    }

    const lone = try paintedGroupForTest(alloc, entries[2..3], details[2..3], 30);
    defer alloc.free(lone);
    const lone_text = try visibleLinesForTest(alloc, lone, 30);
    defer alloc.free(lone_text);
    errdefer std.debug.print("lone:\n{s}\n", .{lone_text});
    try std.testing.expectEqualStrings("● Fetched prompt-turn · agent…", std.mem.trim(u8, lone_text, "\n"));
}

fn readRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow, merged: bool) !?[]const u8 {
    const record = row.detail orelse return null;
    if (!std.mem.eql(u8, record.tool_name, "read_file")) return null;
    const path = storyArgString(scratch, record, "path") orelse return try pendingPathPhrase(scratch, phrase, record);
    const shown = try terminalSafeText(scratch, path);
    const named = phrasePath(phrase, path, shown) orelse return null;
    if (std.Io.Dir.path.basename(named.path).len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(scratch);
    try out.writer.writeAll(named.label);
    try writeFileName(&out.writer, named.path, .{ .resolved = readLink(row, row.identity.key) });
    if (!merged) {
        const start = storyArgInt(scratch, record, "start_line") orelse 0;
        const count = storyArgInt(scratch, record, "line_count") orelse 0;
        if (start > 1 or count > 0) {
            const first = if ((start > 0 and count > 0) or start > 1) start else 1;
            try out.writer.print(" L{d}", .{first});
            if (count > 0) try out.writer.print("-{d}", .{first +| (count - 1)}) else try out.writer.writeByte('+');
        }
    }
    return out.written();
}

fn editRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow) !?[]const u8 {
    const change = try fileChangeOf(scratch, row.detail) orelse return null;
    const record = row.detail.?;
    const path = jsonArgString(scratch, change.arguments, "path") orelse
        statusFilePath(record, phrase) orelse
        return try pendingPathPhrase(scratch, phrase, record);
    const shown = try terminalSafeText(scratch, path);
    const named = if (diffStatsSuffixStart(phrase)) |at| phrase[0..at] else phrase;
    const merged = row.identity.kind == .edit and row.count > 1;
    const target: PhrasePath = if (phrasePath(named, path, shown)) |found|
        found
    else if (merged)
        if (findByte(named, ' ')) |space| .{ .label = named[0 .. space + 1], .path = path } else return null
    else
        return null;
    const totals = if (merged) row.diff else diffTotalsOfPhrase(phrase);
    var out: std.Io.Writer.Allocating = .init(scratch);
    try out.writer.writeAll(target.label);
    try writeFileName(&out.writer, target.path, .{ .resolved = row.resolved_path });
    if (totals.added > 0) try out.writer.print(" +{d}", .{totals.added});
    if (totals.removed > 0) try out.writer.print("{s}-{d}", .{ if (totals.added > 0) "/" else " ", totals.removed });
    return out.written();
}

const PhrasePath = struct { label: []const u8, path: []const u8 };

fn phrasePath(phrase: []const u8, path: []const u8, shown: []const u8) ?PhrasePath {
    if (shown.len > 0 and phrase.len > shown.len and std.mem.endsWith(u8, phrase, shown) and phrase[phrase.len - shown.len - 1] == ' ')
        return .{ .label = phrase[0 .. phrase.len - shown.len], .path = path };
    const start = (std.mem.find(u8, phrase, " /") orelse return null) + 1;
    if (std.Io.Dir.path.basename(phrase[start..]).len == 0) return null;
    return .{ .label = phrase[0..start], .path = phrase[start..] };
}

fn pendingPathPhrase(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord) !?[]const u8 {
    if (record.outcome != null or storyHasArgs(record)) return null;
    const space = findByte(phrase, ' ') orelse return null;
    const path = phrase[space + 1 ..];
    if (findByte(path, '/') == null or std.Io.Dir.path.basename(path).len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(scratch);
    try out.writer.writeAll(phrase[0 .. space + 1]);
    try writeFileName(&out.writer, path, .{});
    return out.written();
}

const runnable_extensions = [_][]const u8{
    ".app",     ".command", ".tool",   ".terminal", ".workflow",    ".action",
    ".pkg",     ".mpkg",    ".scpt",   ".scptd",    ".applescript", ".jar",
    ".fileloc", ".inetloc", ".webloc", ".prefpane", ".saver",       ".kext",
};

fn linkOpensSafely(name: []const u8) bool {
    const extension = std.Io.Dir.path.extension(name);
    if (extension.len == 0) return false;
    for (runnable_extensions) |runnable| if (std.ascii.eqlIgnoreCase(extension, runnable)) return false;
    return true;
}

const FileLink = struct {
    resolved: ?[]const u8 = null,
};

fn fileLinkTarget(link: FileLink) ?[]const u8 {
    const target = link.resolved orelse return null;
    if (!std.Io.Dir.path.isAbsolute(target)) return null;
    if (std.mem.find(u8, target, "…") != null or findByte(target, '\\') != null) return null;
    return target;
}

fn writeFileName(writer: *std.Io.Writer, path: []const u8, link: FileLink) !void {
    const base = std.Io.Dir.path.basename(path);
    const name = if (base.len == 0) path else base;
    const target = if (base.len > 0 and linkOpensSafely(base)) fileLinkTarget(link) else null;
    const opens = if (target) |absolute| linkOpensSafely(std.Io.Dir.path.basename(absolute)) else false;
    if (opens) {
        try writer.writeAll("\x1b]8;;file://");
        try writeFileUrlPath(writer, target.?);
        try writer.writeAll("\x1b\\");
    }
    try writeTerminalSafe(writer, name);
    if (opens) try writer.writeAll(link_close);
}

test "a file name links only to the file core resolved, when that file opens safely" {
    var out_buf: [512]u8 = undefined;
    const Case = struct { path: []const u8, link: FileLink = .{}, want: []const u8 };
    const cases = [_]Case{
        .{ .path = "tsec/selfhost/checker.tse", .link = .{ .resolved = "/Users/example/my ws/tsec/selfhost/checker.tse" }, .want = "\x1b]8;;file:///Users/example/my%20ws/tsec/selfhost/checker.tse\x1b\\checker.tse" ++ link_close },
        .{ .path = "docs/plan.md", .want = "plan.md" },
        .{ .path = "/opt/notes/plan.md", .want = "plan.md" },
        .{ .path = "notes.md", .link = .{ .resolved = "/Users/example/ws/real/real.md" }, .want = "\x1b]8;;file:///Users/example/ws/real/real.md\x1b\\notes.md" ++ link_close },
        .{ .path = "notes.md", .link = .{ .resolved = "/Users/example/ws/run.command" }, .want = "notes.md" },
        .{ .path = "notes.md", .link = .{ .resolved = "/Users/example/ws/bin/tool" }, .want = "notes.md" },
        .{ .path = "tools/install.command", .link = .{ .resolved = "/Users/example/ws/tools/real.md" }, .want = "install.command" },
        .{ .path = "bin/fx", .link = .{ .resolved = "/Users/example/ws/bin/fx" }, .want = "fx" },
        .{ .path = "../notes/plan.md", .link = .{ .resolved = "/Users/example/notes/plan.md" }, .want = "\x1b]8;;file:///Users/example/notes/plan.md\x1b\\plan.md" ++ link_close },
        .{ .path = "/tmp/plan.md", .link = .{ .resolved = "/private/tmp/plan.md" }, .want = "\x1b]8;;file:///private/tmp/plan.md\x1b\\plan.md" ++ link_close },
        .{ .path = "docs/plan.md", .link = .{ .resolved = "docs/plan.md" }, .want = "plan.md" },
        .{ .path = "docs/plan.md", .link = .{ .resolved = "/Users/example/ws/very…/plan.md" }, .want = "plan.md" },
        .{ .path = "docs/plan.md", .link = .{ .resolved = "/Users/example/ws/docs/pl\\x1ban.md" }, .want = "plan.md" },
        .{ .path = "docs/a\x1b]8;;evil\x07.md", .link = .{ .resolved = "/Users/example/my ws/docs/a\x1b]8;;evil\x07.md" }, .want = "\x1b]8;;file:///Users/example/my%20ws/docs/a%1B%5D8%3B%3Bevil%07.md\x1b\\a\\x1b]8;;evil\\x07.md" ++ link_close },
    };
    for (cases) |case| {
        var out: std.Io.Writer = .fixed(&out_buf);
        try writeFileName(&out, case.path, case.link);
        errdefer std.debug.print("path {s}: {s}\n", .{ case.path, out.buffered() });
        try std.testing.expectEqualStrings(case.want, out.buffered());
    }
}

fn paintedGroupForTest(gpa: std.mem.Allocator, entries: []const TranscriptEntry, details: []const ToolDetailRecord, cols: u16) ![]u8 {
    var group = try buildStyled(gpa, entries, details, cols, .{}, .{});
    defer group.deinit(gpa);
    var painted: std.ArrayList(u8) = .empty;
    errdefer painted.deinit(gpa);
    for (group.entry_actions.items) |action| switch (action) {
        .override => |override| {
            try painted.appendSlice(gpa, override.bytes);
            try painted.append(gpa, '\n');
        },
        else => {},
    };
    return painted.toOwnedSlice(gpa);
}

test "compact rows link read, edit, and write names to the files core resolved, without changing what they show" {
    const alloc = std.testing.allocator;
    const root = "/Users/example/ws";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited docs/spec.md +10 / -9\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Wrote docs/ledger.md +1\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Read src/a.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Read src/b.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 99, .bytes = "  2s", .class = .turn_summary } },
    };
    var details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast("{\"path\":\"docs/spec.md\",\"old_string\":\"a\",\"new_string\":\"b\"}"), .resolved_path = @constCast(root ++ "/docs/spec.md"), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("write_file"), .activity_kind = .write, .arguments_json = @constCast("{\"path\":\"docs/ledger.md\",\"content\":\"x\"}"), .resolved_path = @constCast(root ++ "/docs/ledger.md"), .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"src/a.zig\"}"), .resolved_path = @constCast(root ++ "/src/a.zig"), .outcome = .completed },
        .{ .entry_id = 4, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"src/b.zig\"}"), .resolved_path = @constCast(root ++ "/src/b.zig"), .outcome = .completed },
    };
    var unresolved = details;
    for (&unresolved) |*detail| detail.resolved_path = null;
    for ([_]u16{ 120, 28 }) |cols| {
        const linked = try paintedGroupForTest(alloc, &entries, &details, cols);
        defer alloc.free(linked);
        const plain = try paintedGroupForTest(alloc, &entries, &unresolved, cols);
        defer alloc.free(plain);
        errdefer std.debug.print("cols {d}:\n{s}\n", .{ cols, linked });
        const linked_text = try visibleLinesForTest(alloc, linked, cols);
        defer alloc.free(linked_text);
        const plain_text = try visibleLinesForTest(alloc, plain, cols);
        defer alloc.free(plain_text);
        try std.testing.expectEqualStrings(plain_text, linked_text);
        try std.testing.expect(std.mem.find(u8, plain, "\x1b]8;") == null);
        var lines = std.mem.splitScalar(u8, linked, '\n');
        while (lines.next()) |line| try std.testing.expect(!transcript_blocks.linkOpenAfter(line));
        if (cols < 120) continue;
        try std.testing.expect(std.mem.find(u8, linked_text, "├ Edited spec.md +10/-9\n") != null);
        try std.testing.expect(std.mem.find(u8, linked_text, "├ Wrote ledger.md +1\n") != null);
        try std.testing.expect(std.mem.find(u8, linked_text, "└ Read a.zig, b.zig") != null);
        for ([_][]const u8{ "docs/spec.md\x1b\\spec.md", "docs/ledger.md\x1b\\ledger.md", "src/a.zig\x1b\\a.zig", "src/b.zig\x1b\\b.zig" }) |target| {
            const want = try std.mem.concat(alloc, u8, &.{ "\x1b]8;;file://" ++ root ++ "/", target, link_close });
            defer alloc.free(want);
            try std.testing.expect(std.mem.find(u8, linked, want) != null);
        }
    }
}

test "a read row links to the file core read, never to the symlink the model named" {
    const alloc = std.testing.allocator;
    const notes = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"notes.md\"}"), .resolved_path = @constCast("/ws/run.command"), .outcome = .completed };
    const link = ToolDetailRecord{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"link.md\"}"), .resolved_path = @constCast("/ws/real/real.md"), .outcome = .completed };
    const gone = ToolDetailRecord{ .entry_id = 3, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"gone.md\"}"), .outcome = .failed };
    const notes_entry = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● Read notes.md\n", .class = .tool_status } };
    const link_entry = TranscriptEntry{ .raw_bytes = .{ .id = 2, .bytes = "● Read link.md\n", .class = .tool_status } };
    const gone_entry = TranscriptEntry{ .raw_bytes = .{ .id = 3, .bytes = "● Couldn't read gone.md · Path not found: gone.md\n", .class = .tool_status } };
    const Case = struct { entries: []const TranscriptEntry, details: []const ToolDetailRecord, links: []const []const u8 };
    const cases = [_]Case{
        .{ .entries = &.{notes_entry}, .details = &.{notes}, .links = &.{} },
        .{ .entries = &.{link_entry}, .details = &.{link}, .links = &.{"\x1b]8;;file:///ws/real/real.md\x1b\\link.md" ++ link_close} },
        .{ .entries = &.{gone_entry}, .details = &.{gone}, .links = &.{} },
        .{ .entries = &.{ notes_entry, link_entry, gone_entry }, .details = &.{ notes, link, gone }, .links = &.{"\x1b]8;;file:///ws/real/real.md\x1b\\link.md" ++ link_close} },
    };
    for (cases) |case| {
        const painted = try paintedGroupForTest(alloc, case.entries, case.details, 120);
        defer alloc.free(painted);
        errdefer std.debug.print("rows:\n{s}\n", .{painted});
        try std.testing.expectEqual(case.links.len, std.mem.count(u8, painted, "\x1b]8;;file://"));
        for (case.links) |want| try std.testing.expect(std.mem.find(u8, painted, want) != null);
        try std.testing.expect(std.mem.find(u8, painted, "notes.md\x1b]8;;") == null);
    }
    var running = link;
    running.outcome = null;
    const painted = try paintedGroupForTest(alloc, &.{.{ .raw_bytes = .{ .id = 2, .bytes = "● Reading link.md\n", .class = .tool_status } }}, &.{running}, 120);
    defer alloc.free(painted);
    try std.testing.expect(std.mem.find(u8, painted, "\x1b]8;") == null);
}

fn nameListRowText(scratch: std.mem.Allocator, row: *const StoryRow, cols: u16) !StoryRowText {
    const kind = row.identity.kind;
    const head = switch (kind) {
        .read => "Read ",
        .more_output => try std.mem.concat(scratch, u8, &.{ try savedReadVerb(scratch, row, "Read"), " ", more_output_marker }),
        .output_search => try outputSearchHead(scratch, try savedReadVerb(scratch, row, "Searched"), row.identity.key),
        .fetch => try std.mem.concat(scratch, u8, &.{ phraseVerb(try entryStatus(scratch, row.entry) orelse "") orelse "Fetched", " " }),
        else => if (std.mem.eql(u8, storySearchTool(row.identity.key), "glob_files")) "Matched " else "Searched ",
    };
    const tail = if (kind == .fetch) try std.mem.concat(scratch, u8, &.{ fetch_host_separator, try terminalSafeText(scratch, fetchKeyHost(row.identity.key)) }) else "";

    const budget: usize = if (cols > 2) cols - 2 else 1;
    const names = row.names.items;
    const page_names = if (kind == .fetch) try fetchPageNames(scratch, names) else names;
    const pieces = try scratch.alloc([]const u8, names.len);
    for (names, page_names, pieces) |name, page_name, *piece| {
        var text: std.Io.Writer.Allocating = .init(scratch);
        switch (kind) {
            .read => try writeFileName(&text.writer, name, .{ .resolved = readLink(row, name) }),
            .more_output => try writeTerminalSafe(&text.writer, moreOutputShortName(name)),
            .output_search => try text.writer.writeAll(name),
            .fetch => try writeTerminalSafe(&text.writer, page_name),
            else => try writeTerminalSafe(&text.writer, name),
        }
        piece.* = text.written();
    }
    const frame_width = display_width.visibleWidthIgnoringAnsi(head) + display_width.visibleWidthIgnoringAnsi(tail);
    var shown: usize = 0;
    var names_width: usize = 0;
    while (shown < names.len) {
        const piece_width = display_width.visibleWidthIgnoringAnsi(pieces[names.len - shown - 1]) + @as(usize, if (shown > 0) 2 else 0);
        const left_out = names.len - shown - 1;
        const count_width: usize = if (left_out == 0) 0 else display_width.visibleWidthIgnoringAnsi(try countNote(scratch, "+", left_out, ", "));
        if (shown > 0 and frame_width + count_width + names_width + piece_width > budget) break;
        names_width += piece_width;
        shown += 1;
    }

    var body: std.Io.Writer.Allocating = .init(scratch);
    try body.writer.writeAll(head);
    if (shown < names.len) try writeCount(&body.writer, "+", names.len - shown, ", ");
    for (pieces[names.len - shown ..], 0..) |piece, position| {
        if (position > 0) try body.writer.writeAll(", ");
        try body.writer.writeAll(piece);
    }
    try body.writer.writeAll(tail);
    return .{ .display = body.written(), .body = body.written(), .suffix = "" };
}

fn storySearchKey(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    const name = record.tool_name;
    if (!std.mem.eql(u8, name, "grep_files") and !std.mem.eql(u8, name, "glob_files")) return null;
    const pattern = storyArgString(scratch, record, "pattern") orelse return null;
    return try std.mem.concat(scratch, u8, &.{ name, "\x00", pattern });
}

fn addSearchPath(scratch: std.mem.Allocator, row: *StoryRow, detail: ?*const ToolDetailRecord) !void {
    if (row.identity.kind != .search) return;
    const record = detail orelse return;
    const path = storyArgString(scratch, record, "path") orelse "";
    const trimmed = std.mem.trimEnd(u8, path, "/");
    try StoryTally.addLatest(&row.search_paths, scratch, if (trimmed.len == 0 and path.len > 0) "/" else trimmed);
}

fn sharedPathParts(a: []const u8, b: []const u8) usize {
    var a_parts = std.mem.splitScalar(u8, a, '/');
    var b_parts = std.mem.splitScalar(u8, b, '/');
    var count: usize = 0;
    while (a_parts.next()) |a_part| {
        const b_part = b_parts.next() orelse break;
        if (!std.mem.eql(u8, a_part, b_part)) break;
        count += 1;
    }
    return count;
}

fn folderName(path: []const u8, shared: usize) []const u8 {
    if (path.len == 0) return ".";
    var rest = path;
    var skipped: usize = 0;
    while (skipped < shared) : (skipped += 1) {
        const slash = findByte(rest, '/') orelse {
            rest = "";
            break;
        };
        rest = rest[slash + 1 ..];
    }
    if (rest.len > 0) return rest;
    const last = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return if (last + 1 < path.len) path[last + 1 ..] else path;
}

fn searchFolderNames(scratch: std.mem.Allocator, paths: []const []const u8) ![]const u8 {
    var shared: usize = std.math.maxInt(usize);
    for (paths[1..]) |path| shared = @min(shared, sharedPathParts(paths[0], path));
    var out: std.Io.Writer.Allocating = .init(scratch);
    const shown = @min(paths.len, short_command_max_steps);
    if (paths.len > shown) try writeCount(&out.writer, "+", paths.len - shown, ", ");
    for (paths[paths.len - shown ..], 0..) |path, position| {
        if (position > 0) try out.writer.writeAll(", ");
        try writeTerminalSafe(&out.writer, folderName(path, shared));
    }
    return out.written();
}

noinline fn storyRowCallFailed(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    return isShellCommandCall(scratch, record) and storyCallFailed(detail) and !shellCallNeverRan(scratch, record);
}

fn shellCallNeverRan(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    if (record.outcome != .failed or !isShellCommandCall(scratch, record)) return false;
    if (record.invalid_field_count > 0) return true;
    const result = record.result orelse return false;
    const correction = tool_result_errors.inspectTerminalActionFieldCorrection(result) catch return false;
    return correction != null;
}

fn addCallNotices(scratch: std.mem.Allocator, row: *StoryRow, detail: ?*const ToolDetailRecord) !void {
    const notice = (detail orelse return).notice orelse return;
    var lines = std.mem.splitScalar(u8, notice, '\n');
    while (lines.next()) |line| try row.notices.append(scratch, line);
}

fn neverRanReason(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    const count: usize = if (record.invalid_field_count > 0)
        record.invalid_field_count
    else blk: {
        const result = record.result orelse return null;
        const correction = tool_result_errors.inspectTerminalActionFieldCorrection(result) catch return null;
        break :blk (correction orelse return null).invalid_field_count;
    };
    if (count == 0) return null;
    return try countNote(scratch, "", count, if (count == 1) " invalid field" else " invalid fields");
}

fn shellRetryKey(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    const command = storyCommandArg(scratch, record) orelse record.command_display orelse return null;
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return null;
    const short = try shortCommand(scratch, command) orelse command;
    return try std.mem.concat(scratch, u8, &.{ "shell\x00", short });
}

fn namedFileBefore(row: *const StoryRow, path: []const u8) bool {
    for (row.named_paths.items) |named| if (std.mem.eql(u8, named, path)) return true;
    return false;
}

fn statusFileIdentity(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    if (identity.kind != .single) return identity;
    const record = detail orelse return identity;
    if (record.outcome != .completed) return identity;
    const change = try fileChangeOf(scratch, detail) orelse return identity;
    if (jsonArgString(scratch, change.arguments, "path") != null) return identity;
    const path = statusFilePath(record, try entryStatus(scratch, entry) orelse return identity) orelse return identity;
    return try fileChangeIdentity(scratch, record, path);
}

fn streamingToolboxIdentity(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    if (identity.kind != .mcp) return identity;
    const record = detail orelse return identity;
    if (record.outcome != null or !toolbox.isCall(record.tool_name)) return identity;
    if (storyArgString(scratch, record, "run") != null) return identity;
    const phrase = try entryStatus(scratch, entry) orelse return identity;
    const prefix = tooling_presentation.mcp_running_label ++ " ";
    if (!std.mem.startsWith(u8, phrase, prefix)) return identity;
    const name = std.mem.trim(u8, phrase[prefix.len..], " \t\r\n");
    if (name.len == 0) return identity;
    return .{ .kind = .mcp, .key = name };
}

const mcp_result_server_field = "{\"server\":";

fn mcpResultServer(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    if (record.activity_kind != .mcp) return null;
    if (record.mcp_server) |server| if (server.len > 0) return server;
    const result = record.result orelse return null;
    if (!std.mem.startsWith(u8, result, mcp_result_server_field)) return null;
    const value = fieldValue(scratch, result, mcp_result_server_field.len) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return switch (value) {
        .string => |server| if (server.len > 0) server else null,
        else => null,
    };
}

pub fn extractProjectionFlagsFromResult(alloc: std.mem.Allocator, detail: *ToolDetailRecord) void {
    const res = detail.result orelse return;
    if (std.mem.eql(u8, res, session_adapter.unfinished_tool_output)) {
        detail.stopped_question = true;
    }
    if (std.mem.startsWith(u8, res, skill_invocation.content_name_prefix)) {
        detail.toolbox_opened_skill = true;
    }
    if (detail.outcome == .completed and
        std.mem.eql(u8, detail.tool_name, "subagent") and
        !detail.subagent_report and
        std.mem.find(u8, res, new_subagent_result_marker) != null)
    {
        detail.subagent_started = true;
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    if (detail.outcome == .failed and isShellCommandCall(scratch, detail)) {
        if (tool_result_errors.inspectTerminalActionFieldCorrection(res) catch null) |correction| {
            detail.invalid_field_count = @intCast(@min(correction.invalid_field_count, std.math.maxInt(u16)));
        }
    }
    if (detail.activity_kind == .mcp and detail.mcp_server == null) {
        if (mcpResultServer(scratch, detail) catch null) |server| {
            detail.mcp_server = alloc.dupe(u8, server) catch null;
        }
    }
    if (detail.activity_kind == .command and detail.command_session_id == null) {
        if (jsonField(scratch, res, "session_id")) |field| switch (field) {
            .string => |id| if (id.len > 0) {
                detail.command_session_id = alloc.dupe(u8, id) catch null;
            },
            else => {},
        };
    }
    if (detail.failure_reason == null and storyCallFailed(detail)) {
        if (storyFailureReason(scratch, detail) catch null) |reason| {
            detail.failure_reason = alloc.dupe(u8, reason) catch null;
        }
    }
}

fn startsWithSegment(text: []const u8, segment: []const u8) bool {
    return segment.len > 0 and text.len > segment.len + 1 and std.mem.startsWith(u8, text, segment) and text[segment.len] == '_';
}

fn mcpAliasSegment(scratch: std.mem.Allocator, server: []const u8) ![]const u8 {
    const segment = try scratch.dupe(u8, server);
    for (segment) |*byte| if (!mcp_tool_names.isIdentifierByte(byte.*)) {
        byte.* = '_';
    };
    return segment;
}

const max_mcp_alias_bytes = 64;

const unnamed_mcp_tool = "an MCP tool";

const McpToolParts = struct {
    server: []const u8,
    tool: []const u8,
    certain: bool,
};

fn mcpToolParts(scratch: std.mem.Allocator, alias: []const u8, server: []const u8) !?McpToolParts {
    if (!types.isMcpToolName(alias)) return null;
    const rest = alias[types.mcp_tool_prefix.len..];
    const named = try mcpAliasSegment(scratch, server);
    const known = startsWithSegment(rest, named);
    const server_segment = if (known) named else rest[0 .. findByte(rest, '_') orelse return null];
    if (server_segment.len == 0) return null;
    var tool = rest[server_segment.len + 1 ..];
    if (startsWithSegment(tool, server_segment)) tool = tool[server_segment.len + 1 ..];
    if (tool.len == 0) return null;
    return .{
        .server = if (known) server else server_segment,
        .tool = tool,
        .certain = (known or std.mem.count(u8, rest, "_") == 1) and alias.len < max_mcp_alias_bytes,
    };
}

fn mcpToolWords(scratch: std.mem.Allocator, alias: []const u8, server: []const u8) !?[]const u8 {
    const parts = try mcpToolParts(scratch, alias, server) orelse return null;
    if (!parts.certain) return unnamed_mcp_tool;
    const words = try toolNameWords(scratch, parts.tool);
    if (words.len == 0) return null;
    const name = try scratch.dupe(u8, parts.server);
    name[0] = std.ascii.toUpper(name[0]);
    return try std.mem.concat(scratch, u8, &.{ try terminalSafeText(scratch, name), " to ", try terminalSafeText(scratch, words) });
}

fn namedMcpToolWords(scratch: std.mem.Allocator, name: types.McpToolName) !?[]const u8 {
    if (name.server.len == 0) return null;
    const tool = withoutServerName(name.tool, name.server);
    const words = try toolNameWords(scratch, tool);
    if (words.len == 0) return null;
    const server = try scratch.dupe(u8, name.server);
    server[0] = std.ascii.toUpper(server[0]);
    return try std.mem.concat(scratch, u8, &.{ try terminalSafeText(scratch, server), " to ", try terminalSafeText(scratch, words) });
}

fn withoutServerName(tool: []const u8, server: []const u8) []const u8 {
    if (tool.len <= server.len + 1 or tool[server.len] != '_') return tool;
    for (server, tool[0..server.len]) |a, b| {
        if (aliasByte(a) != aliasByte(b)) return tool;
    }
    return tool[server.len + 1 ..];
}

fn aliasByte(byte: u8) u8 {
    return if (mcp_tool_names.isIdentifierByte(byte)) std.ascii.toLower(byte) else '_';
}

fn mcpRowWords(scratch: std.mem.Allocator, alias: []const u8, row: *const StoryRow) !?[]const u8 {
    if (row.mcp_tool) |name| if (types.isMcpToolName(alias)) {
        if (try namedMcpToolWords(scratch, name)) |words| return words;
    };
    return mcpToolWords(scratch, alias, row.mcp_server);
}

fn toolNameWords(scratch: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |byte, index| {
        const starts_word = std.ascii.isUpper(byte) and index > 0 and
            (std.ascii.isLower(name[index - 1]) or std.ascii.isDigit(name[index - 1]) or
                (std.ascii.isUpper(name[index - 1]) and index + 1 < name.len and std.ascii.isLower(name[index + 1])));
        if (byte == '_' or starts_word) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(scratch, ' ');
            if (byte == '_') continue;
        }
        try out.append(scratch, std.ascii.toLower(byte));
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

const mcp_row_labels = [_]struct { core: []const u8, shown: []const u8 }{
    .{ .core = tooling_presentation.mcp_ran_label ++ " ", .shown = "Used " },
    .{ .core = tooling_presentation.mcp_running_label ++ " ", .shown = "Using " },
    .{ .core = "Failed ", .shown = "Couldn't use " },
    .{ .core = cancelled_label ++ " ", .shown = cancelled_label ++ " using " },
};

fn mcpRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    if (record.activity_kind != .mcp) return null;
    for (mcp_row_labels) |label| if (std.mem.startsWith(u8, phrase, label.core)) {
        const shown = try mcpRowWords(scratch, phrase[label.core.len..], row) orelse return null;
        return try std.mem.concat(scratch, u8, &.{ label.shown, shown });
    };
    return null;
}

const mcp_unrun_labels = [_]struct { core: []const u8, note: []const u8 }{
    .{ .core = "Denied by auto agent ", .note = " · denied by auto agent" },
    .{ .core = "Denied ", .note = " · denied" },
    .{ .core = "Review evidence incomplete ", .note = " · review evidence incomplete" },
    .{ .core = "Review unavailable ", .note = " · review unavailable" },
    .{ .core = "Permission required ", .note = " · permission required" },
    .{ .core = safety_caution_label ++ " ", .note = safety_caution_note },
};

fn unrunMcpRowText(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow) !?StoryRowText {
    const record = row.detail orelse return null;
    if (record.outcome != .denied or record.activity_kind != .mcp) return null;
    for (mcp_unrun_labels) |label| if (std.mem.startsWith(u8, phrase, label.core)) {
        const words = try mcpRowWords(scratch, phrase[label.core.len..], row) orelse return null;
        const body = try std.mem.concat(scratch, u8, &.{ "Didn't use ", words });
        return .{ .display = try std.mem.concat(scratch, u8, &.{ body, label.note }), .body = body, .suffix = label.note };
    };
    return null;
}

test "an MCP tool's name reads as lower-case words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { name: []const u8, words: []const u8 }{
        .{ .name = "read_thread", .words = "read thread" },
        .{ .name = "getIssue", .words = "get issue" },
        .{ .name = "getHTTPStatus", .words = "get http status" },
        .{ .name = "list__v2_items_", .words = "list v2 items" },
        .{ .name = "take-screenshot", .words = "take-screenshot" },
        .{ .name = "search", .words = "search" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.words, try toolNameWords(a, case.name));
}

test "MCP rows say in words which server's tool a call used" {
    const alloc = std.testing.allocator;
    const Case = struct { phrase: []const u8, run: []const u8, result: ?[]const u8, outcome: ?types.ToolOutcomeKind, row: []const u8 };
    const cases = [_]Case{
        .{ .phrase = "● Ran MCP mcp_slack_slack_read_thread\n", .run = "mcp_slack_slack_read_thread", .result = "{\"server\":\"slack\",\"tool\":\"mcp_slack_slack_read_thread\",\"result\":{\"content\":[]}}", .outcome = .completed, .row = "● Used Slack to read thread" },
        .{ .phrase = "● Ran MCP mcp_linear_get_issue\n", .run = "mcp_linear_get_issue", .result = "{\"server\":\"linear\",\"tool\":\"mcp_linear_get_issue\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"cut sho", .outcome = .completed, .row = "● Used Linear to get issue" },
        .{ .phrase = "● Ran MCP mcp_chrome-devtools_take_screenshot\n", .run = "mcp_chrome-devtools_take_screenshot", .result = "{\"server\":\"chrome-devtools\",\"tool\":\"mcp_chrome-devtools_take_screenshot\",\"result\":{}}", .outcome = .completed, .row = "● Used Chrome-devtools to take screenshot" },
        .{ .phrase = "● Ran MCP mcp_team_notes_search\n", .run = "mcp_team_notes_search", .result = "{\"server\":\"team notes\",\"tool\":\"mcp_team_notes_search\",\"result\":{}}", .outcome = .completed, .row = "● Used Team notes to search" },
        .{ .phrase = "● Ran MCP mcp_my_srv_echo\n", .run = "mcp_my_srv_echo", .result = "{\"server\":\"my_srv\",\"tool\":\"mcp_my_srv_echo\",\"result\":{}}", .outcome = .completed, .row = "● Used My_srv to echo" },
        .{ .phrase = "● Ran MCP mcp_bad_name_search\n", .run = "mcp_bad_name_search", .result = "{\"server\":\"bad\\u001bname\",\"tool\":\"mcp_bad_name_search\",\"result\":{}}", .outcome = .completed, .row = "● Used Bad\\x1bname to search" },
        .{ .phrase = "● Running MCP mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = null, .row = "● Using Linear to get issue" },
        .{ .phrase = "● Ran MCP mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = .completed, .row = "● Used Linear to get issue" },
        .{ .phrase = "● Failed mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = .failed, .row = "● Couldn't use Linear to get issue" },
        .{ .phrase = "● Denied mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = .denied, .row = "● Didn't use Linear to get issue · denied" },
        .{ .phrase = "● Denied by auto agent mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = .denied, .row = "● Didn't use Linear to get issue · denied by auto agent" },
        .{ .phrase = "● Review unavailable mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = .denied, .row = "● Didn't use Linear to get issue · review unavailable" },
        .{ .phrase = "● Review evidence incomplete mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = .denied, .row = "● Didn't use Linear to get issue · review evidence incomplete" },
        .{ .phrase = "● Permission required mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = .denied, .row = "● Didn't use Linear to get issue · permission required" },
        .{ .phrase = "● Safety caution mcp_linear_getIssue\n", .run = "mcp_linear_getIssue", .result = null, .outcome = .denied, .row = "● Didn't use Linear to get issue · safety caution" },
        .{ .phrase = "● Running MCP mcp_my_srv_echo\n", .run = "mcp_my_srv_echo", .result = null, .outcome = null, .row = "● Using an MCP tool" },
        .{ .phrase = "● Safety caution mcp_my_srv_echo\n", .run = "mcp_my_srv_echo", .result = null, .outcome = .denied, .row = "● Didn't use an MCP tool · safety caution" },
        .{ .phrase = "● Denied mcp_my_srv_echo\n", .run = "mcp_my_srv_echo", .result = null, .outcome = .denied, .row = "● Didn't use an MCP tool · denied" },
        .{ .phrase = "● Running MCP mcp_Team_notes_echo\n", .run = "mcp_Team_notes_echo", .result = null, .outcome = null, .row = "● Using an MCP tool" },
        .{ .phrase = "● Safety caution mcp_Team_notes_echo\n", .run = "mcp_Team_notes_echo", .result = null, .outcome = .denied, .row = "● Didn't use an MCP tool · safety caution" },
        .{ .phrase = "● Denied mcp_Team_notes_echo\n", .run = "mcp_Team_notes_echo", .result = null, .outcome = .denied, .row = "● Didn't use an MCP tool · denied" },
        .{ .phrase = "● Failed mcp_bloop_get_account\n", .run = "mcp_bloop_get_account", .result = null, .outcome = .failed, .row = "● Couldn't use an MCP tool" },
        .{ .phrase = "● Ran MCP mcp_slack_list_every_channel_message_in_the_workspace_since_last\n", .run = "mcp_slack_list_every_channel_message_in_the_workspace_since_last", .result = "{\"server\":\"slack\",\"tool\":\"mcp_slack_list_every_channel_message_in_the_workspace_since_last\",\"result\":{}}", .outcome = .completed, .row = "● Used an MCP tool" },
    };
    for (cases) |case| {
        const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = case.phrase, .class = .tool_status } }};
        var arguments: [128]u8 = undefined;
        const details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = @constCast("toolbox"),
            .activity_kind = .mcp,
            .arguments_json = try std.mem.print(&arguments, "{{\"run\":\"{s}\",\"arguments\":{{}}}}", .{case.run}),
            .result = if (case.result) |text| @constCast(text) else null,
            .outcome = case.outcome,
        }};
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("{s}=> {s}\n", .{ case.phrase, text });
        try std.testing.expectEqualStrings(case.row, std.mem.trim(u8, text, "\n"));
    }

    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran MCP mcp_team_notes_search\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Running MCP mcp_team_notes_search\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Failed mcp_fixture_echo\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Failed mcp__filesystem__read_text_file\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "▪ Cancelled mcp_bloop_get_account" ++ cancellation_follow_up, .class = .tool_status } },
    };
    const run = "{\"run\":\"mcp_team_notes_search\",\"arguments\":{}}";
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .arguments_json = @constCast(run), .result = @constCast("{\"server\":\"team_notes\",\"tool\":\"mcp_team_notes_search\",\"result\":{}}"), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .arguments_json = @constCast(run) },
        .{ .entry_id = 3, .tool_name = @constCast("mcp_fixture_echo"), .activity_kind = .mcp, .outcome = .failed },
        .{ .entry_id = 4, .tool_name = @constCast("mcp__filesystem__read_text_file"), .activity_kind = .mcp, .outcome = .failed },
        .{ .entry_id = 5, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .arguments_json = @constCast("{\"run\":\"mcp_bloop_get_account\",\"arguments\":{}}"), .outcome = .cancelled },
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("rows:\n{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, "├ Using Team_notes to search ×2\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "├ Couldn't use Fixture to echo\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "├ Couldn't run mcp__filesystem__read_text_file\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "└ Cancelled using an MCP tool\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "▪ Cancelled using an MCP tool" ++ cancellation_follow_up) != null);
    try std.testing.expect(std.mem.find(u8, text, "mcp_bloop") == null);
    try std.testing.expect(std.mem.find(u8, text, "mcp_team") == null);
    try std.testing.expect(std.mem.find(u8, text, "get_account") == null);
    try std.testing.expect(std.mem.find(u8, text, "Ran MCP") == null);
    try std.testing.expect(std.mem.find(u8, text, "Running MCP") == null);
}

test "MCP rows name the server and tool core named for the call, in every state" {
    const alloc = std.testing.allocator;
    const Case = struct { phrase: []const u8, server: []const u8, tool: []const u8, outcome: ?types.ToolOutcomeKind, row: []const u8 };
    const E = "\x1b";
    const cases = [_]Case{
        .{ .phrase = "● Running MCP mcp_my_srv_echo\n", .server = "my_srv", .tool = "echo", .outcome = null, .row = "● Using My_srv to echo" },
        .{ .phrase = "● Ran MCP mcp_my_srv_echo\n", .server = "my_srv", .tool = "echo", .outcome = .completed, .row = "● Used My_srv to echo" },
        .{ .phrase = "● Failed mcp_my_srv_echo\n", .server = "my_srv", .tool = "echo", .outcome = .failed, .row = "● Couldn't use My_srv to echo" },
        .{ .phrase = "● Safety caution mcp_my_srv_echo\n", .server = "my_srv", .tool = "echo", .outcome = .denied, .row = "● Didn't use My_srv to echo · safety caution" },
        .{ .phrase = "● Denied mcp_Team_notes_echo\n", .server = "Team notes", .tool = "echo", .outcome = .denied, .row = "● Didn't use Team notes to echo · denied" },
        .{ .phrase = "● Review unavailable mcp_Team_notes_echo\n", .server = "Team notes", .tool = "echo", .outcome = .denied, .row = "● Didn't use Team notes to echo · review unavailable" },
        .{ .phrase = "● Safety caution mcp___n___echo\n", .server = "ünï", .tool = "echo", .outcome = .denied, .row = "● Didn't use ünï to echo · safety caution" },
        .{ .phrase = "● Ran MCP mcp___n___echo\n", .server = "ünï", .tool = "echo", .outcome = .completed, .row = "● Used ünï to echo" },
        .{ .phrase = "● Ran MCP mcp_fixture_caf___list\n", .server = "fixture", .tool = "café_list", .outcome = .completed, .row = "● Used Fixture to café list" },
        .{ .phrase = "● Ran MCP mcp_fixture_a_very_long_tool_name_that_goes_well_beyond_the_sixt\n", .server = "fixture", .tool = "a_very_long_tool_name_that_goes_well_beyond_the_sixty_four_byte_alias_limit", .outcome = .completed, .row = "● Used Fixture to a very long tool name that goes well beyond the sixty four byte alias limit" },
        .{ .phrase = "● Ran MCP mcp_a_b_c_2\n", .server = "a", .tool = "b_c", .outcome = .completed, .row = "● Used A to b c" },
        .{ .phrase = "● Ran MCP mcp_bad__0_PWN_srv_echo\n", .server = "bad" ++ E ++ "]0;PWN\x07srv", .tool = "echo", .outcome = .completed, .row = "● Used Bad\\x1b]0;PWN\\x07srv to echo" },
        .{ .phrase = "● Ran MCP mcp_fixture_echo\n", .server = "fixture", .tool = "ec\x07ho", .outcome = .completed, .row = "● Used Fixture to ec\\x07ho" },
        .{ .phrase = "● Ran MCP mcp_fixture_fixture_list_items\n", .server = "fixture", .tool = "fixture_list_items", .outcome = .completed, .row = "● Used Fixture to list items" },
        .{ .phrase = "● Ran MCP mcp_Team_notes_team_notes_search\n", .server = "Team notes", .tool = "team_notes_search", .outcome = .completed, .row = "● Used Team notes to search" },
        .{ .phrase = "● Ran MCP mcp_fixture_fixture\n", .server = "fixture", .tool = "fixture", .outcome = .completed, .row = "● Used Fixture to fixture" },
        .{ .phrase = "● Ran MCP mcp_1password_item2Get_v3\n", .server = "1password", .tool = "item2Get_v3", .outcome = .completed, .row = "● Used 1password to item2 get v3" },
        .{ .phrase = "● Ran MCP mcp_fixture_getHTTPStatus\n", .server = "fixture", .tool = "getHTTPStatus", .outcome = .completed, .row = "● Used Fixture to get http status" },
    };
    for (cases) |case| {
        const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = case.phrase, .class = .tool_status } }};
        const alias = std.mem.trimEnd(u8, case.phrase[std.mem.findScalar(u8, case.phrase, 'm').?..], "\n");
        var arguments: [160]u8 = undefined;
        const details = [_]ToolDetailRecord{.{
            .entry_id = 1,
            .tool_name = @constCast("toolbox"),
            .activity_kind = .mcp,
            .arguments_json = try std.mem.print(&arguments, "{{\"run\":\"{s}\",\"arguments\":{{}}}}", .{alias}),
            .outcome = case.outcome,
            .mcp_server = @constCast(case.server),
            .mcp_tool = @constCast(case.tool),
        }};
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("{s}=> {s}\n", .{ case.phrase, text });
        try std.testing.expectEqualStrings(case.row, std.mem.trim(u8, text, "\n"));
    }

    const run = "{\"run\":\"mcp_my_srv_echo\",\"arguments\":{}}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran MCP mcp_my_srv_echo\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Running MCP mcp_my_srv_echo\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "▪ Cancelled mcp_Team_notes_echo" ++ cancellation_follow_up, .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .arguments_json = @constCast(run), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .arguments_json = @constCast(run), .mcp_server = @constCast("my_srv"), .mcp_tool = @constCast("echo") },
        .{ .entry_id = 3, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .arguments_json = @constCast("{\"run\":\"mcp_Team_notes_echo\",\"arguments\":{}}"), .outcome = .cancelled, .mcp_server = @constCast("Team notes"), .mcp_tool = @constCast("echo") },
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("rows:\n{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, "├ Using My_srv to echo ×2\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "└ Cancelled using Team notes to echo\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "▪ Cancelled using Team notes to echo" ++ cancellation_follow_up) != null);
    try std.testing.expect(std.mem.find(u8, text, "an MCP tool") == null);
}

fn streamingSubagentIdentity(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    if (identity.kind != .single) return identity;
    const record = detail orelse return identity;
    if (record.outcome != null or !std.mem.eql(u8, record.tool_name, "subagent")) return identity;
    switch (subagentTarget(scratch, record)) {
        .named, .many => return identity,
        .none, .unknown => {},
    }
    const name = streamingStatusAgent(try entryStatus(scratch, entry) orelse return identity) orelse return identity;
    return .{ .kind = .subagent, .key = name };
}

fn storyIdentity(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) !StoryIdentity {
    const record = detail orelse return .{};
    if (record.outcome == .deferred) return .{};
    const kind = record.activity_kind orelse return .{};
    switch (kind) {
        .command => {
            if (record.outcome) |outcome| if (outcome == .denied or outcome == .cancelled) return .{};
            if (shellCallNeverRan(scratch, record)) return .{};
            if (isSessionFollowUp(scratch, record)) if (storyArgString(scratch, record, "session_id")) |id| return .{ .kind = .session, .key = id };
            if (record.command_session_id) |id| if (id.len > 0) return .{ .kind = .session, .key = id };
            if (record.result) |result| if (jsonField(scratch, result, "session_id")) |field| switch (field) {
                .string => |id| if (id.len > 0) return .{ .kind = .session, .key = id },
                else => {},
            };
            const command = storyCommandArg(scratch, record) orelse record.command_display orelse "";
            if (command.len > 0) return .{ .kind = .command, .key = command };
            return .{};
        },
        .read, .list => {
            if (storyCallFailed(detail)) return .{};
            if (record.outcome) |outcome| if (outcome != .completed) return .{};
            if (try storySearchKey(scratch, record)) |key| return .{ .kind = .search, .key = key };
            if (kind != .read or !std.mem.eql(u8, record.tool_name, "read_file")) return .{};
            const path = storyArgString(scratch, record, "path") orelse return .{};
            return .{ .kind = .read, .key = path };
        },
        .edit, .write => {
            if (record.outcome) |outcome| if (outcome != .completed) return .{};
            const change = try fileChangeOf(scratch, detail) orelse return .{};
            const path = jsonArgString(scratch, change.arguments, "path") orelse return .{};
            return try fileChangeIdentity(scratch, record, path);
        },
        .mcp => {
            if (storyCallFailed(detail)) return .{};
            if (record.outcome) |outcome| if (outcome != .completed) return .{};
            return .{ .kind = .mcp, .key = storyArgString(scratch, record, "run") orelse record.tool_name };
        },
        .subagent => {
            switch (subagentTarget(scratch, record)) {
                .named => |agent| return .{ .kind = .subagent, .key = agent },
                .many => |agents| if (agents.len == 1) return .{ .kind = .subagent, .key = agents[0] },
                .none, .unknown => {},
            }
            const action = storyArgString(scratch, record, "action") orelse return .{};
            if (std.mem.eql(u8, action, "wait") or std.mem.eql(u8, action, "status")) return .{ .kind = .subagent_wait, .key = action };
            return .{};
        },
        else => return .{},
    }
}

const StoryRetries = struct {
    fixed: std.AutoHashMapUnmanaged(u32, void) = .empty,
    tries: std.AutoHashMapUnmanaged(u32, usize) = .empty,
};

fn collectStoryRetries(
    scratch: std.mem.Allocator,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
) !StoryRetries {
    var retries: StoryRetries = .{};
    var failed_run: std.ArrayList(u32) = .empty;
    var run_key: []const u8 = "";
    for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (statusNamesAsk(entry, detail)) continue;
        const record = detail orelse {
            failed_run.clearRetainingCapacity();
            continue;
        };
        if (record.outcome == .deferred) continue;
        const shell = isShellCommandCall(scratch, record);
        const key = (if (shell) try shellRetryKey(scratch, record) else try retryKey(scratch, record)) orelse {
            failed_run.clearRetainingCapacity();
            continue;
        };
        if (failed_run.items.len > 0 and !std.mem.eql(u8, key, run_key)) failed_run.clearRetainingCapacity();
        const outcome = record.outcome orelse {
            failed_run.clearRetainingCapacity();
            continue;
        };
        switch (outcome) {
            .failed => if (!shell or shellCallNeverRan(scratch, record)) {
                try failed_run.append(scratch, entry_id);
                run_key = key;
            } else failed_run.clearRetainingCapacity(),
            .completed => if (failed_run.items.len > 0) {
                for (failed_run.items) |id| try retries.fixed.put(scratch, id, {});
                try retries.tries.put(scratch, entry_id, failed_run.items.len + 1);
                failed_run.clearRetainingCapacity();
            },
            else => failed_run.clearRetainingCapacity(),
        }
    }
    return retries;
}

fn retryKey(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    if (isShellCommandCall(scratch, record)) return null;
    if (std.mem.eql(u8, record.tool_name, "subagent")) {
        switch (subagentTarget(scratch, record)) {
            .named => |agent| return try std.mem.concat(scratch, u8, &.{ record.tool_name, "\x00", agent }),
            .many => |agents| {
                var out: std.Io.Writer.Allocating = .init(scratch);
                try out.writer.writeAll(record.tool_name);
                for (agents) |name| {
                    try out.writer.writeByte('\x00');
                    try out.writer.writeAll(name);
                }
                return out.written();
            },
            .none, .unknown => return null,
        }
    }
    const fields = [_][]const u8{ "path", "open", "run", "search", "pattern", "url", "query" };
    for (fields) |field| if (storyArgString(scratch, record, field)) |value| {
        const by_name = std.mem.eql(u8, field, "open") or std.mem.eql(u8, field, "run");
        const target = if (by_name) std.Io.Dir.path.basename(value) else value;
        return try std.mem.concat(scratch, u8, &.{ record.tool_name, "\x00", target });
    };
    return null;
}

fn collectStoryRows(
    scratch: std.mem.Allocator,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    output_sources: *const OutputSources,
    focused_entry_id: ?u32,
    retries: *const StoryRetries,
    unshown: *std.AutoHashMapUnmanaged(u32, void),
) !std.ArrayList(StoryRow) {
    var rows: std.ArrayList(StoryRow) = .empty;
    calls: for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (statusNamesAsk(entry, detail) or focused_entry_id == entry_id) continue;
        if (retries.fixed.contains(entry_id)) continue;
        if (detail) |record| if (record.outcome == .deferred) continue;
        if (detail) |record| if (try awaitsStatus(scratch, entry, record)) {
            try unshown.put(scratch, entry_id, {});
            continue :calls;
        };
        const identity = try reopenedRecordIdentity(scratch, detail, try savedOutputIdentity(scratch, entry, detail, details, output_sources, try streamingSubagentIdentity(scratch, entry, detail, try streamingToolboxIdentity(scratch, entry, detail, try statusFileIdentity(scratch, entry, detail, try fetchIdentity(scratch, entry, detail, try storyIdentity(scratch, detail)))))));
        if (identity.kind == .single) if (detail) |record| if (record.outcome == null and (!storyHasArgs(record) or joinsByArgument(record))) {
            if (try pendingCallRow(scratch, rows.items, entry, record) != null) continue :calls;
            if (try saysNothingYet(scratch, entry, record)) {
                try unshown.put(scratch, entry_id, {});
                continue :calls;
            }
        };

        const candidates: []StoryRow = switch (identity.kind) {
            .single, .commands => rows.items[0..0],
            .command, .reopened => rows.items[rows.items.len -| 1..],
            else => rows.items,
        };
        const target = for (candidates) |*row| {
            if (sharesStoryRow(row.identity, identity)) break row;
            if (identity.kind == .edit and row.identity.kind == .edit and namedFileBefore(row, identity.alias)) break row;
            if (identity.kind == .session and std.mem.eql(u8, row.session, identity.key)) break row;
        } else new: {
            if (identity.kind == .session) if (sessionRunRow(rows.items, detail.?)) |run_row| {
                if (run_row.identity.kind == .commands) {
                    run_row.session = identity.key;
                    try run_row.combined.append(scratch, detail.?);
                } else run_row.identity = identity;
                break :new run_row;
            };
            if (identity.kind == .command and rows.items.len > 0) {
                const last = &rows.items[rows.items.len - 1];
                if (try joinsCommandRow(scratch, last, entry, detail)) {
                    if (last.identity.kind == .command) {
                        last.identity = .{ .kind = .commands };
                        try last.combined.append(scratch, last.detail.?);
                    }
                    try last.combined.append(scratch, detail.?);
                    last.count += 1;
                    try addCallNotices(scratch, last, detail);
                    last.entry = entry;
                    last.entry_id = entry_id;
                    last.detail = detail;
                    last.status_index = status_index;
                    if (try commandStillRunning(scratch, entry)) last.background = detail;
                    continue :calls;
                }
            }
            try rows.append(scratch, .{ .entry = entry, .entry_id = entry_id, .detail = detail, .identity = identity, .count = 0, .status_index = status_index });
            break :new &rows.items[rows.items.len - 1];
        };
        target.count += 1;
        try addCallNotices(scratch, target, detail);
        if (storyRowCallFailed(scratch, detail)) target.failures += 1;
        if (rechecksEndedCommand(scratch, target.detail, detail)) continue :calls;
        target.entry = entry;
        target.entry_id = entry_id;
        target.detail = detail;
        target.starts = try messageStarts(scratch, details, entry, detail);
        target.status_index = status_index;
        if (try commandStillRunning(scratch, entry)) target.background = detail;
        target.tries = retries.tries.get(entry_id) orelse 0;
        if (target.mcp_server.len == 0) if (detail) |record| if (try mcpResultServer(scratch, record)) |server| {
            target.mcp_server = server;
        };
        if (target.mcp_tool == null) if (detail) |record| if (record.mcp_server) |server| if (record.mcp_tool) |tool| {
            target.mcp_tool = .{ .server = server, .tool = tool };
        };
        try addSearchPath(scratch, target, detail);
        if (storyRowName(identity)) |name| try StoryTally.addLatest(&target.names, scratch, name);
        if (completedResolvedPath(detail)) |path| switch (identity.kind) {
            .read => if (std.mem.eql(u8, detail.?.tool_name, "read_file")) try setReadLink(&target.read_links, scratch, identity.key, path),
            .edit => target.resolved_path = path,
            else => {},
        };
        if (identity.kind == .edit) {
            const totals = diffTotalsOfPhrase(try entryStatus(scratch, entry) orelse "");
            target.diff.added +|= totals.added;
            target.diff.removed +|= totals.removed;
            if (try fileChangeOf(scratch, detail)) |change| if (std.mem.eql(u8, change.tool, "write_file")) {
                target.writes += 1;
            };
            try StoryTally.addDistinct(&target.named_paths, scratch, identity.alias);
        }
    }
    for (rows.items) |*row| {
        row.launch_command = sessionLaunchCommand(scratch, details, row.detail);
        if (row.detail) |record| if (isSessionCheck(scratch, record)) {
            row.turn_ended = turnEndedAfter(entries, row.status_index);
        };
    }
    return rows;
}

fn joinRepeatedRows(scratch: std.mem.Allocator, rows: *std.ArrayList(StoryRow)) !void {
    var firsts: std.StringHashMapUnmanaged(usize) = .empty;
    try firsts.ensureTotalCapacity(scratch, @intCast(rows.items.len));
    var kept: usize = 0;
    for (rows.items) |row| {
        if (try repeatKey(scratch, &row)) |key| {
            const first = try firsts.getOrPut(scratch, key);
            if (first.found_existing) {
                rows.items[first.value_ptr.*].joined_calls += row.count;
                continue;
            }
            first.value_ptr.* = kept;
        }
        rows.items[kept] = row;
        kept += 1;
    }
    rows.shrinkRetainingCapacity(kept);
}

const repeat_key_cols = std.math.maxInt(u16);

fn repeatKey(scratch: std.mem.Allocator, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    if (record.activity_kind == .subagent and !isSubagentMessage(scratch, record)) return null;
    switch (row.identity.kind) {
        .read, .more_output, .search, .fetch, .edit, .subagent_wait, .reopened => return null,
        .single => if (record.activity_kind == .command or joinsByArgument(record) or !storyHasArgs(record)) return null,
        else => {},
    }
    if (record.outcome != .completed or record.streaming or row.failures > 0 or row.tries > 1 or storyCallFailed(row.detail)) return null;
    if (row.web_search) |call| return (try webSearchRowText(scratch, call, .lone)).phrase;
    const body = (try storyRowText(scratch, row, .{}, repeat_key_cols)).body;
    return if (phraseShowsProgress(body)) null else body;
}

fn rowCalls(row: *const StoryRow) usize {
    return row.count + row.joined_calls;
}

fn joinedNote(scratch: std.mem.Allocator, row: *const StoryRow) ![]const u8 {
    if (row.joined_calls == 0) return "";
    const messages = isSubagentMessage(scratch, row.detail.?);
    return countNote(scratch, " · ", rowCalls(row), if (messages) " messages" else " calls");
}

fn isSubagentMessage(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .subagent or record.subagent_report) return false;
    return std.mem.eql(u8, storyArgString(scratch, record, "action") orelse "", "message");
}

fn sessionLaunchCommand(scratch: std.mem.Allocator, details: []const ToolDetailRecord, follow_up: ?*const ToolDetailRecord) ?[]const u8 {
    const record = follow_up orelse return null;
    if (!isSessionFollowUp(scratch, record)) return null;
    const display = record.command_display orelse return null;
    var index = details.len;
    while (index > 0) {
        index -= 1;
        const run = &details[index];
        if (run.entry_id >= record.entry_id or isSessionFollowUp(scratch, run)) continue;
        const run_display = run.command_display orelse continue;
        if (std.mem.eql(u8, run_display, display)) return storyCommandArg(scratch, run);
    }
    return null;
}

test "a session's row shortens the command its run sent, not the display folded onto one line" {
    const alloc = std.testing.allocator;
    const command =
        \\python3 - <<'EOF'
        \\s = open("/tmp/followup-unit.sh").read()
        \\old_wait = '''if mode == "old-wait-text":
        \\    p = "src/core/subagent/tool_host.zig"
        \\'''
        \\note = '''it's still running'''
        \\print(old_wait in s, note)
        \\EOF
    ;
    const folded = "python3 - <<'EOF' s = open(\"/tmp/followup-unit.sh\").read() old_wait = '''if mode == \"old-wait-text\": p = \"src/core/subagent/tool_host.zig\" ''' note = '''it's still running''' print(old_wait in s, note) EOF";
    const run_args = try alloc.print("{{\"action\":\"run\",\"command\":{f}}}", .{std.json.fmt(command, .{})});
    defer alloc.free(run_args);
    var run = storyCommandDetail(1, run_args, 0, null);
    run.command_process_presentation = null;
    run.command_display = @constCast(folded);
    const check: ToolDetailRecord = .{
        .entry_id = 2,
        .tool_name = @constCast("shell"),
        .activity_kind = .command,
        .arguments_json = @constCast("{\"action\":\"interact\",\"session_id\":\"shell-31\"}"),
        .command_display = @constCast(folded),
    };
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Waiting for " ++ folded ++ "\n", .class = .tool_status } },
    };
    const text = try groupTextForTest(alloc, &entries, &.{ run, check });
    defer alloc.free(text);
    errdefer std.debug.print("check:\n{s}\n", .{text});
    try std.testing.expectEqualStrings("● Waiting for python3", std.mem.trim(u8, text, "\n"));

    const alone = try groupTextForTest(alloc, &entries, &.{check});
    defer alloc.free(alone);
    errdefer std.debug.print("alone:\n{s}\n", .{alone});
    try std.testing.expectEqualStrings("● Waiting for python3", std.mem.trim(u8, alone, "\n"));
}

fn sessionRunRow(rows: []StoryRow, follow_up: *const ToolDetailRecord) ?*StoryRow {
    var index = rows.len;
    while (index > 0) {
        index -= 1;
        const row = &rows[index];
        if (row.identity.kind != .command and row.identity.kind != .commands) continue;
        if (row.session.len > 0) continue;
        const run = row.background orelse continue;
        if (follow_up.command_display) |shown| if (run.command_display) |run_shown| {
            if (!std.mem.eql(u8, shown, run_shown)) continue;
        };
        return row;
    }
    return null;
}

fn sharesStoryRow(row: StoryIdentity, identity: StoryIdentity) bool {
    if (row.kind != identity.kind) return false;
    return switch (identity.kind) {
        .read, .more_output, .reopened => true,
        .search => std.mem.eql(u8, storySearchTool(row.key), storySearchTool(identity.key)),
        .output_search => std.mem.eql(u8, outputSearchSource(row.key), outputSearchSource(identity.key)),
        .fetch => std.mem.eql(u8, fetchKeyHost(row.key), fetchKeyHost(identity.key)),
        else => std.mem.eql(u8, row.key, identity.key),
    };
}

const StoryRowText = struct {
    display: []const u8,
    body: []const u8,
    suffix: []const u8,
    reason: []const u8 = "",
    word_cut: ?usize = null,
    fewer_steps: []const []const u8 = &.{},
};

fn storyRowText(scratch: std.mem.Allocator, row: *const StoryRow, style: SummaryStyle, cols: u16) !StoryRowText {
    if (rowListsNames(row)) return nameListRowText(scratch, row, cols);
    if (row.identity.kind == .commands) {
        const own_label = try commandRowLabel(scratch, row.entry, row.detail) orelse "Ran ";
        const check_label = try checkRowPhrase(scratch, row, own_label) orelse own_label;
        const label = try combinedCommandRowLabel(scratch, check_label, row.combined.items);
        var steps = try combinedCommandSteps(scratch, row.combined.items);
        var display = try std.mem.concat(scratch, u8, &.{ label, try formatShortCommand(scratch, steps, style.text_style) });
        const note = try countNote(scratch, " · ", rowCalls(row), " calls");
        const budget: usize = if (cols > 4) cols - 4 else 1;
        while (steps.steps.len > 1 and display_width.visibleWidthIgnoringAnsi(display) + display_width.visibleWidthIgnoringAnsi(note) > budget) {
            steps.steps = steps.steps[1..];
            steps.earlier += 1;
            display = try std.mem.concat(scratch, u8, &.{ label, try formatShortCommand(scratch, steps, style.text_style) });
        }
        return .{ .display = try std.mem.concat(scratch, u8, &.{ display, note }), .body = display, .suffix = note };
    }
    const merged_read = row.identity.kind == .read and row.count > 1;
    const status_phrase = if (merged_read)
        try std.mem.concat(scratch, u8, &.{ "Read ", try terminalSafeText(scratch, row.identity.key) })
    else
        try entryStatus(scratch, row.entry) orelse if (row.detail) |record| record.tool_name else "tool activity";
    if (row.detail) |record| if (shellCallNeverRan(scratch, record)) {
        const command = storyCommandArg(scratch, record) orelse row.launch_command orelse record.command_display orelse record.tool_name;
        const short = try shortCommand(scratch, command) orelse try terminalSafeText(scratch, command);
        const phrase = try inFailureStyle(scratch, try std.mem.concat(scratch, u8, &.{ "Couldn't run ", short }), style);
        const reason = if (row.ends_turn) try neverRanReason(scratch, record) orelse "" else "";
        return .{ .display = phrase, .body = phrase, .suffix = "", .reason = reason };
    };
    if (row.detail) |record| if (try heldCommandRowText(scratch, status_phrase, record, row.launch_command, style)) |held| return held;
    if (try unrunMcpRowText(scratch, status_phrase, row)) |unrun| return unrun;
    const split_failure = splitFailedPhrase(status_phrase, row.detail);
    const raw_phrase = if (split_failure) |split| split.row else status_phrase;
    const reprojected_phrase = try reprojectTruncatedCommandPhrase(scratch, raw_phrase, row.detail) orelse raw_phrase;
    const full_phrase = try checkRowPhrase(scratch, row, reprojected_phrase) orelse reprojected_phrase;
    const agent_restyle = if (storyCallFailed(row.detail)) style.failure_style else style.text_style;
    const agent_phrase = if (row.detail) |record| if (try subagentRowPhraseParts(scratch, full_phrase, record, row.starts)) |parts|
        try parts.styled(scratch, agent_restyle)
    else
        null else null;
    const search_text: ?WebSearchRowText = if (row.web_search) |call| try webSearchRowText(scratch, call, row.web_search_form) else null;
    const named_phrase = if (search_text) |search|
        search.phrase
    else if (try savedReadRowPhrase(scratch, row)) |saved|
        saved
    else if (try fetchRowPhrase(scratch, full_phrase, row)) |fetch|
        fetch
    else if (try readRowPhrase(scratch, full_phrase, row, merged_read)) |read|
        read
    else if (try editRowPhrase(scratch, full_phrase, row)) |edit|
        edit
    else if (agent_phrase) |agent|
        agent
    else if (try mcpRowPhrase(scratch, full_phrase, row)) |mcp|
        mcp
    else if (try shortenCommandPhrase(scratch, full_phrase, row.detail, row.launch_command, style.text_style)) |short|
        short
    else
        try shownStatusPhrase(scratch, full_phrase, row.detail, style.text_style);
    const phrase = if (row.detail) |record| if (storyCallFailed(row.detail) and !isShellCommandCall(scratch, record))
        try inFailureStyle(scratch, try couldNotPhrase(scratch, named_phrase, record), style)
    else
        named_phrase else named_phrase;
    const says_why = if (row.detail) |record|
        isShellCommandCall(scratch, record) or record.activity_kind == .subagent or row.ends_turn
    else
        false;
    const reason = if (!says_why)
        ""
    else if (split_failure) |split|
        try storySafeLine(scratch, firstSentence(split.reason), story_reason_max_bytes)
    else
        try storyFailureReason(scratch, row.detail) orelse "";
    const many_folders = row.identity.kind == .search and row.search_paths.items.len > 1;
    const display = if (many_folders)
        try std.mem.concat(scratch, u8, &.{ phrase, " in ", try searchFolderNames(scratch, row.search_paths.items) })
    else
        phrase;
    const fewer_steps: []const []const u8 = if (reason.len > 0) try fewerStepPhrases(scratch, display, full_phrase, row, style.text_style) else &.{};
    if (row.received_messages > 0) {
        const note = try countNote(scratch, " · ", row.received_messages, pluralWord(row.received_messages, " message", " messages"));
        return .{ .display = try std.mem.concat(scratch, u8, &.{ display, note }), .body = display, .suffix = note, .reason = reason };
    }
    const passed_after_failing = row.failures > 0 and row.detail != null and
        row.detail.?.outcome != null and !storyCallFailed(row.detail);
    const suffix: []const u8 = if (row.joined_calls > 0) try joinedNote(scratch, row) else if (row.count < 2) (if (row.tries > 1) try countNote(scratch, " · ", row.tries, ordinalEnding(row.tries, " try")) else "") else switch (row.identity.kind) {
        .command => if (passed_after_failing)
            try countNote(scratch, try countNote(scratch, " ×", row.count, " · passed on the "), row.count, ordinalEnding(row.count, " run"))
        else
            try countNote(scratch, " ×", row.count, ""),
        .session => try countNote(scratch, " · ", row.count, " calls"),
        .mcp => try countNote(scratch, " ×", row.count, ""),
        .read, .more_output => try countNote(scratch, " · ", row.count, " parts"),
        .search => if (many_folders) "" else try countNote(scratch, " ×", row.count, ""),
        .output_search => try countNote(scratch, " ×", row.count, ""),
        .fetch => try countNote(scratch, " · ", row.count, " calls"),
        .edit => try countNote(scratch, " · ", row.count, if (row.writes == 0) " edits" else if (row.writes == row.count) " writes" else " changes"),
        .single, .subagent, .subagent_wait, .commands, .reopened => "",
    };
    const tail = if (search_text) |search| try std.mem.concat(scratch, u8, &.{ search.sites, suffix }) else suffix;
    return .{
        .display = if (tail.len == 0) display else try std.mem.concat(scratch, u8, &.{ display, tail }),
        .body = display,
        .suffix = tail,
        .reason = reason,
        .fewer_steps = fewer_steps,
        .word_cut = if (search_text) |search| search.words_start else null,
    };
}

test "a row of several commands counts its calls wherever it shows" {
    const alloc = std.testing.allocator;
    const commands = [_][]const u8{ "git status", "git diff", "ls", "cat notes.md", "rg retry", "sed -n 1p notes.md", "wc -l notes.md", "git status", "git diff", "git rev-parse HEAD", "head -5 notes.md", "git log -1" };
    var entries: [commands.len + 1]TranscriptEntry = undefined;
    var details: [commands.len + 1]ToolDetailRecord = undefined;
    var json_bufs: [commands.len][64]u8 = undefined;
    var status_bufs: [commands.len][64]u8 = undefined;
    entries[0] = .{ .raw_bytes = .{ .id = 1, .bytes = "● Read notes.md\n", .class = .tool_status } };
    details[0] = storyReadDetailForTest(1, "notes.md");
    for (commands, json_bufs[0..], status_bufs[0..], 1..) |command, *json_buf, *status_buf, index| {
        const id: u32 = @intCast(index + 1);
        entries[index] = .{ .raw_bytes = .{ .id = id, .bytes = try std.mem.print(status_buf, "● Ran {s}\n", .{command}), .class = .tool_status } };
        details[index] = storyCommandDetail(id, try std.mem.print(json_buf, "{{\"command\":\"{s}\"}}", .{command}), 0, null);
        details[index].command_display = @constCast(command);
    }
    const ran = "Ran +7, git rev-parse, head, git log · 12 calls";
    try expectLiveAndResumedRowsForTest(alloc, entries[1..], details[1..], "● " ++ ran ++ " ✓");
    {
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("under a header:\n{s}\n", .{text});
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, text, "\n"), "\n└ " ++ ran));
    }
    {
        var running_entries = entries;
        var running = details;
        running_entries[commands.len].raw_bytes.bytes = "● Running git log -1\n";
        running[commands.len].outcome = null;
        running[commands.len].command_process_presentation = null;
        try expectLiveAndResumedRowsForTest(alloc, running_entries[1..], running[1..], "● Running +7, git rev-parse, head, git log · 12 calls");
    }
    const Narrow = struct { cols: u16, want: []const u8 };
    for ([_]Narrow{
        .{ .cols = 40, .want = "● Ran +8, head, git log · 12 calls ✓" },
        .{ .cols = 30, .want = "● Ran +9, git log · 12 calls ✓" },
    }) |narrow| {
        const painted = try paintedGroupForTest(alloc, entries[1..], details[1..], narrow.cols);
        defer alloc.free(painted);
        const text = try visibleLinesForTest(alloc, painted, narrow.cols);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(narrow.want, std.mem.trim(u8, text, "\n"));
    }

    {
        const command = "git status && git diff && echo a && ls && pwd";
        const one = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Ran " ++ command ++ "\n", .class = .tool_status } }};
        var one_details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"command\":\"" ++ command ++ "\"}", 0, null)};
        one_details[0].command_display = @constCast(command);
        try expectLiveAndResumedRowsForTest(alloc, &one, &one_details, "● Ran git status, git diff, echo +2 more ✓");
    }

    {
        var first = storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"printf a\"}", 0, null);
        first.command_display = @constCast("printf a");
        var run = storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"sh loop.sh\"}", 0, "1 108\n");
        run.command_process_presentation = null;
        run.command_display = @constCast("sh loop.sh");
        var observe = storyCommandDetail(3, "{\"action\":\"interact\",\"session_id\":\"shell-9\"}", 0, null);
        observe.command_process_presentation = null;
        observe.command_display = @constCast("sh loop.sh");
        var stop = storyCommandDetail(4, "{\"action\":\"stop\",\"session_id\":\"shell-9\"}", 0, null);
        stop.command_display = @constCast("sh loop.sh");
        const session_entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran printf a\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Still running sh loop.sh\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Observed sh loop.sh\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 4, .bytes = "● Stopped sh loop.sh\n", .class = .tool_status } },
        };
        const session_details = [_]ToolDetailRecord{ first, run, observe, stop };
        const wants = [_][]const u8{ "● Still running printf, sh loop.sh · 2 calls", "● Waiting for printf, sh loop.sh · 3 calls", "● Stopped printf, sh loop.sh · 4 calls ✓" };
        for (wants, 2..) |want, count| try expectLiveAndResumedRowsForTest(alloc, session_entries[0..count], session_details[0..count], want);
    }

    {
        const steps = [_][]const u8{ "sed -n 1p a.ts", "grep -c x a.ts", "sed -n 2p b.ts", "grep -c y b.ts" };
        const said_again = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran sed -n 1p a.ts\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran grep -c x a.ts\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Read b.ts\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 4, .bytes = "● Ran sed -n 2p b.ts\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 5, .bytes = "● Ran grep -c y b.ts\n", .class = .tool_status } },
        };
        var said_details = [_]ToolDetailRecord{
            storyCommandDetail(1, "{\"command\":\"sed -n 1p a.ts\"}", 0, null),
            storyCommandDetail(2, "{\"command\":\"grep -c x a.ts\"}", 0, null),
            storyReadDetailForTest(3, "b.ts"),
            storyCommandDetail(4, "{\"command\":\"sed -n 2p b.ts\"}", 0, null),
            storyCommandDetail(5, "{\"command\":\"grep -c y b.ts\"}", 0, null),
        };
        for ([_]usize{ 0, 1, 3, 4 }, steps) |index, command| said_details[index].command_display = @constCast(command);
        const text = try groupTextForTest(alloc, &said_again, &said_details);
        defer alloc.free(text);
        errdefer std.debug.print("said again:\n{s}\n", .{text});
        var rows = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\n"), '\n');
        _ = rows.next();
        try std.testing.expectEqualStrings("├ Ran sed, grep · 4 calls", rows.next().?);
        try std.testing.expectEqualStrings("└ Read b.ts", rows.next().?);
        try std.testing.expect(rows.next() == null);
    }
}

fn countNote(scratch: std.mem.Allocator, before: []const u8, count: usize, after: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    writeCount(&out.writer, before, count, after) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn phraseShowsProgress(phrase: []const u8) bool {
    return std.mem.startsWith(u8, phrase, "Running ") or
        std.mem.startsWith(u8, phrase, still_running_label ++ " ") or
        std.mem.startsWith(u8, phrase, check_running_label ++ " ") or
        std.mem.startsWith(u8, phrase, check_waited_label ++ " ");
}

fn phraseNamesFailure(phrase: []const u8) bool {
    const labels = [_][]const u8{ "Exited ", "Failed", "Couldn't ", "Timed out", "Killed", "Denied", "Cancelled" };
    for (labels) |label| if (std.mem.startsWith(u8, phrase, label)) return true;
    return false;
}

fn ordinalEnding(number: usize, comptime word: []const u8) []const u8 {
    if (number % 100 >= 11 and number % 100 <= 13) return "th" ++ word;
    return switch (number % 10) {
        1 => "st" ++ word,
        2 => "nd" ++ word,
        3 => "rd" ++ word,
        else => "th" ++ word,
    };
}

fn storyOutputLines(scratch: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (findByte(text, '\n') != null) return text;
    if (std.mem.find(u8, text, "\\x0a") == null) return text;
    return std.mem.replaceOwned(u8, scratch, text, "\\x0a", "\n");
}

fn verdictLine(text: []const u8, programs: []const []const u8) ?[]const u8 {
    var named: ?[]const u8 = null;
    var reported: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        switch (failureWord(trimmed)) {
            .reports => return trimmed,
            .names => if (named == null) {
                named = trimmed;
            },
            .none => {},
        }
        if (programReports(trimmed, programs)) reported = trimmed;
    }
    return reported orelse named orelse lastListHeading(text) orelse lastNonEmptyLine(text);
}

const list_heading_min_lines = 2;

fn lastListHeading(text: []const u8) ?[]const u8 {
    var lines_after: usize = 0;
    var next_indented = false;
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const shown = shownLine(line) orelse continue;
        if (lines_after >= list_heading_min_lines and !next_indented) if (headingWords(line, shown)) |words| return words;
        if (std.mem.findScalar(u8, ".!?", line[shown.last]) != null) return null;
        lines_after += 1;
        next_indented = shown.indented;
    }
    return null;
}

const ShownLine = struct {
    indented: bool,
    code_like: bool,
    last: usize,
};

fn shownLine(line: []const u8) ?ShownLine {
    var shown: ShownLine = .{ .indented = false, .code_like = false, .last = 0 };
    var shows_text = false;
    var at_start = true;
    var index: usize = 0;
    while (index < line.len) {
        const byte = line[index];
        if (byte == 0x1b) {
            index = display_width.ansiSequenceEnd(line, index);
            continue;
        }
        if (at_start) shown.indented = byte == ' ' or byte == '\t';
        at_start = false;
        if (byte == '(' or byte == '=') shown.code_like = true;
        if (byte != ' ' and byte != '\t' and byte != '\r') {
            shown.last = index;
            shows_text = true;
        }
        index += 1;
    }
    return if (shows_text) shown else null;
}

fn headingWords(line: []const u8, shown: ShownLine) ?[]const u8 {
    if (line[shown.last] != ':' or shown.indented or shown.code_like) return null;
    const words = std.mem.trimEnd(u8, line[0..shown.last], " \t");
    return if (shownLine(words) == null) null else words;
}

const tracked_paths_output_for_test =
    \\staged: 58
    \\left over: 0
    \\Tracked personal paths found:
    \\src/core/workspace_trust/workspace_trust.zig:172:    try expectSessionOnly(scopeFor("/Users/example/", places));
    \\src/core/workspace_trust/workspace_trust.zig:175:    try expectSaved(scopeFor("/Users/example/code", places), "/Users/example/code");
    \\src/core/workspace_trust/workspace_trust.zig:179:    const places: Places = .{ .profile = "/Users/example/.fx" };
    \\src/core/workspace_trust/workspace_trust.zig:180:    try expectSessionOnly(scopeFor("/Users/example/.fx", places));
    \\src/core/workspace_trust/workspace_trust.zig:181:    try expectSessionOnly(scopeFor("/Users/example/.fx/sessions", places));
    \\src/core/workspace_trust/workspace_trust.zig:186:    try expectSaved(scopeFor("/Users/example/.fxx", .{ .profile = "/Users/example/.fx" }), "/Users/example/.fxx");
    \\src/core/workspace_trust/workspace_trust.zig:194:    const start = "/Users/example/Downloads/x";
    \\src/core/workspace_trust/workspace_trust.zig:199:    try std.testing.expectEqualStrings("/Users/example/code/r", keyFor("/Users/example/code/r/src", "/Users/example/code/r", places));
    \\src/core/workspace_trust/workspace_trust.zig:201:    try std.testing.expectEqualStrings("/Users/example", keyFor("/Users/example/x", "/Users/example", .{}));
    \\src/core/workspace_trust/workspace_trust.zig:208:    try std.testing.expectEqualStrings("/Users/example/.fx/x", keyFor("/Users/example/.fx/x", "/elsewhere/main", .{ .profile = "/Users/example/.fx" }));
    \\src/core/workspace_trust/workspace_trust.zig:209:    try std.testing.expectEqualStrings("/elsewhere/main", keyFor("/Users/example/code/r", "/elsewhere/main", home_places));
    \\src/core/workspace_trust/workspace_trust.zig:256:    try expectCover(.special_folder, coverFor("/Users/example/.fx", "/Users/example/.fx", .session_only, home_places));
    \\
;

test "a failed command that reports no error says the heading of the list it printed" {
    const programs = [_][]const u8{ "git", "echo", "check-public-surface.sh" };
    try std.testing.expectEqualStrings("Tracked personal paths found", verdictLine(tracked_paths_output_for_test, &programs).?);
    try std.testing.expectEqualStrings("Unused files", verdictLine("Missing files:\na.zig\nUnused files :\nb.zig\nc.zig", &.{}).?);
    try std.testing.expectEqualStrings("left over:", verdictLine("checked 3 files\nleft over:", &.{}).?);
    try std.testing.expectEqualStrings("Missing files", verdictLine("Missing files:\na.zig\nleft over:\n\n", &.{}).?);
    try std.testing.expectEqualStrings("done", verdictLine(":\na.zig\ndone", &.{}).?);
}

test "an error line, a program's own line, or a named failure comes before a list's heading" {
    try std.testing.expectEqualStrings("error: expected type", verdictLine("Changed files:\nsrc/a.zig\nerror: expected type\nsrc/b.zig", &.{}).?);
    try std.testing.expectEqualStrings("sed: 1: bad command", verdictLine("Matches:\na.txt\nsed: 1: bad command\nb.txt", &.{"sed"}).?);
    try std.testing.expectEqualStrings("2 tests failed", verdictLine("Slow tests:\nparse\n2 tests failed\nrender", &.{}).?);
}

test "a failed command's reason is a list's heading only for a list the output ends with, never for code, keys, or a summary" {
    const alloc = std.testing.allocator;
    const Probe = struct { output: []const u8, reason: []const u8 };
    for ([_]Probe{
        .{ .output = tracked_paths_output_for_test, .reason = "Tracked personal paths found" },
        .{ .output = "Checking files:\na.zig ok\nb.zig ok\n2 files need formatting.\n", .reason = "2 files need formatting." },
        .{ .output = "Downloading:\n100%\n", .reason = "100%" },
        .{ .output = "apiVersion: v1\nkind: Pod\nspec:\n  containers:\n  - name: app\n", .reason = "- name: app" },
        .{ .output = "def f():\n    if x:\n        return 1\n", .reason = "return 1" },
        .{ .output = "Usage: tool [options]\nOptions:\n  -h, --help     Show help\n  -v, --verbose  Print more\n", .reason = "-v, --verbose Print more" },
        .{ .output = "Problems:\n  src/a.zig\n  src/b.zig\n", .reason = "src/b.zig" },
        .{ .output = "Report\n  Totals:\na.zig 3\nb.zig 4\n", .reason = "b.zig 4" },
        .{ .output = "Matches (2):\nsrc/a.zig\nsrc/b.zig\n", .reason = "src/b.zig" },
        .{ .output = "total=2 files:\nsrc/a.zig\nsrc/b.zig\n", .reason = "src/b.zig" },
        .{ .output = "\x1b[1mProblems found:\x1b[0m\nsrc/a.zig:3: x\nsrc/b.zig:9: y\n", .reason = "Problems found" },
        .{ .output = "Problems found:\r\nsrc/a.zig\r\nsrc/b.zig\r\n", .reason = "Problems found" },
        .{ .output = "🚨 Problems found:\nsrc/a.zig\nsrc/b.zig\n", .reason = "🚨 Problems found" },
    }) |probe| {
        const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 sh check.sh\n", .class = .tool_status } }};
        var details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"sh check.sh\"}", 1, probe.output)};
        details[0].command_display = @constCast("sh check.sh");
        const want = try std.mem.concat(alloc, u8, &.{ "● Exited 1 sh check.sh · ", probe.reason });
        defer alloc.free(want);
        errdefer std.debug.print("output:\n{s}\n", .{probe.output});
        try expectLiveAndResumedRowsForTest(alloc, &entries, &details, want);
    }
}

const FailureWord = enum { none, names, reports };

fn failureWord(line: []const u8) FailureWord {
    var found: FailureWord = .none;
    for ([_][]const u8{ "error", "fail" }) |stem| {
        var start: usize = 0;
        while (start + stem.len <= line.len) : (start += 1) {
            if (!std.ascii.eqlIgnoreCase(line[start .. start + stem.len], stem)) continue;
            var end = start + stem.len;
            for ([_][]const u8{ "ures", "ure", "ing", "ed", "s" }) |ending| {
                if (end + ending.len <= line.len and std.ascii.eqlIgnoreCase(line[end .. end + ending.len], ending)) {
                    end += ending.len;
                    break;
                }
            }
            const before_ok = start == 0 or !isNameByte(line[start - 1]) or
                (std.ascii.isUpper(line[start]) and (std.ascii.isLower(line[start - 1]) or std.ascii.isDigit(line[start - 1])));
            const after_ok = end == line.len or (!isNameByte(line[end]) and
                !(line[end] == '.' and end + 1 < line.len and std.ascii.isAlphanumeric(line[end + 1])));
            if (!before_ok or !after_ok) continue;
            if (start == 0 or (end < line.len and line[end] == ':')) return .reports;
            found = .names;
        }
    }
    return found;
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn programReports(line: []const u8, programs: []const []const u8) bool {
    const colon = std.mem.findScalar(u8, line, ':') orelse return false;
    if (colon == 0 or colon + 1 >= line.len) return false;
    const speaker = line[0..colon];
    if (std.mem.findAny(u8, speaker, " \t") != null) return false;
    const name = std.Io.Dir.path.basenamePosix(speaker);
    for ([_][]const u8{ "sh", "bash", "zsh", "dash", "ksh" }) |shell| if (std.mem.eql(u8, name, shell)) return true;
    for (programs) |program| if (std.mem.eql(u8, name, program)) return true;
    return false;
}

fn commandPrograms(scratch: std.mem.Allocator, record: *const ToolDetailRecord) ![]const []const u8 {
    const command = storyCommandArg(scratch, record) orelse record.command_display orelse return &.{};
    var steps: std.ArrayList([]const u8) = .empty;
    var raw_steps: usize = 0;
    if (!try collectShortSteps(scratch, command, &steps, &raw_steps, 0)) return &.{};
    var programs: std.ArrayList([]const u8) = .empty;
    for (steps.items) |step| {
        const word = step[0 .. std.mem.findScalar(u8, step, ' ') orelse step.len];
        try programs.append(scratch, std.Io.Dir.path.basenamePosix(word));
    }
    return programs.items;
}

fn lastNonEmptyLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

fn firstNonEmptyLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

noinline fn storyCallFailed(detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    if (record.fallback_disposition != null) return false;
    const failed = if (record.outcome) |outcome| outcome == .failed else false;
    return failed or commandProcessFailed(record);
}

const SplitFailure = struct { row: []const u8, reason: []const u8 };

fn splitFailedPhrase(phrase: []const u8, detail: ?*const ToolDetailRecord) ?SplitFailure {
    const record = detail orelse return null;
    if (record.activity_kind == .command or !storyCallFailed(detail)) return null;
    const colon = std.mem.find(u8, phrase, ": ") orelse return null;
    if (std.mem.eql(u8, std.mem.trim(u8, phrase[0..colon], " "), "Failed")) return null;
    const reason = std.mem.trim(u8, phrase[colon + 2 ..], " ");
    if (reason.len == 0) return null;
    return .{ .row = phrase[0..colon], .reason = reason };
}

const story_reason_max_bytes = 160;

fn storyFailureReason(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) !?[]const u8 {
    const record = detail orelse return null;
    if (!storyCallFailed(detail)) return null;
    if (record.failure_reason) |reason| return try scratch.dupe(u8, reason);

    const is_command = record.activity_kind == .command;
    const line: ?[]const u8 = if (record.result) |result| blk: {
        const programs = if (is_command) try commandPrograms(scratch, record) else &.{};
        const plain_line = if (is_command) verdictLine(try storyOutputLines(scratch, result), programs) else firstNonEmptyLine(result);
        const fields = [_][]const u8{ "output_delta", "error", "message" };
        for (fields) |field_name| {
            const field = jsonObjectField(scratch, result, field_name) catch break :blk plain_line;
            if (field) |value| switch (value) {
                .string => |text| break :blk if (std.mem.eql(u8, field_name, "output_delta")) verdictLine(text, programs) else firstNonEmptyLine(text),
                else => {},
            };
        }
        break :blk null;
    } else null;
    const text = line orelse return null;
    const safe = try storySafeLine(scratch, if (is_command) commandMessage(text) else firstSentence(text), story_reason_max_bytes);
    return if (safe.len == 0) null else safe;
}

fn afterErrorLabel(line: []const u8) ?[]const u8 {
    for ([_][]const u8{ "error", "fatal" }) |label| {
        var start: usize = 0;
        while (start + label.len <= line.len) : (start += 1) {
            if (!std.ascii.eqlIgnoreCase(line[start .. start + label.len], label)) continue;
            if (start > 0 and !std.mem.endsWith(u8, line[0..start], ": ") and !std.mem.endsWith(u8, line[0..start], " - ")) continue;
            var end = start + label.len;
            if (end < line.len and line[end] == '[') {
                end = (std.mem.findScalarPos(u8, line, end, ']') orelse continue) + 1;
            } else if (end < line.len and line[end] == ' ') {
                var code_end = end + 1;
                while (code_end < line.len and isNameByte(line[code_end])) code_end += 1;
                if (code_end > end + 1 and std.mem.startsWith(u8, line[code_end..], ": ")) end = code_end;
            }
            if (!std.mem.startsWith(u8, line[end..], ": ")) continue;
            const message = std.mem.trimStart(u8, line[end + 2 ..], " \t");
            if (message.len > 0) return message;
        }
    }
    return null;
}

fn commandMessage(line: []const u8) []const u8 {
    var rest = std.mem.trim(u8, line, " \t");
    if (afterErrorLabel(rest)) |message| rest = message;
    while (std.mem.find(u8, rest, ": ")) |colon| {
        const prefix = rest[0..colon];
        if (prefix.len == 0 or std.mem.findAny(u8, prefix, " \t") != null) break;
        const after = std.mem.trimStart(u8, rest[colon + 2 ..], " \t");
        if (after.len == 0 or std.mem.findAny(u8, after, " \t") == null) break;
        rest = after;
    }
    return rest;
}

fn firstSentence(text: []const u8) []const u8 {
    var index: usize = 0;
    while (index + 1 < text.len) : (index += 1) {
        if ((text[index] == '.' or text[index] == '!' or text[index] == '?') and text[index + 1] == ' ') return text[0..index];
    }
    return std.mem.trimEnd(u8, text, ".");
}

fn couldNotPhrase(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord) ![]const u8 {
    const failed = "Failed ";
    if (!std.mem.startsWith(u8, phrase, failed) or phrase.len == failed.len) return phrase;
    const verb = failedVerb(scratch, record) orelse return phrase;
    const target = phrase[failed.len..];
    return std.mem.concat(scratch, u8, &.{ "Couldn't ", if (std.mem.eql(u8, target, record.tool_name)) "run" else verb, " ", target });
}

fn failedVerb(scratch: std.mem.Allocator, record: *const ToolDetailRecord) ?[]const u8 {
    const verbs = [_]struct { tool: []const u8, verb: []const u8 }{
        .{ .tool = "read_file", .verb = "read" },
        .{ .tool = "read_tool_result", .verb = "read" },
        .{ .tool = "write_file", .verb = "write" },
        .{ .tool = "edit_file", .verb = "edit" },
        .{ .tool = "glob_files", .verb = "match" },
        .{ .tool = "grep_files", .verb = "search" },
        .{ .tool = "web_fetch", .verb = "fetch" },
        .{ .tool = "web_search", .verb = "search" },
        .{ .tool = "vision", .verb = "inspect" },
        .{ .tool = "install_skill", .verb = "install" },
        .{ .tool = "ask_user_question", .verb = "ask" },
    };
    for (verbs) |entry| if (std.mem.eql(u8, record.tool_name, entry.tool)) return entry.verb;
    if (std.mem.eql(u8, record.tool_name, "subagent")) return null;
    if (toolbox.isCall(record.tool_name)) {
        for ([_][]const u8{ "open", "run", "search" }) |action| if (storyArgString(scratch, record, action) != null) return action;
        return "use";
    }
    return "run";
}

fn formatTurnRecap(scratch: std.mem.Allocator, tally: StoryTally) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    const w = &out.writer;
    const changed = tally.changedFiles();
    if (changed > 0) {
        try writeCount(w, "", changed, pluralWord(changed, " file changed", " files changed"));
        if (tally.diff.added > 0) try writeCount(w, " +", tally.diff.added, "");
        if (tally.diff.removed > 0) try writeCount(w, " -", tally.diff.removed, "");
        try w.writeAll(" · ");
    }
    if (tally.commands > 0) {
        try writeCount(w, "ran ", tally.commands, pluralWord(tally.commands, " command · ", " commands · "));
    }
    if (changed == 0 and tally.commands == 0 and tally.subagent_calls == 0 and tally.read_paths.items.len > 0) {
        const reads = tally.read_paths.items.len;
        try writeCount(w, "explored ", reads, pluralWord(reads, " file · ", " files · "));
    }
    const recap = out.written();
    if (recap.len > 0) recap[0] = std.ascii.toUpper(recap[0]);
    return recap;
}

fn turnSummaryTurnStart(entries: []const TranscriptEntry, summary_index: usize) usize {
    var turn_start = summary_index;
    while (turn_start > 0) {
        const boundary = switch (entries[turn_start - 1]) {
            .user_turn => true,
            .raw_bytes => |raw| raw.class == .turn_summary or raw.class == .turn_cancellation,
            else => false,
        };
        if (boundary) break;
        turn_start -= 1;
    }
    return turn_start;
}

fn computeTurnRecapText(
    scratch: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    summary_index: usize,
) ![]const u8 {
    const turn_start = turnSummaryTurnStart(entries, summary_index);
    var tally: StoryTally = .{};
    for (entries[turn_start..summary_index]) |entry| {
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (statusNamesAsk(entry, detail)) continue;
        try tally.observe(scratch, entry, detail);
    }
    return formatTurnRecap(scratch, tally);
}

pub fn computeTurnRecap(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
) !transcript_blocks.TurnRecap {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    var detail_indices: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (details, 0..) |detail, detail_index| {
        const result = try detail_indices.getOrPut(scratch, detail.entry_id);
        if (!result.found_existing) result.value_ptr.* = detail_index;
    }
    const recap = try computeTurnRecapText(scratch, entries, details, &detail_indices, entries.len);
    if (recap.len == 0) return .empty;
    return .{ .text = try alloc.dupe(u8, recap) };
}

fn recapTurnSummary(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    summary_index: usize,
    cols: u16,
) !?[]u8 {
    const raw = switch (entries[summary_index]) {
        .raw_bytes => |value| value,
        else => return null,
    };
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const recap = switch (raw.turn_recap) {
        .empty => return null,
        .text => |text| text,
        .uncomputed => try computeTurnRecapText(scratch, entries, details, detail_indices, summary_index),
    };
    if (recap.len == 0) return null;

    var insert_at: usize = 0;
    while (insert_at < raw.bytes.len) {
        if (skipSgrSequence(raw.bytes, &insert_at)) continue;
        if (raw.bytes[insert_at] != ' ') break;
        insert_at += 1;
    }
    const recapped = try std.mem.concat(scratch, u8, &.{ raw.bytes[0..insert_at], recap, raw.bytes[insert_at..] });
    if (display_width.visibleWidthIgnoringAnsi(std.mem.trimEnd(u8, recapped, "\n")) > cols) return null;
    return try alloc.dupe(u8, recapped);
}

const GroupBlock = struct {
    bytes: []u8,
    lines: []const transcript_blocks.LineProvenance,
};

fn formatGroupBlock(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    output_sources: *const OutputSources,
    summary: Summary,
    wait_messages: []const usize,
    counted_messages: []bool,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    cols: u16,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
) !GroupBlock {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    var lines: std.ArrayList(transcript_blocks.LineProvenance) = .empty;
    errdefer lines.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const header = try writeGroupBlock(alloc, scratch_state.allocator(), &out.writer, &lines, entries, status_indices, details, detail_indices, output_sources, summary, wait_messages, counted_messages, focused_entry_id, collapse_tool_calls, cols, style, styles);
    const bytes = if (collapse_tool_calls) try alloc.dupe(u8, header) else try out.toOwnedSlice();
    errdefer alloc.free(bytes);
    return .{ .bytes = bytes, .lines = try lines.toOwnedSlice(alloc) };
}

fn writeGroupBlock(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    out: *std.Io.Writer,
    lines: *std.ArrayList(transcript_blocks.LineProvenance),
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    output_sources: *const OutputSources,
    summary: Summary,
    wait_messages: []const usize,
    counted_messages: []bool,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    cols: u16,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
) ![]const u8 {
    const retries = try collectStoryRetries(scratch, entries, status_indices, details, detail_indices);
    var unshown: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var rows = try collectStoryRows(scratch, entries, status_indices, details, detail_indices, output_sources, focused_entry_id, &retries, &unshown);
    var search_sites: SearchSites = .{};
    try readWebSearches(scratch, rows.items, &search_sites);
    try joinRepeatedRows(scratch, &rows);
    if (rows.items.len == 0 and unshown.count() > 0) return "";
    var tally: StoryTally = .{ .search_sites = &search_sites };
    var focused_in_group = false;
    for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (statusNamesAsk(entry, detail)) continue;
        if (focused_entry_id == entry_id) focused_in_group = true;
        if (retries.fixed.contains(entry_id) or unshown.contains(entry_id)) continue;
        try tally.observe(scratch, entry, detail);
    }
    try tally.subagent_rows.note(scratch, rows.items);
    try countWaitMessages(scratch, entries, rows.items, wait_messages, counted_messages);
    for (rows.items) |*row| {
        if (!storyCallFailed(row.detail)) continue;
        row.ends_turn = callEndsTurn(entries, row.status_index);
        if (row.ends_turn and (!isShellCommandCall(scratch, row.detail.?) or shellCallNeverRan(scratch, row.detail.?))) tally.turn_ending_failures += 1;
    }
    var last_command_row: ?usize = null;
    for (rows.items, 0..) |*row, index| {
        if (row.detail) |record| if (isShellCommandCall(scratch, record)) {
            last_command_row = index;
        };
    }
    for (rows.items, 0..) |*row, index| {
        if (index != last_command_row and storyRowCallFailed(scratch, row.detail)) tally.earlier_command_failures += 1;
    }
    if (last_command_row) |index| {
        const row = &rows.items[index];
        tally.last_command_row_failed = storyRowCallFailed(scratch, row.detail) and !shellCallNeverRan(scratch, row.detail.?);
    }

    const lone = if (rows.items.len == 1) &rows.items[0] else null;
    const single_row: ?*const StoryRow = if (lone) |row|
        if (!focused_in_group and (!collapse_tool_calls or (row.identity.kind != .commands and !rowListsNames(row)))) row else null
    else
        null;
    const single_text: ?StoryRowText = if (single_row) |row| try storyRowText(scratch, row, style, cols) else null;

    const header = if (single_row) |row| blk: {
        const text = single_text.?;
        const succeeded_command = if (row.detail) |record|
            isShellCommandCall(scratch, record) and record.outcome == .completed and
                !storyCallFailed(row.detail) and !phraseNamesFailure(text.display) and
                !phraseShowsProgress(text.display)
        else
            false;
        const unnamed_failure = storyCallFailed(row.detail) and !phraseNamesFailure(text.display);
        const runner_note = try tally.mixedRunnerNote(scratch);
        var single_text_value = text;
        if (tally.isMixedRunner() and row.identity.kind == .command) {
            if (try commandRowLabel(scratch, row.entry, row.detail)) |row_label| {
                const base = baseCommandLabel(row_label);
                if (base.len < row_label.len) {
                    const strip_len = row_label.len - base.len;
                    const suffix_slice = row_label[base.len..];
                    if (std.mem.find(u8, single_text_value.body, suffix_slice)) |at| {
                        const stripped_body = try std.mem.concat(scratch, u8, &.{ single_text_value.body[0..at], single_text_value.body[at + strip_len ..] });
                        single_text_value.body = stripped_body;
                        single_text_value.display = if (single_text_value.suffix.len == 0) stripped_body else try std.mem.concat(scratch, u8, &.{ stripped_body, single_text_value.suffix });
                    }
                }
            }
        }
        const base_mark = if (succeeded_command) " ✓" else if (unnamed_failure) try std.mem.concat(scratch, u8, &.{ " ", try inFailureStyle(scratch, "✗", style) }) else "";
        const mark = if (runner_note.len > 0) try std.mem.concat(scratch, u8, &.{ runner_note, base_mark }) else base_mark;
        break :blk try applySummaryStyle(scratch, try clipStoryRow(scratch, "● ", row, &single_text_value, mark, cols, style), style);
    } else if (try formatStoryHeader(scratch, tally, summary, style, collapse_tool_calls)) |story|
        try applySummaryStyle(scratch, try clipStoryHeader(scratch, story, cols), style)
    else
        try formatGroupHeader(scratch, summary, cols, style);
    const header_entry_id = if (single_row) |row| row.entry_id else entries[status_indices[0]].id();
    try lines.append(alloc, .{ .entry = .{ .entry_id = header_entry_id, .entry_class = .tool_status, .projection_part = .group_header } });
    if (collapse_tool_calls) return header;
    try out.writeAll(header);

    const search_form = webSearchChildForm(rows.items, try headerNamesSearchSite(scratch, header, tally));
    if (single_row) |row| {
        try writeRowDetails(alloc, scratch, out, lines, row, "  ", cols, style);
    } else for (rows.items, 0..) |*row, row_index| {
        row.web_search_form = search_form;
        const text = try storyRowText(scratch, row, style, cols);
        const last_static_row = !focused_in_group and row_index + 1 == rows.items.len;
        const clipped = try clipStoryRow(scratch, if (last_static_row) "└ " else "├ ", row, &text, "", cols, style);
        try writeChildLine(alloc, out, lines, row.entry_id, style.text_style, clipped, childLineClose(style));
        try writeRowDetails(alloc, scratch, out, lines, row, if (last_static_row) "  " else "│ ", cols, style);
    }

    for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null) orelse continue;
        if (detail.outcome != .cancelled) continue;

        var shown = entry;
        const name = if (isShellCommandCall(scratch, detail) or isWaitAction(scratch, detail)) "" else try cancelledCallName(scratch, rows.items, entry_id);
        if (name) |shown_name| if (try cancelledNotice(scratch, entry.raw_bytes.bytes, shown_name)) |notice| {
            shown.raw_bytes.bytes = notice;
        };
        const terminal = try transcript_blocks.renderEntryToBlock(scratch, shown, cols, styles);
        if (terminal.bytes.len > 0) {
            try lines.append(alloc, .block_separator);
            const count = std.mem.count(u8, std.mem.trimEnd(u8, terminal.bytes, "\n"), "\n") + 1;
            try lines.appendNTimes(alloc, .{ .entry = .{ .entry_id = entry_id, .entry_class = .tool_status, .projection_part = .group_cancel } }, count);
            try out.writeAll("\n\n");
            try out.writeAll(terminal.bytes);
        }
        terminal.deinit(scratch);
    }
    return header;
}

fn cancelledCallName(scratch: std.mem.Allocator, rows: []const StoryRow, entry_id: u32) !?[]const u8 {
    const row = for (rows) |*candidate| {
        if (candidate.entry_id == entry_id) break candidate;
    } else return null;
    const phrase = try savedReadRowPhrase(scratch, row) orelse named: {
        const status = try entryStatus(scratch, row.entry) orelse return null;
        break :named try fetchRowPhrase(scratch, status, row) orelse
            try mcpRowPhrase(scratch, status, row) orelse
            return null;
    };
    return withoutPrefix(phrase, cancelled_label ++ " ");
}

fn clipStoryRow(scratch: std.mem.Allocator, lead: []const u8, row: *const StoryRow, text: *const StoryRowText, mark: []const u8, cols: u16, style: SummaryStyle) ![]const u8 {
    if (text.reason.len == 0) return clipStoryPhrase(scratch, lead, row, text, mark, cols, style);
    const mark_width = display_width.visibleWidthIgnoringAnsi(mark);
    if (cols <= mark_width * 2) return clipStoryPhrase(scratch, lead, row, text, mark, cols, style);
    const phrase_cols: u16 = @intCast(cols - mark_width);
    const separator = " · ";
    const separator_width = display_width.visibleWidthIgnoringAnsi(separator);
    const reason_width = display_width.visibleWidthIgnoringAnsi(text.reason);
    const all_steps = try clipStoryPhrase(scratch, lead, row, text, "", phrase_cols, style);
    var phrase = all_steps;
    var fewer = text.*;
    for (text.fewer_steps) |body| {
        if (display_width.visibleWidthIgnoringAnsi(phrase) + mark_width + separator_width + reason_width <= cols) break;
        fewer.body = body;
        phrase = try clipStoryPhrase(scratch, lead, row, &fewer, "", phrase_cols, style);
    }
    const used = display_width.visibleWidthIgnoringAnsi(phrase) + mark_width;
    if (used + separator_width + story_reason_min_cols > cols) return std.mem.concat(scratch, u8, &.{ all_steps, mark });
    const reason = try clipSummary(scratch, text.reason, @intCast(cols - used - separator_width));
    return std.mem.concat(scratch, u8, &.{ phrase, style.text_style, separator, try inFailureStyle(scratch, reason, style), mark });
}

const story_reason_min_cols = 8;

test "a failed command's reason takes the row's free width, and its steps make room for it first" {
    const alloc = std.testing.allocator;
    const command = "cd /Users/example/fx && git add -- src/a.zig src/b.zig && echo \"staged: $(git diff --cached --name-only | wc -l | tr -d ' ')\" && echo \"left over: $(git status --porcelain | grep -v '^[AM] ' | wc -l | tr -d ' ')\" && ./scripts/check-public-surface.sh && echo public-surface-ok && ./scripts/check-workspace-trust-boundary.sh && echo boundary-ok && zig fmt --check src/ && echo fmt-ok && python3 -m scripts.check_cli_shape";
    const arguments = try std.json.Stringify.valueAlloc(alloc, .{ .action = "run", .command = command }, .{});
    defer alloc.free(arguments);
    const result = try std.json.Stringify.valueAlloc(alloc, .{ .state = "completed", .exit_code = 1, .output_delta = tracked_paths_output_for_test }, .{});
    defer alloc.free(result);
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 " ++ command ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read notes.md\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{ storyCommandDetail(1, arguments, 1, result), storyReadDetailForTest(2, "notes.md") };
    details[0].command_display = @constCast(command);
    const whole = "├ Exited 1 git add, echo, check-public-surface.sh +6 more · Tracked personal paths found";
    const Width = struct { cols: u16, row: []const u8 };
    for ([_]Width{
        .{ .cols = 200, .row = whole },
        .{ .cols = 120, .row = whole },
        .{ .cols = 80, .row = "├ Exited 1 git add, echo +7 more · Tracked personal paths found" },
        .{ .cols = 50, .row = "├ Exited 1 git add +8 more · Tracked personal pat…" },
        .{ .cols = 37, .row = "├ Exited 1 git add +8 more · Tracked…" },
        .{ .cols = 36, .row = "├ Exited 1 git add, echo, check-pub…" },
        .{ .cols = 30, .row = "├ Exited 1 git add, echo, che…" },
    }) |width| {
        for ([_]bool{ true, false }) |live| {
            var shown = details;
            if (live) for (&shown) |*detail| {
                detail.presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 };
            };
            const painted = try paintedGroupForTest(alloc, &entries, &shown, width.cols);
            defer alloc.free(painted);
            const text = try visibleLinesForTest(alloc, painted, width.cols);
            defer alloc.free(text);
            errdefer std.debug.print("{d} columns, live {}:\n{s}\n", .{ width.cols, live, text });
            var lines = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\n"), '\n');
            _ = lines.next();
            try std.testing.expectEqualStrings(width.row, lines.next().?);
            try std.testing.expectEqualStrings("└ Read notes.md", lines.next().?);
        }
    }
}

test "a failed command's reason of wide and combining characters clips at the edge without splitting one" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 sh check.sh paths\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "  2s", .class = .turn_summary } },
    };
    var details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"sh check.sh paths\"}", 1, "Cafe\u{301} 找到的路径:\na.zig\nb.zig")};
    details[0].command_display = @constCast("sh check.sh paths");
    const Width = struct { cols: u16, row: []const u8 };
    for ([_]Width{
        .{ .cols = 46, .row = "● Exited 1 sh check.sh paths · Cafe\u{301} 找到的路径" },
        .{ .cols = 40, .row = "● Exited 1 sh check.sh paths · Cafe\u{301} 找…" },
    }) |width| {
        const painted = try paintedGroupForTest(alloc, &entries, &details, width.cols);
        defer alloc.free(painted);
        const text = try visibleLinesForTest(alloc, painted, width.cols);
        defer alloc.free(text);
        errdefer std.debug.print("{d} columns:\n{s}\n", .{ width.cols, text });
        try std.testing.expectEqualStrings(width.row, firstLineForTest(text));
    }
}

fn clipStoryPhrase(scratch: std.mem.Allocator, lead: []const u8, row: *const StoryRow, text: *const StoryRowText, mark: []const u8, cols: u16, style: SummaryStyle) ![]const u8 {
    const tail = try std.mem.concat(scratch, u8, &.{ text.suffix, mark });
    if (text.word_cut) |words_start| return clipAtWordEnd(scratch, lead, text.body, words_start, tail, cols, style.text_style);
    if (!try entryShowsDiffStats(scratch, row.detail))
        return clipKeepingTail(scratch, try std.mem.concat(scratch, u8, &.{ lead, text.body }), tail, cols, style.text_style);
    const tail_width = display_width.visibleWidthIgnoringAnsi(tail);
    const phrase_cols: u16 = if (cols > tail_width * 2) @intCast(cols - tail_width) else cols;
    const clipped_phrase = try clipKeepingDiffStats(scratch, try std.mem.concat(scratch, u8, &.{ lead, text.body }), phrase_cols);
    const accented = try accentTrailingDiffStats(scratch, clipped_phrase, style.text_style);
    return if (phrase_cols == cols or tail.len == 0) accented else try std.mem.concat(scratch, u8, &.{ accented, style.text_style, tail });
}

fn callEndsTurn(entries: []const TranscriptEntry, status_index: usize) bool {
    for (entries[status_index + 1 ..]) |entry| {
        if (toolStatusEntryId(entry) != null) return false;
        switch (entry) {
            .raw_bytes => |raw| if (raw.class == .turn_summary or raw.class == .turn_cancellation) return true,
            else => {},
        }
    }
    return false;
}

fn writeRowDetails(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    writer: *std.Io.Writer,
    lines: *std.ArrayList(transcript_blocks.LineProvenance),
    row: *const StoryRow,
    indent: []const u8,
    cols: u16,
    style: SummaryStyle,
) !void {
    if (subagentStatusContinuation(row.entry, row.detail)) |continuation| {
        const clipped_continuation = try clipSummary(scratch, try std.mem.concat(scratch, u8, &.{ indent, continuation }), cols);
        try writeChildLine(alloc, writer, lines, row.entry_id, style.text_style, clipped_continuation, childLineClose(style));
    }
    for (row.notices.items) |notice| {
        const safe_notice = try terminalSafeText(scratch, notice);
        const clipped_notice = try clipSummary(scratch, try std.mem.concat(scratch, u8, &.{ indent, "├ ", safe_notice }), cols);
        try writeChildLine(alloc, writer, lines, row.entry_id, style.text_style, clipped_notice, childLineClose(style));
    }
}

fn childLineClose(style: SummaryStyle) []const u8 {
    return if (style.text_style.len > 0) style.reset_style else "";
}

fn writeChildLine(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    lines: *std.ArrayList(transcript_blocks.LineProvenance),
    entry_id: u32,
    open: []const u8,
    text: []const u8,
    close: []const u8,
) !void {
    try lines.append(alloc, .{ .entry = .{ .entry_id = entry_id, .entry_class = .tool_status, .projection_part = .group_child } });
    try writer.writeByte('\n');
    try writer.writeAll(open);
    try writer.writeAll(text);
    try writer.writeAll(close);
}

const min_reclip_tail_bytes = 16;

fn commandTailMatch(text: []const u8, base: []const u8) ?[]const u8 {
    var len: usize = @min(text.len, base.len);
    while (len >= min_reclip_tail_bytes) : (len -= 1) {
        const tail = text[text.len - len ..];
        if (std.mem.startsWith(u8, base, tail)) return tail;
    }
    return null;
}

fn reprojectTruncatedCommandPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
) !?[]const u8 {
    const record = detail orelse return null;
    if (!std.mem.endsWith(u8, phrase, "...")) return null;
    const command = record.command_display orelse return null;
    if (command.len == 0) return null;
    const body = phrase[0 .. phrase.len - "...".len];
    const tail = commandTailMatch(body, command) orelse return null;
    const label = body[0 .. body.len - tail.len];
    if (label.len == 0 or label[label.len - 1] != ' ') return null;
    return try std.mem.concat(scratch, u8, &.{ label, command });
}

const short_command_max_len = 60;

const WordRoles = packed struct(u16) {
    shell_setup: bool = false,
    leading_keyword: bool = false,
    step_keyword: bool = false,
    wrapper: bool = false,
    output_filter: bool = false,
    plain: bool = false,
    shell: bool = false,
    interpreter: bool = false,
    command_operator: bool = false,
    redirection: bool = false,
    _pad: u6 = 0,
};

const word_roles_lists = .{
    .{ "shell_setup", shell_setup_programs },
    .{ "leading_keyword", leading_keywords },
    .{ "step_keyword", step_keywords },
    .{ "wrapper", wrapper_programs },
    .{ "output_filter", output_filter_programs },
    .{ "plain", plain_programs },
    .{ "shell", shell_programs },
    .{ "interpreter", interpreter_programs },
    .{ "command_operator", command_lex.control_operators },
    .{ "redirection", command_lex.redirection_operators },
};

const word_roles_meta = blk: {
    @setEvalBranchQuota(200_000);
    var words: [256][]const u8 = undefined;
    var count: usize = 0;
    var max_len: usize = 0;
    var total_bytes: usize = 0;
    for (word_roles_lists) |list| {
        for (list[1]) |word| {
            const seen = for (words[0..count]) |known| {
                if (std.mem.eql(u8, known, word)) break true;
            } else false;
            if (!seen) {
                words[count] = word;
                count += 1;
                if (word.len > max_len) max_len = word.len;
                total_bytes += word.len + 2;
            }
        }
    }
    break :blk .{ .max_len = max_len, .total_bytes = total_bytes };
};

const WordRolesTable = struct {
    offsets: [word_roles_meta.max_len + 2]u16,
    bytes: [word_roles_meta.total_bytes]u8,
};

const word_roles_table: WordRolesTable = blk: {
    @setEvalBranchQuota(200_000);
    var words: [256][]const u8 = undefined;
    var roles: [256]WordRoles = undefined;
    var count: usize = 0;
    for (word_roles_lists) |list| {
        for (list[1]) |word| {
            const index = for (words[0..count], 0..) |known, at| {
                if (std.mem.eql(u8, known, word)) break at;
            } else added: {
                words[count] = word;
                roles[count] = .{};
                count += 1;
                break :added count - 1;
            };
            @field(roles[index], list[0]) = true;
        }
    }
    var table: WordRolesTable = undefined;
    var pos: usize = 0;
    for (0..word_roles_meta.max_len + 1) |len| {
        table.offsets[len] = @intCast(pos);
        for (words[0..count], roles[0..count]) |w, role| {
            if (w.len != len) continue;
            @memcpy(table.bytes[pos..][0..len], w);
            pos += len;
            std.mem.writeInt(u16, table.bytes[pos..][0..2], @bitCast(role), .little);
            pos += 2;
        }
    }
    table.offsets[word_roles_meta.max_len + 1] = @intCast(pos);
    break :blk table;
};

noinline fn wordRoles(word: []const u8) WordRoles {
    if (word.len == 0 or word.len > word_roles_meta.max_len) return .{};
    const stride = word.len + 2;
    var pos: usize = word_roles_table.offsets[word.len];
    const end: usize = word_roles_table.offsets[word.len + 1];
    while (pos < end) : (pos += stride) {
        if (std.mem.eql(u8, word_roles_table.bytes[pos..][0..word.len], word)) {
            return @bitCast(std.mem.readInt(u16, word_roles_table.bytes[pos + word.len ..][0..2], .little));
        }
    }
    return .{};
}

const shell_setup_programs = [_][]const u8{
    "cd",     "pushd", "popd",  "export",   "set",    "unset",
    "source", ".",     "true",  ":",        "exit",   "wait",
    "trap",   "shopt", "alias", "ulimit",   "umask",  "[",
    "[[",     "test",  "break", "continue", "return",
};

const leading_keywords = [_][]const u8{
    "if", "then", "else", "elif", "do", "while", "until", "!",
};

const step_keywords = [_][]const u8{
    "for", "select", "case", "esac", "done", "fi", "in", "function",
};

const wrapper_programs = [_][]const u8{
    "sudo", "time",    "nohup", "exec",    "command",
    "env",  "builtin", "nice",  "timeout",
};

const output_filter_programs = [_][]const u8{
    "head",   "tail", "grep", "rg",   "egrep", "fgrep",
    "jq",     "sed",  "awk",  "sort", "uniq",  "wc",
    "cut",    "tr",   "tee",  "less", "more",  "cat",
    "column", "fold", "nl",
};

const plain_programs = [_][]const u8{
    "echo",     "printf",   "cat",   "ls",    "grep",     "rg",
    "find",     "fd",       "sed",   "awk",   "head",     "tail",
    "sleep",    "rm",       "cp",    "mv",    "mkdir",    "rmdir",
    "touch",    "chmod",    "chown", "ln",    "wc",       "sort",
    "uniq",     "cut",      "tr",    "tee",   "xargs",    "which",
    "test",     "pwd",      "date",  "curl",  "wget",     "jq",
    "diff",     "stat",     "du",    "df",    "ps",       "kill",
    "pkill",    "pgrep",    "open",  "tar",   "unzip",    "zip",
    "ssh",      "scp",      "rsync", "file",  "basename", "dirname",
    "realpath", "readlink", "seq",   "watch", "uname",    "whoami",
};

const shell_programs = [_][]const u8{
    "sh", "bash", "zsh", "dash", "ksh",
};

const short_command_max_depth = 2;

const short_text_max_depth = 16;

const interpreter_programs = [_][]const u8{
    "sh",      "bash", "zsh", "dash", "fish", "python",
    "python3", "node", "bun", "deno", "ruby", "perl",
    "php",     "tsx",
};

const ShortStep = struct {
    program: []const u8 = "",
    program_roles: WordRoles = .{},
    words: [2][]const u8 = .{ "", "" },
    word_count: usize = 0,
    closed: bool = false,
    after_wrapper: bool = false,
    wrapper: []const u8 = "",
    skip_next: bool = false,
    after_pipe: bool = false,
    dropped: bool = false,
    script_flag: bool = false,
    inline_script: ?[]const u8 = null,
    start: ?usize = null,
};

fn isWordToken(token: command_lex.ArgvToken) bool {
    if (token.quoted or token.value.len == 0) return false;
    if (!std.ascii.isLower(token.value[0])) return false;
    for (token.value) |byte| {
        if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-' or byte == '_' or byte == ':')) return false;
    }
    return true;
}

fn looksLikeWrapperArgument(value: []const u8) bool {
    if (value.len == 0) return false;
    if (value[0] == '-') return true;
    if (!std.ascii.isDigit(value[0])) return false;
    for (value) |byte| if (!(std.ascii.isDigit(byte) or byte == '.' or std.ascii.isLower(byte))) return false;
    return true;
}

fn shortProgramName(value: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, value, '/') orelse return value;
    if (std.mem.startsWith(u8, value, "./") and slash == 1) return value;
    return value[slash + 1 ..];
}

fn addShortToken(step: *ShortStep, token: command_lex.ArgvToken, roles: WordRoles) void {
    const value = token.value;
    if (step.program.len == 0) {
        if (step.skip_next) {
            step.skip_next = false;
            return;
        }
        if (command_lex.is_safe_env_assignment(value) or isEnvAssignment(value)) return;
        if (!token.quoted and std.mem.eql(u8, value, "$")) return;
        if (step.after_wrapper and looksLikeWrapperArgument(value)) {
            step.skip_next = std.mem.eql(u8, step.wrapper, "env") and isEnvValueOption(value);
            return;
        }
        if (roles.wrapper) {
            step.after_wrapper = true;
            step.wrapper = value;
            return;
        }
        if (!token.quoted and roles.leading_keyword) return;
        if (!token.quoted and roles.step_keyword) {
            step.program = value;
            step.dropped = true;
            step.closed = true;
            return;
        }
        step.program = shortProgramName(value);
        step.program_roles = wordRoles(step.program);
        if (step.program_roles.plain) step.closed = true;
        return;
    }
    if (step.closed) return;
    if (step.script_flag) {
        step.inline_script = value;
        step.closed = true;
        return;
    }
    if (step.word_count == 0 and step.program_roles.shell and !token.quoted and
        value.len > 1 and value[0] == '-' and value[1] != '-' and findByte(value, 'c') != null)
    {
        step.script_flag = true;
        return;
    }
    if (step.skip_next) {
        step.skip_next = false;
        return;
    }
    if (step.word_count == 0 and std.mem.eql(u8, step.program, "git") and token.value.len > 0 and value[0] == '-') {
        step.skip_next = std.mem.eql(u8, value, "-C") or std.mem.eql(u8, value, "-c");
        return;
    }
    if (isWordToken(token)) {
        step.words[step.word_count] = value;
        step.word_count += 1;
        if (step.word_count == step.words.len) step.closed = true;
        return;
    }
    if (step.word_count == 0 and step.program_roles.interpreter and value.len > 0 and value[0] != '-') {
        step.words[0] = shortProgramName(value);
        if (std.mem.startsWith(u8, step.words[0], "./")) step.words[0] = step.words[0][2..];
        step.word_count = 1;
    }
    step.closed = true;
}

fn isEnvAssignment(value: []const u8) bool {
    const eq = findByte(value, '=') orelse return false;
    const name = if (eq > 0 and value[eq - 1] == '+') value[0 .. eq - 1] else value[0..eq];
    if (name.len == 0) return false;
    for (name) |byte| if (!(byte == '_' or std.ascii.isAlphanumeric(byte))) return false;
    return true;
}

fn isEnvValueOption(value: []const u8) bool {
    const options = [_][]const u8{ "-u", "--unset", "-C", "--chdir" };
    for (options) |option| if (std.mem.eql(u8, value, option)) return true;
    return false;
}

fn variableProgram(scope: *const ShortScope, word: []const u8) ?[]const u8 {
    if (word.len < 2 or word[0] != '$') return null;
    const value = scope.variable(word[1..]) orelse return null;
    const program = shortProgramName(value);
    return if (program.len > 0 and program[0] != '$') value else null;
}

const ShortStepError = std.mem.Allocator.Error || std.Io.Writer.Error;

fn finishShortStep(
    scratch: std.mem.Allocator,
    steps: *std.ArrayList([]const u8),
    raw_steps: *usize,
    step: ShortStep,
    depth: usize,
    scope: *const ShortScope,
    substitutions: *ShortSubstitutions,
    end: usize,
) ShortStepError!void {
    const sets_only = step.program.len == 0 and !step.after_wrapper;
    const loop_list = std.mem.eql(u8, step.program, "for") or std.mem.eql(u8, step.program, "select");
    const own = substitutions.take(step.start, end);
    if ((sets_only or loop_list) and depth < short_command_max_depth) {
        for (own) |substitution| _ = try collectScopedSteps(scratch, substitution.script, steps, raw_steps, depth + 1, scope);
    }
    if (sets_only) return;
    if (step.inline_script) |script| if (depth < short_command_max_depth) {
        const before = steps.items.len;
        if (try collectScopedSteps(scratch, script, steps, raw_steps, depth + 1, scope) and steps.items.len > before) return;
    };
    raw_steps.* += 1;
    if (step.dropped or step.program.len == 0 or step.program_roles.shell_setup) return;
    if (scope.defines(step.program)) return;
    if (step.after_pipe and step.program_roles.output_filter) return;
    try steps.append(scratch, try std.mem.concat(scratch, u8, &.{
        step.program,
        if (step.word_count > 0) " " else "",
        step.words[0],
        if (step.word_count > 1) " " else "",
        step.words[1],
    }));
}

fn expansionClose(command: []const u8, tokens: []const command_lex.ArgvToken, index: usize) ?u8 {
    const token = tokens[index];
    if (token.quoted or token.value.len != 1) return null;
    const after_dollar = token.start > 0 and command[token.start - 1] == '$';
    return switch (token.value[0]) {
        '(' => if (after_dollar) ')' else null,
        '{' => if (after_dollar or (token.end < command.len and !command_lex.is_whitespace(command[token.end]))) '}' else null,
        else => null,
    };
}

fn isFunctionParens(tokens: []const command_lex.ArgvToken, index: usize) bool {
    if (index + 1 >= tokens.len) return false;
    const open = tokens[index];
    const close = tokens[index + 1];
    return !open.quoted and !close.quoted and std.mem.eql(u8, open.value, "(") and std.mem.eql(u8, close.value, ")");
}

fn isRedirectionFd(tokens: []const command_lex.ArgvToken, index: usize) bool {
    const token = tokens[index];
    if (token.quoted or token.value.len == 0 or index + 1 >= tokens.len) return false;
    for (token.value) |byte| if (!std.ascii.isDigit(byte)) return false;
    const next = tokens[index + 1];
    return !next.quoted and next.start == token.end and wordRoles(next.value).redirection;
}

fn expansionOpen(close: u8) u8 {
    return if (close == ')') '(' else '{';
}

fn gapHasNewline(command: []const u8, from: usize, to: usize) bool {
    if (from >= to) return false;
    return findByte(command[from..to], '\n') != null;
}

const ShortCommand = struct {
    steps: []const []const u8,
    more: usize,
    earlier: usize = 0,
};

const short_command_max_steps = 3;

fn shortCommand(scratch: std.mem.Allocator, command: []const u8) !?[]const u8 {
    const short = try shortCommandSteps(scratch, command, command) orelse return null;
    return try formatShortCommand(scratch, short, null);
}

fn formatShortCommand(scratch: std.mem.Allocator, short: ShortCommand, base_style: ?[]const u8) ![]const u8 {
    const profile = if (base_style != null) code_highlight_languages.resolve("sh") else null;
    const variant: code_highlight.Theme = if (shared_theme.current().light) .light else .dark;
    var out: std.Io.Writer.Allocating = .init(scratch);
    if (short.earlier > 0) try writeCount(&out.writer, "+", short.earlier, ", ");
    for (short.steps, 0..) |step, position| {
        if (position > 0) try out.writer.writeAll(", ");
        const safe = try terminalSafeText(scratch, step);
        if (profile) |shell| {
            const style = base_style.?;
            try out.writer.writeAll(try code_highlight.highlight(scratch, safe, shell, variant, if (style.len > 0) style else null));
        } else try out.writer.writeAll(safe);
    }
    if (short.more > 0) try writeCount(&out.writer, " +", short.more, " more");
    return out.written();
}

fn shortCommandSteps(scratch: std.mem.Allocator, command: []const u8, shown_text: []const u8) !?ShortCommand {
    var steps: std.ArrayList([]const u8) = .empty;
    var raw_steps: usize = 0;
    const lexed = try collectShortSteps(scratch, command, &steps, &raw_steps, 0);
    const lexable = try shortText(scratch, command);
    var shown: std.ArrayList([]const u8) = .empty;
    for (steps.items) |text| {
        if (shown.items.len > 0 and std.mem.eql(u8, shown.items[shown.items.len - 1], text)) continue;
        try shown.append(scratch, text);
    }
    if (lexed and raw_steps == 1 and shown_text.len <= short_command_max_len and !lexable.here_document) return null;
    if (!lexed or shown.items.len == 0) {
        const name = try scratch.alloc([]const u8, 1);
        name[0] = unnamedCommandName(lexable.text);
        return .{ .steps = name, .more = 0 };
    }
    if (shown.items.len == 1 and (std.mem.eql(u8, shown.items[0], command) or std.mem.eql(u8, shown.items[0], shown_text))) return null;
    const kept = @min(shown.items.len, short_command_max_steps);
    return .{ .steps = shown.items[0..kept], .more = shown.items.len - kept };
}

const unnamed_command = "command";

fn unnamedCommandName(text: []const u8) []const u8 {
    var words = std.mem.tokenizeAny(u8, text, command_lex.word_delimiters ++ "{}");
    while (words.next()) |word| {
        const roles = wordRoles(word);
        if (isEnvAssignment(word) or roles.leading_keyword or roles.wrapper) continue;
        if (word[0] == '\'' or word[0] == '"' or word[0] == '$' or word[0] == '-') continue;
        return shortProgramName(word);
    }
    return unnamed_command;
}

fn collectShortSteps(
    scratch: std.mem.Allocator,
    command: []const u8,
    steps: *std.ArrayList([]const u8),
    raw_steps: *usize,
    depth: usize,
) ShortStepError!bool {
    return collectScopedSteps(scratch, command, steps, raw_steps, depth, null);
}

const ShortScope = struct {
    defined: std.StringHashMapUnmanaged(void) = .empty,
    variables: std.StringHashMapUnmanaged([]const u8) = .empty,
    outer: ?*const ShortScope = null,

    fn defines(self: *const ShortScope, name: []const u8) bool {
        var scope: ?*const ShortScope = self;
        while (scope) |current| {
            if (current.defined.contains(name)) return true;
            scope = current.outer;
        }
        return false;
    }

    fn variable(self: *const ShortScope, name: []const u8) ?[]const u8 {
        var scope: ?*const ShortScope = self;
        while (scope) |current| {
            if (current.variables.get(name)) |value| return value;
            scope = current.outer;
        }
        return null;
    }
};

const ShortSubstitutions = struct {
    all: []const ShortSubstitution,
    next: usize = 0,

    fn take(self: *ShortSubstitutions, start: ?usize, end: usize) []const ShortSubstitution {
        const from = start orelse end;
        while (self.next < self.all.len and self.all[self.next].at < from) self.next += 1;
        const first = self.next;
        while (self.next < self.all.len and self.all[self.next].at < end) self.next += 1;
        return self.all[first..self.next];
    }
};

fn collectScopedSteps(
    scratch: std.mem.Allocator,
    command: []const u8,
    steps: *std.ArrayList([]const u8),
    raw_steps: *usize,
    depth: usize,
    outer: ?*const ShortScope,
) ShortStepError!bool {
    const lexable = try shortText(scratch, command);
    const source = lexable.text;
    const argv = command_lex.tokenize_argv(scratch, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const tokens = argv.tokens;

    var step: ShortStep = .{};
    var scope: ShortScope = .{ .outer = outer };
    var substitutions: ShortSubstitutions = .{ .all = lexable.substitutions };
    var open_cases: usize = 0;
    var in_pattern = false;
    var index: usize = 0;
    while (index <= tokens.len) : (index += 1) {
        const at_end = index == tokens.len;
        const token: ?command_lex.ArgvToken = if (at_end) null else tokens[index];
        if (in_pattern) if (token) |t| {
            const ends = !t.quoted and (std.mem.eql(u8, t.value, ")") or std.mem.eql(u8, t.value, "esac"));
            if (!ends) continue;
            in_pattern = false;
        };
        if (!at_end) if (expansionClose(source, tokens, index)) |close| {
            const inside_word = index > 0 and tokens[index - 1].end == tokens[index].start and
                !(!tokens[index - 1].quoted and std.mem.eql(u8, tokens[index - 1].value, "$"));
            var nesting: usize = 0;
            while (index < tokens.len) : (index += 1) {
                const inner = tokens[index];
                if (inner.quoted or inner.value.len != 1) continue;
                if (inner.value[0] == expansionOpen(close)) nesting += 1;
                if (inner.value[0] == close) {
                    nesting -= 1;
                    if (nesting == 0) break;
                }
            }
            if (inside_word) while (index + 1 < tokens.len) {
                const next = tokens[index + 1];
                if (next.start != tokens[index].end) break;
                const next_roles = wordRoles(next.value);
                if (!next.quoted and (next_roles.command_operator or next_roles.redirection)) break;
                index += 1;
            };
            if (index == tokens.len) index -= 1;
            continue;
        };
        if (!at_end and step.program.len > 0 and step.word_count == 0 and !step.dropped and isFunctionParens(tokens, index)) {
            try scope.defined.put(scratch, step.program, {});
            step.dropped = true;
            index += 1;
            continue;
        }
        const roles: WordRoles = if (token) |t| wordRoles(t.value) else .{};
        const operator = if (token) |t| !t.quoted and roles.command_operator else false;
        const new_line = if (token) |t| index > 0 and gapHasNewline(source, tokens[index - 1].end, t.start) else false;
        if (at_end or operator or new_line) {
            const end = if (index > 0) tokens[index - 1].end else 0;
            try finishShortStep(scratch, steps, raw_steps, step, depth, &scope, &substitutions, end);
            if (operator and open_cases > 0 and std.mem.eql(u8, token.?.value, ";") and index > 0 and
                !tokens[index - 1].quoted and std.mem.eql(u8, tokens[index - 1].value, ";")) in_pattern = true;
            step = .{ .after_pipe = operator and std.mem.eql(u8, token.?.value, "|") };
            if (operator or at_end) continue;
        }
        const t = token.?;
        if (step.start == null) step.start = t.start;
        if (isRedirectionFd(tokens, index)) continue;
        if (step.program.len == 0 and !t.quoted and std.mem.eql(u8, t.value, "function") and index + 1 < tokens.len) {
            try scope.defined.put(scratch, tokens[index + 1].value, {});
            step.program = "function";
            step.dropped = true;
            step.closed = true;
            index += 1;
            continue;
        }
        if (!t.quoted and roles.redirection) {
            index += 1;
            continue;
        }
        if (!t.quoted and std.mem.eql(u8, step.program, "case") and std.mem.eql(u8, t.value, "in")) {
            open_cases += 1;
            in_pattern = true;
            continue;
        }
        if (step.program.len == 0) {
            if (!t.quoted and std.mem.eql(u8, t.value, "esac")) open_cases -|= 1;
            if (isEnvAssignment(t.value)) {
                const eq = findByte(t.value, '=').?;
                const name = std.mem.trimEnd(u8, t.value[0..eq], "+");
                try scope.variables.put(scratch, name, t.value[eq + 1 ..]);
            }
            if (variableProgram(&scope, t.value)) |program| {
                var through_variable = t;
                through_variable.value = @constCast(program);
                through_variable.quoted = false;
                addShortToken(&step, through_variable, wordRoles(program));
                continue;
            }
        }
        addShortToken(&step, t, roles);
    }
    return true;
}

const ShortText = struct {
    text: []const u8,
    substitutions: []const ShortSubstitution,
    here_document: bool,
};

const ShortSubstitution = struct { at: usize, script: []const u8 };

fn shortText(scratch: std.mem.Allocator, command: []const u8) std.mem.Allocator.Error!ShortText {
    var scan: ShortTextScan = .{ .scratch = scratch, .command = command, .folded = findByte(command, '\n') == null };
    try scan.run(true, false);
    return .{ .text = scan.out.items, .substitutions = scan.substitutions.items, .here_document = scan.here_document };
}

const ShortTextScan = struct {
    scratch: std.mem.Allocator,
    command: []const u8,
    folded: bool,
    index: usize = 0,
    depth: usize = 0,
    out: std.ArrayList(u8) = .empty,
    substitutions: std.ArrayList(ShortSubstitution) = .empty,
    here_docs: std.ArrayList(HereDoc) = .empty,
    here_document: bool = false,
    joined_from: usize = 0,
    joined_until: usize = 0,
    word_part_end: usize = 0,
    line_start: usize = 0,

    const HereDoc = struct { delimiter: []const u8, strip_tabs: bool };
    const Error = std.mem.Allocator.Error;

    fn emit(self: *ShortTextScan, keep: bool, bytes: []const u8) Error!void {
        if (keep) try self.out.appendSlice(self.scratch, bytes);
    }

    fn run(self: *ShortTextScan, keep: bool, closes: bool) Error!void {
        const command = self.command;
        var parens: usize = 0;
        while (self.index < command.len) {
            const rest = command[self.index..];
            const byte = rest[0];
            switch (byte) {
                '\'' => {
                    try self.singleQuoted(keep);
                    continue;
                },
                '"' => {
                    try self.doubleQuoted(keep);
                    continue;
                },
                '\\' => {
                    try self.escape(keep);
                    continue;
                },
                '$' => switch (self.dollarOpens()) {
                    .arithmetic => {
                        try self.arithmetic(keep);
                        self.word_part_end = self.index;
                        continue;
                    },
                    .substitution => {
                        try self.substitution(keep);
                        self.word_part_end = self.index;
                        continue;
                    },
                    .other => {},
                },
                '#' => if (self.atWordStart()) {
                    self.index = std.mem.findScalarPos(u8, command, self.index, '\n') orelse command.len;
                    self.line_start = self.index;
                    continue;
                },
                '<', '>' => if (self.operatorEnd("<(") orelse self.operatorEnd(">(")) |end| {
                    self.index = end;
                    _ = try self.skipToClose();
                    self.word_part_end = self.index;
                    try self.emit(keep, "''");
                    continue;
                } else if (self.operatorEnd("<<<")) |end| {
                    try self.emit(keep, "<<<");
                    self.index = end;
                    continue;
                } else if (self.operatorEnd("<<")) |end| {
                    try self.hereDoc(keep, end);
                    continue;
                },
                '(' => if (self.opensArray()) {
                    self.index += 1;
                    _ = try self.skipToClose();
                    continue;
                } else if (self.qualifiesWord()) {
                    self.index += 1;
                    try self.skipPattern();
                    self.word_part_end = self.index;
                    continue;
                } else if (closes) {
                    parens += 1;
                },
                ')' => if (closes) {
                    if (parens == 0) return;
                    parens -= 1;
                },
                else => {},
            }
            try self.emit(keep, rest[0..1]);
            self.index += 1;
            if (byte == '\n' and self.here_docs.items.len > 0) self.skipHereDocBodies();
        }
    }

    fn skipPattern(self: *ShortTextScan) Error!void {
        const command = self.command;
        var parens: usize = 0;
        while (self.index < command.len) {
            const byte = command[self.index];
            switch (byte) {
                '\'' => {
                    try self.singleQuoted(false);
                    continue;
                },
                '"' => {
                    try self.doubleQuoted(false);
                    continue;
                },
                '\\' => {
                    try self.escape(false);
                    continue;
                },
                '$' => switch (self.dollarOpens()) {
                    .arithmetic => {
                        try self.arithmetic(false);
                        continue;
                    },
                    .substitution => {
                        try self.substitution(false);
                        continue;
                    },
                    .other => {},
                },
                '(' => parens += 1,
                ')' => {
                    if (parens == 0) {
                        self.index += 1;
                        return;
                    }
                    parens -= 1;
                },
                else => {},
            }
            self.index += 1;
            if (byte == '\n' and self.here_docs.items.len > 0) self.skipHereDocBodies();
        }
    }

    fn skipToClose(self: *ShortTextScan) Error!bool {
        if (self.depth >= short_text_max_depth) return self.countToClose();
        self.depth += 1;
        defer self.depth -= 1;
        try self.run(false, true);
        if (self.index == self.command.len) return false;
        self.index += 1;
        return true;
    }

    fn countToClose(self: *ShortTextScan) Error!bool {
        const command = self.command;
        var closers: std.ArrayList(u8) = .empty;
        try closers.append(self.scratch, ')');
        while (self.index < command.len) {
            const byte = command[self.index];
            self.index += 1;
            if (byte == '\\') {
                self.index = @min(self.index + 1, command.len);
                continue;
            }
            if (closers.last().? == '"') {
                if (byte == '"') _ = closers.pop();
                const open = command_lex.skipLineContinuations(command, self.index);
                if (byte == '$' and open < command.len and command[open] == '(') {
                    try closers.append(self.scratch, ')');
                    self.index = open + 1;
                }
                continue;
            }
            switch (byte) {
                '\'' => self.index = if (std.mem.findScalarPos(u8, command, self.index, '\'')) |at| at + 1 else command.len,
                '"' => try closers.append(self.scratch, '"'),
                '(' => try closers.append(self.scratch, ')'),
                ')' => {
                    _ = closers.pop();
                    if (closers.items.len == 0) return true;
                },
                else => {},
            }
        }
        return false;
    }

    fn operatorEnd(self: *const ShortTextScan, operator: []const u8) ?usize {
        var at = self.index;
        for (operator, 0..) |byte, position| {
            if (position > 0) at = command_lex.skipLineContinuations(self.command, at);
            if (at >= self.command.len or self.command[at] != byte) return null;
            at += 1;
        }
        return at;
    }

    fn dollarOpens(self: *const ShortTextScan) enum { arithmetic, substitution, other } {
        const open = command_lex.skipLineContinuations(self.command, self.index + 1);
        if (open >= self.command.len or self.command[open] != '(') return .other;
        return if (command_lex.byteAfterContinuations(self.command, open + 1) == '(') .arithmetic else .substitution;
    }

    fn substitution(self: *ShortTextScan, keep: bool) Error!void {
        self.index = command_lex.skipLineContinuations(self.command, self.index + 1) + "(".len;
        const start = self.index;
        const closed = try self.skipToClose();
        const script_end = if (closed) self.index - 1 else self.index;
        if (keep) try self.substitutions.append(self.scratch, .{ .at = self.out.items.len, .script = self.command[start..script_end] });
        try self.emit(keep, "$()");
    }

    fn singleQuoted(self: *ShortTextScan, keep: bool) Error!void {
        const close = std.mem.findScalarPos(u8, self.command, self.index + 1, '\'');
        const end = if (close) |at| at + 1 else self.command.len;
        try self.emit(keep, self.command[self.index..end]);
        if (close == null) try self.emit(keep, "'");
        self.index = end;
    }

    fn doubleQuoted(self: *ShortTextScan, keep: bool) Error!void {
        try self.emit(keep, "\"");
        self.index += 1;
        while (self.index < self.command.len) {
            const rest = self.command[self.index..];
            switch (rest[0]) {
                '"' => {
                    try self.emit(keep, "\"");
                    self.index += 1;
                    return;
                },
                '\\' => {
                    try self.escape(keep);
                    continue;
                },
                '$' => switch (self.dollarOpens()) {
                    .arithmetic => {
                        try self.arithmetic(keep);
                        continue;
                    },
                    .substitution => {
                        try self.substitution(keep);
                        continue;
                    },
                    .other => {},
                },
                else => {},
            }
            try self.emit(keep, rest[0..1]);
            self.index += 1;
        }
        try self.emit(keep, "\"");
    }

    fn escape(self: *ShortTextScan, keep: bool) Error!void {
        const next = self.index + 1;
        if (next < self.command.len and self.command[next] == '\n') {
            if (self.index != self.joined_until) self.joined_from = self.index;
            self.joined_until = next + 1;
        } else if (next < self.command.len) {
            try self.emit(keep, self.command[self.index .. next + 1]);
        }
        self.index = @min(next + 1, self.command.len);
    }

    fn arithmetic(self: *ShortTextScan, keep: bool) Error!void {
        const command = self.command;
        const Part = enum { arithmetic, command, subshell, pattern, double };
        var parts: std.ArrayList(Part) = .empty;
        self.index = arithmeticOpener(command, self.index) orelse self.index + 1;
        try parts.appendSlice(self.scratch, &.{ .arithmetic, .arithmetic });
        var word_start = false;
        while (self.index < command.len and parts.items.len > 0) {
            const byte = command[self.index];
            if (byte == '\\') {
                if (self.index + 1 < command.len and command[self.index + 1] != '\n') word_start = false;
                self.index = @min(self.index + 2, command.len);
                continue;
            }
            if (byte == '$') {
                if (arithmeticOpener(command, self.index)) |end| {
                    try parts.appendSlice(self.scratch, &.{ .arithmetic, .arithmetic });
                    self.index = end;
                    word_start = false;
                    continue;
                }
                const open = command_lex.skipLineContinuations(command, self.index + 1);
                if (open < command.len and command[open] == '(') {
                    try parts.append(self.scratch, .command);
                    self.index = open + 1;
                    word_start = true;
                    continue;
                }
            }
            self.index += 1;
            const part = parts.items[parts.items.len - 1];
            const closes = switch (part) {
                .double => byte == '"',
                .arithmetic, .command, .subshell, .pattern => byte == ')',
            };
            if (closes) {
                _ = parts.pop();
                word_start = part == .subshell;
                continue;
            }
            switch (part) {
                .double => {},
                .arithmetic, .pattern => switch (byte) {
                    '(' => try parts.append(self.scratch, part),
                    '"' => try parts.append(self.scratch, .double),
                    '\'' => self.index = if (std.mem.findScalarPos(u8, command, self.index, '\'')) |at| at + 1 else command.len,
                    else => {},
                },
                .command, .subshell => {
                    if (byte == '<' or byte == '>') {
                        const open = command_lex.skipLineContinuations(command, self.index);
                        if (open < command.len and command[open] == '(') {
                            try parts.append(self.scratch, .command);
                            self.index = open + 1;
                            word_start = true;
                            continue;
                        }
                    }
                    switch (byte) {
                        '#' => if (word_start) {
                            self.index = std.mem.findScalarPos(u8, command, self.index, '\n') orelse command.len;
                            self.line_start = self.index;
                        },
                        '(' => {
                            const line = self.wordsSinceLineStart();
                            const open = (self.index - 1) -| self.line_start;
                            const pattern = !word_start and command_lex.opensPatternAfterWordAt(line, open);
                            try parts.append(self.scratch, if (pattern) .pattern else .subshell);
                        },
                        '"' => try parts.append(self.scratch, .double),
                        '\'' => self.index = if (std.mem.findScalarPos(u8, command, self.index, '\'')) |at| at + 1 else command.len,
                        else => {},
                    }
                    word_start = std.mem.findScalar(u8, command_lex.word_delimiters, byte) != null;
                },
            }
        }
        try self.emit(keep, "$(())");
    }

    fn arithmeticOpener(command: []const u8, at: usize) ?usize {
        if (at >= command.len or command[at] != '$') return null;
        const first = command_lex.skipLineContinuations(command, at + 1);
        if (first >= command.len or command[first] != '(') return null;
        const second = command_lex.skipLineContinuations(command, first + 1);
        if (second >= command.len or command[second] != '(') return null;
        return second + 1;
    }

    fn hereDoc(self: *ShortTextScan, keep: bool, operator_end: usize) Error!void {
        const command = self.command;
        var scan = command_lex.skipLineContinuations(command, operator_end);
        const strip_tabs = scan < command.len and command[scan] == '-';
        if (strip_tabs) scan += 1;
        while (true) {
            scan = command_lex.skipLineContinuations(command, scan);
            if (scan >= command.len or (command[scan] != ' ' and command[scan] != '\t')) break;
            scan += 1;
        }
        var delimiter: std.ArrayList(u8) = .empty;
        var delimiter_quote: u8 = 0;
        while (scan < command.len and command[scan] != '\n') : (scan += 1) {
            const c = command[scan];
            if (delimiter_quote == '"' and c == '\\' and scan + 1 < command.len) {
                const next = command[scan + 1];
                if (next == '\n' or std.mem.findScalar(u8, "\"\\$`", next) != null) {
                    scan += 1;
                    if (next != '\n') try delimiter.append(self.scratch, next);
                    continue;
                }
            }
            if (delimiter_quote != 0) {
                if (c == delimiter_quote) delimiter_quote = 0 else try delimiter.append(self.scratch, c);
                continue;
            }
            if (c == '\'' or c == '"') {
                delimiter_quote = c;
                continue;
            }
            if (c == '\\') {
                if (scan + 1 < command.len) {
                    scan += 1;
                    if (command[scan] != '\n') try delimiter.append(self.scratch, command[scan]);
                }
                continue;
            }
            if (std.mem.findScalar(u8, command_lex.word_delimiters, c) != null) break;
            try delimiter.append(self.scratch, c);
        }
        self.index = scan;
        try self.emit(keep, "<< ''");
        if (delimiter.items.len == 0) return;
        self.here_document = true;
        if (!self.folded) return self.here_docs.append(self.scratch, .{ .delimiter = delimiter.items, .strip_tabs = strip_tabs });
        self.index = foldedBodyEnd(command, scan, delimiter.items);
        self.line_start = self.index;
        try self.emit(keep, "\n");
    }

    fn skipHereDocBodies(self: *ShortTextScan) void {
        const command = self.command;
        for (self.here_docs.items, 0..) |here_doc, position| {
            if (position > 0 and self.index < command.len) self.index += 1;
            while (self.index < command.len) {
                const line_end = std.mem.findScalarPos(u8, command, self.index, '\n') orelse command.len;
                var line = command[self.index..line_end];
                if (here_doc.strip_tabs) line = std.mem.trimStart(u8, line, "\t");
                self.index = line_end;
                if (std.mem.eql(u8, line, here_doc.delimiter)) break;
                if (self.index < command.len) self.index += 1;
            }
        }
        self.here_docs.clearRetainingCapacity();
        if (self.index < command.len) self.index += 1;
        self.line_start = self.index;
    }

    fn atWordStart(self: *const ShortTextScan) bool {
        const at = self.joinedAt();
        if (at == 0) return true;
        if (at == self.word_part_end) return false;
        if (at <= self.line_start) return true;
        return command_lex.delimitsWordAt(self.wordsSinceLineStart(), at - 1 - self.line_start);
    }

    fn joinedAt(self: *const ShortTextScan) usize {
        return if (self.index == self.joined_until) self.joined_from else self.index;
    }

    fn qualifiesWord(self: *const ShortTextScan) bool {
        const at = self.joinedAt();
        if (at > 0 and at == self.word_part_end) {
            return command_lex.opensPatternAfterWordAt(self.wordsSinceLineStart(), self.index -| self.line_start);
        }
        return command_lex.qualifiesWordAt(self.wordsSinceLineStart(), at -| self.line_start, self.index + 1 -| self.line_start);
    }

    fn opensArray(self: *const ShortTextScan) bool {
        return command_lex.opensArrayAt(self.wordsSinceLineStart(), self.joinedAt() -| self.line_start);
    }

    fn wordsSinceLineStart(self: *const ShortTextScan) []const u8 {
        return self.command[@min(self.line_start, self.command.len)..];
    }
};

fn foldedBodyEnd(command: []const u8, from: usize, delimiter: []const u8) usize {
    var at = from;
    while (std.mem.findPos(u8, command, at, delimiter)) |found| : (at = found + 1) {
        const end = found + delimiter.len;
        if (found > from and command[found - 1] == ' ' and (end == command.len or command[end] == ' ')) return end;
    }
    return command.len;
}

fn shortenCommandPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
    launch_command: ?[]const u8,
    base_style: []const u8,
) !?[]const u8 {
    const parts = try shortPhraseParts(scratch, phrase, detail, launch_command) orelse return null;
    return try formatShortPhrase(scratch, parts, base_style);
}

const ShortPhrase = struct { label: []const u8, short: ShortCommand };

fn shortPhraseParts(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
    launch_command: ?[]const u8,
) !?ShortPhrase {
    const record = detail orelse return null;
    if (record.activity_kind != .command) return null;
    const display = rowCommandDisplay(record) orelse return null;
    const label = commandPhraseLabel(phrase, display) orelse return null;
    const source = storyCommandArg(scratch, record) orelse launch_command orelse display;
    const short = try shortCommandSteps(scratch, source, display) orelse return null;
    return .{ .label = label, .short = short };
}

fn formatShortPhrase(scratch: std.mem.Allocator, parts: ShortPhrase, base_style: []const u8) ![]const u8 {
    return std.mem.concat(scratch, u8, &.{ parts.label, try formatShortCommand(scratch, parts.short, base_style) });
}

fn fewerStepPhrases(scratch: std.mem.Allocator, shown: []const u8, full_phrase: []const u8, row: *const StoryRow, base_style: []const u8) ![]const []const u8 {
    var parts = try shortPhraseParts(scratch, full_phrase, row.detail, row.launch_command) orelse return &.{};
    if (!std.mem.eql(u8, shown, try formatShortPhrase(scratch, parts, base_style))) return &.{};
    var phrases: std.ArrayList([]const u8) = .empty;
    while (parts.short.steps.len > 1) {
        parts.short.steps = parts.short.steps[0 .. parts.short.steps.len - 1];
        parts.short.more += 1;
        try phrases.append(scratch, try formatShortPhrase(scratch, parts, base_style));
    }
    return phrases.items;
}

const known_multiword_labels = [_][]const u8{
    "Denied by auto agent",
    "Review evidence incomplete",
    "Permission required",
    safety_caution_label,
    "Review unavailable",
    "Timed out",
    still_running_label,
};

const safety_caution_label = "Safety caution";
const safety_caution_note = " · safety caution";

fn heldCommandRowText(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord, launch_command: ?[]const u8, style: SummaryStyle) !?StoryRowText {
    if (record.outcome != .denied or !isShellCommandCall(scratch, record)) return null;
    const label = safety_caution_label ++ " ";
    if (!std.mem.startsWith(u8, phrase, label)) return null;
    const full_phrase = try reprojectTruncatedCommandPhrase(scratch, phrase, record) orelse phrase;
    const shown = try shortenCommandPhrase(scratch, full_phrase, record, launch_command, style.text_style) orelse
        try shownStatusPhrase(scratch, full_phrase, record, style.text_style);
    if (!std.mem.startsWith(u8, shown, label)) return null;
    return try heldRowText(scratch, shown[label.len..]);
}

fn heldRowText(scratch: std.mem.Allocator, name: []const u8) !StoryRowText {
    const body = try std.mem.concat(scratch, u8, &.{ "Held ", name });
    return .{ .display = try std.mem.concat(scratch, u8, &.{ body, safety_caution_note }), .body = body, .suffix = safety_caution_note };
}

test "a command the safety review held says it was held, then why" {
    const alloc = std.testing.allocator;
    const held_command = "python3 -c 'import json, os, sys; print(json.dumps(sorted(os.listdir(sys.argv[1]))))' .";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Safety caution " ++ held_command ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran echo done\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("shell"), .activity_kind = .command, .arguments_json = @constCast("{\"command\":\"" ++ held_command ++ "\"}"), .command_display = @constCast(held_command), .outcome = .denied },
        storyCommandDetail(2, "{\"command\":\"echo done\"}", 0, null),
    };
    details[1].command_display = @constCast("echo done");
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("held:\n{s}\n", .{text});
    try std.testing.expectEqualStrings("● Ran a command ✓ · 1 denied", firstLineForTest(text));
    try std.testing.expect(std.mem.find(u8, text, "├ Held python3 · safety caution\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "Safety caution") == null);

    const cut = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Safety caution python3 -c 'import json, os, sys; print(json.dumps(sor...\n", .class = .tool_status } }};
    const cut_text = try groupTextForTest(alloc, &cut, details[0..1]);
    defer alloc.free(cut_text);
    errdefer std.debug.print("cut:\n{s}\n", .{cut_text});
    try std.testing.expectEqualStrings("● Held python3 · safety caution", std.mem.trim(u8, cut_text, "\n"));
}

const spaced_command_for_test = "cd ~/.fx/sessions/v2; grep -l -i \"Chief Of Staff\" */log.jsonl 2>/dev/null | head; ";

fn spacedCommandDetailForTest(alloc: std.mem.Allocator, entry_id: u32, command: []const u8) !ToolDetailRecord {
    const arguments = try alloc.print("{{\"action\":\"run\",\"command\":{f}}}", .{std.json.fmt(command, .{})});
    var detail = storyCommandDetail(entry_id, arguments, 0, null);
    detail.command_display = @constCast(command);
    return detail;
}

const row_test_widths = [_]u16{ 40, 120, 200 };

fn expectRowsAtEveryWidthForTest(alloc: std.mem.Allocator, entries: []const TranscriptEntry, details: []const ToolDetailRecord, want: []const u8) !void {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const live_details = try scratch.dupe(ToolDetailRecord, details);
    for (live_details) |*detail| {
        if (!detail.subagent_report) detail.presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 };
    }
    const View = struct { name: []const u8, details: []const ToolDetailRecord };
    var expected: std.Io.Writer.Allocating = .init(scratch);
    var actual: std.Io.Writer.Allocating = .init(scratch);
    for (row_test_widths) |cols| {
        for ([_]View{ .{ .name = "resumed", .details = details }, .{ .name = "live", .details = live_details } }) |view| {
            const painted = try paintedGroupForTest(scratch, entries, view.details, cols);
            const text = try visibleLinesForTest(scratch, painted, cols);
            try expected.writer.print("{d} {s}: {s}\n", .{ cols, view.name, want });
            try actual.writer.print("{d} {s}: {s}\n", .{ cols, view.name, std.mem.trim(u8, text, "\n") });
        }
    }
    try std.testing.expectEqualStrings(expected.written(), actual.written());
}

test "a command sent with a space after it shows its short form after it ends" {
    const alloc = std.testing.allocator;
    const detail = try spacedCommandDetailForTest(alloc, 1, spaced_command_for_test);
    defer alloc.free(detail.arguments_json.?);
    const ran = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Ran " ++ spaced_command_for_test ++ "\n", .class = .tool_status } }};
    try expectRowsAtEveryWidthForTest(alloc, &ran, &.{detail}, "● Ran grep ✓");
}

test "a command sent with a space after it shows its short form while it runs" {
    const alloc = std.testing.allocator;
    var detail = try spacedCommandDetailForTest(alloc, 1, spaced_command_for_test);
    defer alloc.free(detail.arguments_json.?);
    detail.outcome = null;
    detail.command_process_presentation = null;
    const running = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Running " ++ spaced_command_for_test ++ "\n", .class = .tool_status } }};
    try expectRowsAtEveryWidthForTest(alloc, &running, &.{detail}, "● Running grep");
}

test "a command sent with a space after it joins the command row before it" {
    const alloc = std.testing.allocator;
    const detail = try spacedCommandDetailForTest(alloc, 2, spaced_command_for_test);
    defer alloc.free(detail.arguments_json.?);
    var listed = storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"ls\"}", 0, null);
    listed.command_display = @constCast("ls");
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran ls\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran " ++ spaced_command_for_test ++ "\n", .class = .tool_status } },
    };
    try expectRowsAtEveryWidthForTest(alloc, &entries, &.{ listed, detail }, "● Ran ls, grep · 2 calls ✓");
}

test "a long command sent with a space after it shows its short form when core cut its status short" {
    const alloc = std.testing.allocator;
    const command = spaced_command_for_test ++ "find . -maxdepth 2 -name log.jsonl -mtime -2 | wc -l; ";
    const detail = try spacedCommandDetailForTest(alloc, 1, command);
    defer alloc.free(detail.arguments_json.?);
    const cut = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Ran " ++ command[0..117] ++ "...\n", .class = .tool_status } }};
    try expectRowsAtEveryWidthForTest(alloc, &cut, &.{detail}, "● Ran grep, find ✓");
}

test "a space after a one-step command does not count toward the length that keeps its text" {
    const alloc = std.testing.allocator;
    const command = "grep -rn createWindow desktop/src/main.ts desktop/src/win.ts";
    try std.testing.expectEqual(short_command_max_len, command.len);
    const detail = try spacedCommandDetailForTest(alloc, 1, command ++ " ");
    defer alloc.free(detail.arguments_json.?);
    const ran = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Ran " ++ command ++ " \n", .class = .tool_status } }};
    try expectLiveAndResumedRowsForTest(alloc, &ran, &.{detail}, "● Ran " ++ command ++ " ✓");
}

test "a failed command sent with a space after it colors the command, not its exit label" {
    const alloc = std.testing.allocator;
    const command = "ls missing-file";
    var detail = try spacedCommandDetailForTest(alloc, 1, command ++ " ");
    defer alloc.free(detail.arguments_json.?);
    detail.command_action_label = @constCast("Ran");
    detail.command_process_presentation = .{ .exit_code = 1 };
    const exited = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 " ++ command ++ " \n", .class = .tool_status } }};

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const variant: code_highlight.Theme = if (shared_theme.current().light) .light else .dark;
    const colored = try code_highlight.highlight(scratch, command, code_highlight_languages.resolve("sh").?, variant, null);
    try std.testing.expect(!std.mem.eql(u8, colored, command));
    const want = try std.mem.concat(scratch, u8, &.{ "Exited 1 ", colored });
    var expected: std.Io.Writer.Allocating = .init(scratch);
    var actual: std.Io.Writer.Allocating = .init(scratch);
    for (row_test_widths) |cols| {
        var group = try build(alloc, &exited, &.{detail}, cols);
        defer group.deinit(alloc);
        const row = group.entry_actions.items[0].override.bytes;
        const label_at = std.mem.find(u8, row, "Exited 1") orelse return error.TestExpectedExitLabel;
        const shown = row[label_at..];
        try expected.writer.print("{d}: {s}\n", .{ cols, want });
        try actual.writer.print("{d}: {s}\n", .{ cols, shown[0..@min(shown.len, want.len)] });
    }
    try std.testing.expectEqualStrings(expected.written(), actual.written());
}

fn knownLabelPrefix(phrase: []const u8) ?usize {
    for (known_multiword_labels) |label| {
        if (std.mem.startsWith(u8, phrase, label) and phrase.len > label.len and phrase[label.len] == ' ')
            return label.len;
    }
    return null;
}

fn shownStatusPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
    base_style: []const u8,
) ![]const u8 {
    return try highlightCommandPhrase(scratch, phrase, detail, base_style) orelse try terminalSafeText(scratch, phrase);
}

fn highlightCommandPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
    base_style: []const u8,
) !?[]const u8 {
    const record = detail orelse return null;
    if (record.activity_kind != .command) return null;
    const label_end = if (record.command_action_label) |action| blk: {
        if (std.mem.startsWith(u8, phrase, action) and phrase.len > action.len and phrase[action.len] == ' ') {
            if (record.command_placement) |placement| {
                if (placement.runnerPhrase()) |suffix| {
                    const after_action = phrase[action.len + 1 ..];
                    if (std.mem.startsWith(u8, after_action, suffix) and after_action.len > suffix.len and after_action[suffix.len] == ' ') {
                        break :blk action.len + 1 + suffix.len;
                    }
                }
            }
            break :blk action.len;
        }
        break :blk null;
    } else null;
    const display_end = if (rowCommandDisplay(record)) |display|
        if (commandPhraseLabel(phrase, display)) |label| label.len - 1 else null
    else
        null;
    const split = label_end orelse display_end orelse knownLabelPrefix(phrase) orelse findByte(phrase, ' ') orelse return null;
    if (split + 1 >= phrase.len) return null;
    const command = try terminalSafeText(scratch, phrase[split + 1 ..]);
    const theme = shared_theme.current();
    const profile = code_highlight_languages.resolve("sh") orelse return null;
    const variant: code_highlight.Theme = if (theme.light) .light else .dark;
    const plain = try code_highlight.highlight(scratch, command, profile, variant, null);
    if (std.mem.eql(u8, plain, command)) return null;
    const highlighted = try code_highlight.highlight(
        scratch,
        command,
        profile,
        variant,
        if (base_style.len > 0) base_style else null,
    );
    return try std.mem.concat(scratch, u8, &.{ try terminalSafeText(scratch, phrase[0..split]), " ", highlighted });
}

pub fn formatExpandedChild(
    alloc: std.mem.Allocator,
    entry: TranscriptEntry,
    detail: ?*const ToolDetailRecord,
) ![]u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const raw_phrase = switch (entry) {
        .raw_bytes => |raw| try normalizeStatusPhrase(scratch, raw.bytes),
        else => null,
    } orelse if (detail) |record| record.tool_name else "tool activity";
    const phrase = try reprojectTruncatedCommandPhrase(
        scratch,
        raw_phrase,
        detail,
    ) orelse raw_phrase;
    const reopened = if (detail) |record| try reopenedCall(scratch, record) else null;
    const search = if (detail) |record| try webSearchCall(scratch, record) else null;
    const display_phrase = if (reopened) |call|
        try std.mem.concat(scratch, u8, &.{ call.phrase, " (", call.id, ")" })
    else if (search) |call|
        (try webSearchRowText(scratch, call, .lone)).phrase
    else
        try shownStatusPhrase(scratch, phrase, detail, "");
    const marker = statusMarker(entry);
    const marker_reset = if (findByte(marker, 0x1b) != null and
        !std.mem.endsWith(u8, marker, ui_render.reset_style))
        ui_render.reset_style
    else
        "";
    const child = try std.mem.concat(scratch, u8, &.{ marker, marker_reset, " ", display_phrase });
    const accented = if (try entryShowsDiffStats(scratch, detail))
        try accentTrailingDiffStats(scratch, child, "")
    else
        child;
    const continuation = subagentStatusContinuation(entry, detail) orelse return alloc.dupe(u8, accented);
    return std.mem.concat(alloc, u8, &.{ accented, "\n    ", continuation });
}

test "expanded subagent row preserves status continuation" {
    const alloc = std.testing.allocator;
    const entry = TranscriptEntry{ .raw_bytes = .{
        .id = 7,
        .bytes = "● reviewer working · inspect auth\n  gpt-5.5 · high · 12k/256k 4%\n",
        .class = .tool_status,
    } };
    const detail = ToolDetailRecord{
        .entry_id = 7,
        .tool_name = @constCast("subagent"),
        .activity_kind = .subagent,
    };
    const row = try formatExpandedChild(alloc, entry, &detail);
    defer alloc.free(row);

    try std.testing.expectEqualStrings(
        "● reviewer working · inspect auth\n    gpt-5.5 · high · 12k/256k 4%",
        row,
    );
}

fn installExpandedGroup(
    alloc: std.mem.Allocator,
    projection: *Projection,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    for (status_indices) |status_index| {
        try build_checkpoint.tick(checkpoint);
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        try projection.setOwnedOverride(alloc, status_index, .tool_status, try formatExpandedChild(alloc, entry, detail));
    }
}

fn presentationGroupId(
    detail: ?*const ToolDetailRecord,
) ?types.ToolPresentationGroupId {
    const record = detail orelse return null;
    return record.presentation_group_id;
}

fn sortedDetailForEntry(
    details: []const ToolDetailRecord,
    entry_id: u32,
) ?*const ToolDetailRecord {
    var low: usize = 0;
    var high = details.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (details[middle].entry_id < entry_id) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    return if (low < details.len and details[low].entry_id == entry_id)
        &details[low]
    else
        null;
}

pub fn incrementalRebuildStart(
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    dirty_entry_index: usize,
) ?usize {
    if (dirty_entry_index >= entries.len) return null;
    var first = dirty_entry_index;
    const dirty_entry_id = entries[first].id();

    const dirty_group = presentationGroupId(sortedDetailForEntry(details, dirty_entry_id));
    if (dirty_group) |group_id| {
        for (entries, 0..) |entry, index| {
            const detail = sortedDetailForEntry(details, entry.id()) orelse continue;
            const candidate = detail.presentation_group_id orelse continue;
            if (candidate.turn_id != group_id.turn_id or
                candidate.anchor_step_id != group_id.anchor_step_id) continue;
            first = @min(first, index);
        }
    }

    const first_entry = entries[first];
    if (toolStatusEntryId(first_entry) == null and
        !isAttachedEntry(first_entry) and
        !isTransparentCompactEntry(first_entry)) return first;

    while (first > 0) {
        const previous = entries[first - 1];
        if (toolStatusEntryId(previous) == null and
            !isAttachedEntry(previous) and
            !isTransparentCompactEntry(previous)) break;
        first -= 1;
    }
    return first;
}

fn statusIndexLessThan(
    entries: []const TranscriptEntry,
    lhs: usize,
    rhs: usize,
) bool {
    return toolStatusEntryId(entries[lhs]).? < toolStatusEntryId(entries[rhs]).?;
}

fn hideAttachedRows(
    entries: []const TranscriptEntry,
    entry_actions: []transcript_blocks.EntryRenderAction,
    status_index: usize,
) void {
    var index = status_index + 1;
    while (index < entries.len) : (index += 1) {
        if (toolStatusEntryId(entries[index]) != null) break;
        if (isAttachedEntry(entries[index])) {
            entry_actions[index] = .hide;
            continue;
        }
        if (!isTransparentCompactEntry(entries[index])) break;
    }
}

fn build(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
) !Projection {
    return buildWithStyleAndStats(alloc, entries, details, cols, null, false, .{}, .{}, .compact, null, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn buildStyled(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
) !Projection {
    return buildWithStyleAndStats(alloc, entries, details, cols, null, false, style, styles, .compact, null, null) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn buildExpandedStyledInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    var relationships = try buildExpandedRelationshipsInterruptible(alloc, entries, details, checkpoint);
    defer relationships.deinit(alloc);
    return materializeExpandedRelationshipsRangeInterruptible(alloc, &relationships, 0, cols, checkpoint);
}

pub fn buildExpandedRelationshipsInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildWithStyleAndStats(
        alloc,
        entries,
        details,
        std.math.maxInt(u16),
        null,
        false,
        .{},
        .{},
        .expanded,
        null,
        checkpoint,
    );
}

pub fn materializeExpandedRelationshipsRangeInterruptible(
    alloc: std.mem.Allocator,
    relationships: *const Projection,
    start_index: usize,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    std.debug.assert(start_index <= relationships.entry_actions.items.len);
    var projection: Projection = .{};
    errdefer projection.deinit(alloc);
    try projection.entry_actions.ensureTotalCapacity(
        alloc,
        relationships.entry_actions.items.len - start_index,
    );
    for (relationships.entry_actions.items[start_index..]) |action| {
        try build_checkpoint.tick(checkpoint);
        switch (action) {
            .keep => projection.entry_actions.appendAssumeCapacity(.keep),
            .hide => projection.entry_actions.appendAssumeCapacity(.hide),
            .override => |override| {
                const bytes = try materializeExpandedOverride(alloc, override.bytes, cols);
                try projection.appendOwnedOverride(alloc, override.kind, bytes);
            },
        }
    }
    return projection;
}

fn materializeExpandedOverride(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    cols: u16,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        const wrapped = try transcript_blocks.wrapFullToolStatus(alloc, line, cols, "    ");
        defer alloc.free(wrapped);
        try out.writer.writeAll(wrapped);
    }
    return out.toOwnedSlice();
}

pub fn buildStyledFocused(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
) !Projection {
    return buildStyledFocusedInterruptible(
        alloc,
        entries,
        details,
        cols,
        focused_entry_id,
        collapse_tool_calls,
        style,
        styles,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn buildStyledFocusedInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildWithStyleAndStats(
        alloc,
        entries,
        details,
        cols,
        focused_entry_id,
        collapse_tool_calls,
        style,
        styles,
        .compact,
        null,
        checkpoint,
    );
}

fn buildWithStats(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    stats: ?*BuildStats,
) !Projection {
    return buildWithStyleAndStats(alloc, entries, details, cols, null, false, .{}, .{}, .compact, stats, null);
}

fn buildWithStyleAndStats(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    mode: ProjectionMode,
    stats: ?*BuildStats,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    var projection: Projection = .{};
    errdefer projection.deinit(alloc);
    var detail_indices: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer detail_indices.deinit(alloc);
    const presentation_group_indices = try alloc.alloc(?usize, entries.len);
    defer alloc.free(presentation_group_indices);
    var presentation_groups: std.ArrayList(PresentationGroup) = .empty;
    defer {
        for (presentation_groups.items) |*group| group.deinit(alloc);
        presentation_groups.deinit(alloc);
    }
    var presentation_group_by_id: std.AutoHashMapUnmanaged(
        types.ToolPresentationGroupId,
        usize,
    ) = .empty;
    defer presentation_group_by_id.deinit(alloc);
    try fillProjection(alloc, &projection, &detail_indices, presentation_group_indices, &presentation_groups, &presentation_group_by_id, entries, details, cols, focused_entry_id, collapse_tool_calls, style, styles, mode, stats, checkpoint);
    return projection;
}

fn countWaitMessages(scratch: std.mem.Allocator, entries: []const TranscriptEntry, rows: []StoryRow, messages: []const usize, counted: []bool) !void {
    for (messages, counted) |index, *is_counted| {
        const sender = try messageSender(scratch, entries[index]) orelse continue;
        const row = try waitRowFor(scratch, rows, sender) orelse continue;
        row.received_messages += 1;
        is_counted.* = true;
    }
}

fn waitRowFor(scratch: std.mem.Allocator, rows: []StoryRow, sender: []const u8) !?*StoryRow {
    var found: ?*StoryRow = null;
    for (rows) |*row| {
        if (!try rowWaitsFor(scratch, row, sender)) continue;
        if (found == null or row.status_index > found.?.status_index) found = row;
    }
    return found;
}

fn rowWaitsFor(scratch: std.mem.Allocator, row: *const StoryRow, sender: []const u8) !bool {
    const record = row.detail orelse return false;
    if (!isWaitCall(scratch, record) and !(record.outcome == .cancelled and isWaitAction(scratch, record))) return false;
    if (row.identity.kind == .subagent) return std.mem.eql(u8, row.identity.key, sender);
    const roster = waitRoster(try entryStatus(scratch, row.entry) orelse "") orelse return true;
    return listsName(roster, sender);
}

fn isWaitAction(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    if (!std.mem.eql(u8, record.tool_name, "subagent") or record.subagent_report) return false;
    const action = storyArgString(scratch, record, "action") orelse return false;
    return std.mem.eql(u8, action, "wait");
}

fn isWaitCall(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    if (!std.mem.eql(u8, record.tool_name, "subagent") or record.subagent_report) return false;
    if (record.outcome) |outcome| if (outcome != .completed) return false;
    if (storyCallFailed(detail)) return false;
    const action = storyArgString(scratch, record, "action") orelse return false;
    return std.mem.eql(u8, action, "wait");
}

fn isMessageFrom(scratch: std.mem.Allocator, entry: TranscriptEntry, roster: ?[]const u8) !bool {
    const sender = try messageSender(scratch, entry) orelse return false;
    const names = roster orelse return true;
    return listsName(names, sender);
}

fn messageSender(scratch: std.mem.Allocator, entry: TranscriptEntry) !?[]const u8 {
    const phrase = try entryStatus(scratch, entry) orelse return null;
    const lead = if (std.mem.find(u8, phrase, " · ")) |at| phrase[0..at] else phrase;
    const message_lead = report_rewordings[0].match;
    if (!std.mem.startsWith(u8, lead, message_lead)) return null;
    return lead[message_lead.len..];
}

fn listsName(roster: []const u8, name: []const u8) bool {
    var listed = std.mem.splitSequence(u8, roster, ", ");
    while (listed.next()) |listed_name| if (std.mem.eql(u8, listed_name, name)) return true;
    return false;
}

fn callIsAloneInGroup(
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    presentation_group_indices: []const ?usize,
    presentation_groups: []const PresentationGroup,
    index: usize,
) bool {
    if (presentation_group_indices[index]) |group_index| return presentation_groups[group_index].status_indices.items.len == 1;
    var next = index + 1;
    while (next < entries.len) : (next += 1) {
        const entry = entries[next];
        if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        if (presentation_group_indices[next] != null) return true;
        if (toolStatusEntryId(entry)) |entry_id| {
            switch (runRow(entry, detailForEntry(details, detail_indices, entry_id, null), false)) {
                .joins => return false,
                .stays_out => continue,
                .ends => return true,
            }
        }
        if (isAttachedEntry(entry)) continue;
        if (!isTransparentCompactEntry(entry)) return true;
    }
    return true;
}

fn joinWaitChain(
    alloc: std.mem.Allocator,
    projection: *Projection,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    presentation_group_indices: []const ?usize,
    presentation_groups: []const PresentationGroup,
    status_indices: *std.ArrayList(usize),
    summary: *Summary,
    messages: *std.ArrayList(usize),
) !void {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const member_count = status_indices.items.len;
    if (member_count == 0) return;
    const first_wait = for (status_indices.items) |member| {
        if (isWaitCall(scratch, statusDetail(entries, details, detail_indices, member))) break member;
    } else return;
    const last_index = status_indices.items[member_count - 1];
    const last_detail = statusDetail(entries, details, detail_indices, last_index);
    const ends_on_wait = isWaitCall(scratch, last_detail);
    const wait_identity: StoryIdentity = if (ends_on_wait) try storyIdentity(scratch, last_detail) else .{};
    var roster = waitRoster(try entryStatus(scratch, entries[first_wait]) orelse "");
    var index = first_wait + 1;
    while (index < entries.len) : (index += 1) {
        const entry = entries[index];
        if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        const in_group = index <= last_index;
        if (!in_group and !ends_on_wait) break;
        const entry_id = toolStatusEntryId(entry) orelse {
            if (in_group or isAttachedEntry(entry) or isTransparentCompactEntry(entry)) continue;
            break;
        };
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (isSubagentUpdateRow(detail)) {
            if (try isMessageFrom(scratch, entry, roster)) {
                try messages.append(alloc, index);
                continue;
            }
            if (in_group) continue;
            break;
        }
        if (in_group) {
            if (isWaitCall(scratch, detail) and std.mem.findScalar(usize, status_indices.items[0..member_count], index) != null) {
                roster = waitRoster(try entryStatus(scratch, entry) orelse "");
            }
            continue;
        }
        const takes_row = isWaitCall(scratch, detail) and sharesStoryRow(wait_identity, try storyIdentity(scratch, detail));
        if (!takes_row or projection.entry_actions.items[index] != .keep) break;
        if (!callIsAloneInGroup(entries, details, detail_indices, presentation_group_indices, presentation_groups, index)) break;
        projection.entry_actions.items[index] = .hide;
        hideAttachedRows(entries, projection.entry_actions.items, index);
        try status_indices.append(alloc, index);
        observeTool(summary, detail);
        roster = waitRoster(try entryStatus(scratch, entry) orelse "");
    }
}

fn hideCountedMessages(projection: *Projection, messages: []const usize, counted: []const bool) void {
    for (messages, counted) |index, is_counted| if (is_counted) {
        projection.entry_actions.items[index] = .hide;
    };
}

fn statusDetail(
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    index: usize,
) ?*const ToolDetailRecord {
    const entry_id = toolStatusEntryId(entries[index]) orelse return null;
    return detailForEntry(details, detail_indices, entry_id, null);
}

fn breaksPresentationGroup(entry: TranscriptEntry) bool {
    return switch (entry) {
        .user_turn => true,
        .semantic_notice => transcript_blocks.isEntryVisibleInCompactPresentation(entry),
        .assistant_turn => |turn| turn.operational and !isTransparentCompactEntry(entry),
        else => false,
    };
}

fn fillProjection(
    alloc: std.mem.Allocator,
    projection: *Projection,
    detail_indices: *std.AutoHashMapUnmanaged(u32, usize),
    presentation_group_indices: []?usize,
    presentation_groups: *std.ArrayList(PresentationGroup),
    presentation_group_by_id: *std.AutoHashMapUnmanaged(types.ToolPresentationGroupId, usize),
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    mode: ProjectionMode,
    stats: ?*BuildStats,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    try projection.entry_actions.appendNTimes(alloc, .keep, entries.len);
    if (mode == .compact) {
        for (entries, projection.entry_actions.items) |entry, *action| {
            switch (entry) {
                .raw_bytes => |raw| if (raw.class == .command_output) {
                    action.* = .hide;
                },
                else => {},
            }
        }
    }

    for (details, 0..) |detail, detail_index| {
        try build_checkpoint.tick(checkpoint);
        const result = try detail_indices.getOrPut(alloc, detail.entry_id);
        if (!result.found_existing) result.value_ptr.* = detail_index;
    }
    var output_sources = try collectOutputSources(alloc, details, checkpoint);
    defer output_sources.deinit(alloc);

    @memset(presentation_group_indices, null);

    var group_breaks: usize = 0;
    for (entries, 0..) |entry, entry_index| {
        try build_checkpoint.tick(checkpoint);
        if (breaksPresentationGroup(entry)) group_breaks += 1;
        if (mode == .compact and !transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, stats);
        if (statusNamesAsk(entry, detail)) continue;
        const group_id = presentationGroupId(detail) orelse continue;

        const result = try presentation_group_by_id.getOrPut(alloc, group_id);
        if (!result.found_existing or presentation_groups.items[result.value_ptr.*].breaks_before != group_breaks) {
            result.value_ptr.* = presentation_groups.items.len;
            try presentation_groups.append(alloc, .{ .anchor_index = entry_index, .breaks_before = group_breaks });
        }
        const group_index = result.value_ptr.*;
        const group = &presentation_groups.items[group_index];
        try group.status_indices.append(alloc, entry_index);
        observeTool(&group.summary, detail);
        presentation_group_indices[entry_index] = group_index;
    }
    for (presentation_groups.items) |*group| {
        try build_checkpoint.tick(checkpoint);
        sort_utils.sort(
            usize,
            group.status_indices.items,
            entries,
            statusIndexLessThan,
        );
    }

    if (mode == .expanded) {
        for (presentation_groups.items) |*group| {
            try build_checkpoint.tick(checkpoint);
            try installExpandedGroup(
                alloc,
                projection,
                entries,
                group.status_indices.items,
                details,
                detail_indices,
                checkpoint,
            );
        }

        var expanded_index: usize = 0;
        while (expanded_index < entries.len) {
            try build_checkpoint.tick(checkpoint);
            if (presentation_group_indices[expanded_index] != null) {
                expanded_index += 1;
                continue;
            }
            const entry_id = toolStatusEntryId(entries[expanded_index]) orelse {
                expanded_index += 1;
                continue;
            };
            const detail = detailForEntry(details, detail_indices, entry_id, stats);
            if (statusNamesAsk(entries[expanded_index], detail)) {
                expanded_index += 1;
                continue;
            }

            var status_indices: std.ArrayList(usize) = .empty;
            defer status_indices.deinit(alloc);
            while (expanded_index < entries.len) : (expanded_index += 1) {
                try build_checkpoint.tick(checkpoint);
                if (presentation_group_indices[expanded_index] != null) break;
                if (toolStatusEntryId(entries[expanded_index])) |group_entry_id| {
                    const group_detail = detailForEntry(details, detail_indices, group_entry_id, stats);
                    if (statusNamesAsk(entries[expanded_index], group_detail)) break;
                    try status_indices.append(alloc, expanded_index);
                    continue;
                }
                if (!isAttachedEntry(entries[expanded_index]) and
                    !isTransparentCompactEntry(entries[expanded_index])) break;
            }
            try installExpandedGroup(
                alloc,
                projection,
                entries,
                status_indices.items,
                details,
                detail_indices,
                checkpoint,
            );
        }
        return;
    }

    var index: usize = 0;
    while (index < entries.len) {
        try build_checkpoint.tick(checkpoint);
        if (projection.entry_actions.items[index] != .keep or
            !transcript_blocks.isEntryVisibleInCompactPresentation(entries[index]))
        {
            index += 1;
            continue;
        }
        const entry_id = toolStatusEntryId(entries[index]) orelse {
            index += 1;
            continue;
        };

        if (presentation_group_indices[index]) |group_index| {
            const group = &presentation_groups.items[group_index];
            if (index != group.anchor_index) {
                projection.entry_actions.items[index] = .hide;
                index += 1;
                continue;
            }
            for (group.status_indices.items) |status_index| {
                projection.entry_actions.items[status_index] = .hide;
                hideAttachedRows(
                    entries,
                    projection.entry_actions.items,
                    status_index,
                );
            }
            var group_indices: std.ArrayList(usize) = .empty;
            defer group_indices.deinit(alloc);
            try group_indices.appendSlice(alloc, group.status_indices.items);
            var group_summary = group.summary;
            var wait_messages: std.ArrayList(usize) = .empty;
            defer wait_messages.deinit(alloc);
            try joinWaitChain(alloc, projection, entries, details, detail_indices, presentation_group_indices, presentation_groups.items, &group_indices, &group_summary, &wait_messages);
            const counted_messages = try alloc.alloc(bool, wait_messages.items.len);
            defer alloc.free(counted_messages);
            @memset(counted_messages, false);

            const bytes = try formatGroupBlock(
                alloc,
                entries,
                group_indices.items,
                details,
                detail_indices,
                &output_sources,
                group_summary,
                wait_messages.items,
                counted_messages,
                focused_entry_id,
                collapse_tool_calls,
                cols,
                style,
                styles,
            );
            hideCountedMessages(projection, wait_messages.items, counted_messages);
            if (bytes.bytes.len == 0) {
                alloc.free(bytes.bytes);
                alloc.free(bytes.lines);
            } else try projection.setOwnedGroup(alloc, index, bytes);
            index += 1;
            continue;
        }

        const detail = detailForEntry(details, detail_indices, entry_id, stats);
        if (statusNamesAsk(entries[index], detail)) {
            if (try stoppedQuestionRow(alloc, detail, entry_id, cols, style)) |row| try projection.setOwnedGroup(alloc, index, row);
            index += 1;
            continue;
        }

        const first_index = index;
        const updates_run = isSubagentUpdateRow(detail);
        var status_indices: std.ArrayList(usize) = .empty;
        defer status_indices.deinit(alloc);
        var summary: Summary = .{};
        var first_left_out: ?usize = null;

        while (index < entries.len) : (index += 1) {
            try build_checkpoint.tick(checkpoint);
            if (!transcript_blocks.isEntryVisibleInCompactPresentation(entries[index])) continue;
            if (presentation_group_indices[index] != null) break;
            if (toolStatusEntryId(entries[index])) |group_entry_id| {
                const group_detail = detailForEntry(details, detail_indices, group_entry_id, stats);
                if (isSubagentUpdateRow(group_detail) and projection.entry_actions.items[index] == .hide) continue;
                switch (runRow(entries[index], group_detail, updates_run)) {
                    .joins => {},
                    .stays_out => {
                        if (first_left_out == null) first_left_out = index;
                        continue;
                    },
                    .ends => break,
                }
                observeTool(&summary, group_detail);
                try status_indices.append(alloc, index);
                projection.entry_actions.items[index] = .hide;
                continue;
            }
            if (isAttachedEntry(entries[index])) {
                projection.entry_actions.items[index] = .hide;
                continue;
            }
            if (!isTransparentCompactEntry(entries[index])) break;
        }
        var wait_messages: std.ArrayList(usize) = .empty;
        defer wait_messages.deinit(alloc);
        try joinWaitChain(alloc, projection, entries, details, detail_indices, presentation_group_indices, presentation_groups.items, &status_indices, &summary, &wait_messages);
        const counted_messages = try alloc.alloc(bool, wait_messages.items.len);
        defer alloc.free(counted_messages);
        @memset(counted_messages, false);

        const bytes = try formatGroupBlock(
            alloc,
            entries,
            status_indices.items,
            details,
            detail_indices,
            &output_sources,
            summary,
            wait_messages.items,
            counted_messages,
            focused_entry_id,
            collapse_tool_calls,
            cols,
            style,
            styles,
        );
        hideCountedMessages(projection, wait_messages.items, counted_messages);
        if (bytes.bytes.len == 0) {
            alloc.free(bytes.bytes);
            alloc.free(bytes.lines);
        } else try projection.setOwnedGroup(alloc, first_index, bytes);
        if (first_left_out) |left_out| index = left_out;
    }

    try recapTurnSummaries(alloc, projection, entries, details, detail_indices, cols, checkpoint);
}

fn shownNoticeForTest(topic: []const u8, tone: types.NoticeTone, body: []const u8) TranscriptEntry {
    return .{ .semantic_notice = .{ .id = 2, .topic = topic, .tone = tone, .body = body, .visibility = .compact_and_full } };
}

fn readsAroundForTest(middle: TranscriptEntry) struct { entries: [4]TranscriptEntry, details: [3]ToolDetailRecord } {
    var details = [_]ToolDetailRecord{
        storyReadDetailForTest(1, "a.txt"),
        storyReadDetailForTest(3, "b.txt"),
        storyReadDetailForTest(4, "c.txt"),
    };
    for (&details) |*detail| detail.presentation_group_id = .{ .turn_id = 2, .anchor_step_id = 3 };
    return .{
        .entries = .{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read a.txt\n", .class = .tool_status } },
            middle,
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Read b.txt\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 4, .bytes = "● Read c.txt\n", .class = .tool_status } },
        },
        .details = details,
    };
}

fn expectReadRowsForTest(alloc: std.mem.Allocator, middle: TranscriptEntry, expected: []const u8) !void {
    const reads = readsAroundForTest(middle);
    const text = try groupTextForTest(alloc, &reads.entries, &reads.details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected, std.mem.trim(u8, text, "\n"));
}

fn textEntryForTest(alloc: std.mem.Allocator, text: []const u8, operational: bool) !TranscriptEntry {
    var segments: transcript_blocks.AssistantTurnSegments = .{};
    try segments.text.appendSlice(alloc, text);
    return .{ .assistant_turn = .{ .id = 2, .operational = operational, .segments = segments } };
}

test "a notice the main screen shows in the middle of a turn starts a new row for the calls after it" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, middle: TranscriptEntry };
    const cases = [_]Case{
        .{ .name = "compaction", .middle = shownNoticeForTest("", .success, "Context compacted (10s)") },
        .{ .name = "provider reason while fx waits", .middle = shownNoticeForTest("system", .warning, "API access denied · HTTP 403") },
        .{ .name = "effort chosen during the turn", .middle = shownNoticeForTest("", .neutral, "Next turn will use reasoning effort high for acme/thinker") },
        .{ .name = "Vision outage", .middle = shownNoticeForTest("vision", .@"error", "Tip: Vision is unavailable right now.") },
        .{ .name = "message the user sent", .middle = .{ .user_turn = .{ .id = 2, .turn = .{ .text = @constCast("Read the rest too.") } } } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try expectReadRowsForTest(alloc, case.middle, "● Read a.txt\n● Read b.txt, c.txt");
        const reads = readsAroundForTest(case.middle);
        var projection = try build(alloc, &reads.entries, &reads.details, 120);
        defer projection.deinit(alloc);
        try std.testing.expect(projection.entry_actions.items[1] == .keep);
        try std.testing.expect(projection.entry_actions.items[2] == .override);
        try std.testing.expect(projection.entry_actions.items[3] == .hide);
    }
}

test "a notice the main screen hides keeps the calls around it in one row" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, middle: TranscriptEntry };
    const cases = [_]Case{
        .{ .name = "Ctrl+O only", .middle = .{ .semantic_notice = .{ .id = 2, .topic = "model call", .tone = .neutral, .body = "21:25:41 · thinker · 0.0 s", .visibility = .full_only } } },
        .{ .name = "hidden by a display clear", .middle = .{ .semantic_notice = .{ .id = 2, .topic = "", .tone = .success, .body = "Context compacted (10s)", .visibility = .compact_and_full, .inline_hidden = true } } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try expectReadRowsForTest(alloc, case.middle, "● Read a.txt, b.txt, c.txt");
    }
}

test "a line fx writes between steps starts a new row for the calls after it" {
    const alloc = std.testing.allocator;
    const Case = struct { site: []const u8, line: []const u8 };
    const cases = [_]Case{
        .{ .site = "image catalog down", .line = "fx couldn't connect to the AI Gateway to load the model catalog, so images from tools aren't reaching the model until it loads. Check your network connection or firewall." },
        .{ .site = "malformed tool call retry", .line = "The model's tool call could not be read (provider reason: MALFORMED_FUNCTION_CALL). Asking it to try again." },
        .{ .site = "length-limited resend", .line = "The reply ran out of output tokens before any text. Retrying with a higher limit." },
        .{ .site = "empty-reply nudge", .line = "The model stopped without a reply (provider reason: UNEXPECTED_TOOL_CALL). Asking it to continue." },
    };
    for (cases) |case| {
        errdefer std.debug.print("site: {s}\n", .{case.site});
        var middle = try textEntryForTest(alloc, case.line, true);
        defer middle.assistant_turn.segments.deinit(alloc);
        try expectReadRowsForTest(alloc, middle, "● Read a.txt\n● Read b.txt, c.txt");
    }
}

test "the model's text between calls of one group keeps them in one row" {
    const alloc = std.testing.allocator;
    var middle = try textEntryForTest(alloc, "provider bridge", false);
    defer middle.assistant_turn.segments.deinit(alloc);
    try expectReadRowsForTest(alloc, middle, "● Read a.txt, b.txt, c.txt");
}

test "Ctrl+O still gives each call around a notice its own line, in order" {
    const alloc = std.testing.allocator;
    const reads = readsAroundForTest(shownNoticeForTest("", .success, "Context compacted (10s)"));
    var expanded = try buildExpandedStyledInterruptible(alloc, &reads.entries, &reads.details, 120, null);
    defer expanded.deinit(alloc);
    const actions = expanded.entry_actions.items;
    try std.testing.expect(actions[1] == .keep);
    for ([_]usize{ 0, 2, 3 }, [_][]const u8{ "a.txt", "b.txt", "c.txt" }) |index, path| {
        try std.testing.expect(actions[index] == .override);
        try std.testing.expect(std.mem.find(u8, actions[index].override.bytes, path) != null);
    }
}

fn recapTurnSummaries(
    alloc: std.mem.Allocator,
    projection: *Projection,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    for (entries, 0..) |entry, entry_index| {
        try build_checkpoint.tick(checkpoint);
        const raw = switch (entry) {
            .raw_bytes => |value| value,
            else => continue,
        };
        if (raw.class != .turn_summary or projection.entry_actions.items[entry_index] != .keep) continue;
        if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        const recapped = try recapTurnSummary(alloc, entries, details, detail_indices, entry_index, cols) orelse continue;
        try projection.setOwnedOverride(alloc, entry_index, .turn_summary, recapped);
    }
}

test "collapsed tool groups render only the summary header" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = @constCast("● Read file\n"), .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = @constCast("● List files\n"), .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read },
        .{ .entry_id = 2, .tool_name = @constCast("list_files"), .activity_kind = .list },
    };

    var projection = try buildStyledFocused(alloc, &entries, &details, 120, null, true, .{}, .{});
    defer projection.deinit(alloc);
    const block = projection.entry_actions.items[0].override.bytes;
    try std.testing.expectEqualStrings("● Read a file, searched", block);
    try std.testing.expect(projection.entry_actions.items[1] == .hide);
}

test "tool relationship grouping retries cleanly after cancellation" {
    const alloc = std.testing.allocator;
    const entries = try alloc.alloc(TranscriptEntry, 5_000);
    defer alloc.free(entries);
    for (entries, 0..) |*entry, index| {
        entry.* = .{ .raw_bytes = .{
            .id = @intCast(index + 1),
            .bytes = @constCast("retained\n"),
        } };
    }
    const Probe = struct {
        fn pending(_: *anyopaque) bool {
            return true;
        }
    };
    var context: u8 = 0;
    var checkpoint = build_checkpoint.BuildCheckpoint.init(&context, Probe.pending);

    try std.testing.expectError(
        error.InputPending,
        buildExpandedRelationshipsInterruptible(alloc, entries, &.{}, &checkpoint),
    );
    var retry = try buildExpandedRelationshipsInterruptible(alloc, entries, &.{}, null);
    defer retry.deinit(alloc);
    try std.testing.expectEqual(entries.len, retry.entry_actions.items.len);
    try std.testing.expect(retry.entry_actions.items[0] == .keep);
    try std.testing.expect(retry.entry_actions.items[entries.len - 1] == .keep);
}

test "group header says what the group did, and a failed call's row says it failed" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read runtime.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Edited main.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran zig build\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .failed },
        .{ .entry_id = 3, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expectEqualStrings(
        "● Ran a command, read a file ✓\n" ++
            "├ Read runtime.zig\n" ++
            "├ Edited main.zig\n" ++
            "└ Ran \x1b[38;5;252mzig\x1b[39m build",
        projection.entry_actions.items[0].override.bytes,
    );
    try std.testing.expect(projection.entry_actions.items[1] == .hide);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
    try std.testing.expectEqual(types.ToolActivityKind.read, details[0].activity_kind.?);
}

test "grouped subagent status keeps the vertical continuation for middle rows" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Subagent working · inspect auth\n  glm-5.3-flash · max\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Subagent working · inspect auth\n  glm-5.3-flash · max\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Subagent working · inspect auth\n  glm-5.3-flash · max\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Subagent working · inspect auth\n  glm-5.3-flash · max\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent },
        .{ .entry_id = 2, .tool_name = @constCast("subagent"), .activity_kind = .subagent },
        .{ .entry_id = 3, .tool_name = @constCast("subagent"), .activity_kind = .subagent },
        .{ .entry_id = 4, .tool_name = @constCast("subagent"), .activity_kind = .subagent },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Used subagents\n" ++
            "├ Subagent working\n│ glm-5.3-flash · max\n" ++
            "├ Subagent working\n│ glm-5.3-flash · max\n" ++
            "├ Subagent working\n│ glm-5.3-flash · max\n" ++
            "└ Subagent working\n  glm-5.3-flash · max",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "group summary uses singular and plural subagent labels" {
    const alloc = std.testing.allocator;
    var summary: Summary = .{ .total = 2 };
    summary.categories[command_category_index] = 1;
    summary.categories[subagent_category_index] = 1;
    const single = try formatGroupSummary(alloc, summary);
    defer alloc.free(single);
    try std.testing.expectEqualStrings("● 2 tool calls · 1 command · 1 subagent call", single);

    summary = .{ .total = 5 };
    summary.categories[command_category_index] = 2;
    summary.categories[subagent_category_index] = 3;
    const plural = try formatGroupSummary(alloc, summary);
    defer alloc.free(plural);
    try std.testing.expectEqualStrings("● 5 tool calls · 3 subagent calls · 2 commands", plural);
}

test "small minimal tool groups surface canonical action targets" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read\x1b[0m \x1b[38;5;245mruntime.zig\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched\x1b[0m \x1b[38;5;245msnapshot\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Editing\x1b[0m \x1b[38;5;245mstore.zig\x1b[0m\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("grep_files"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = null },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Editing a file, read a file, searched\n" ++
            "├ Read runtime.zig\n" ++
            "├ Searched snapshot\n" ++
            "└ Editing store.zig",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "accentTrailingDiffStats re-applies add and remove marker styles" {
    const alloc = std.testing.allocator;
    const saved_added = ui_render.diff_added_marker_style;
    const saved_removed = ui_render.diff_removed_marker_style;
    defer ui_render.diff_added_marker_style = saved_added;
    defer ui_render.diff_removed_marker_style = saved_removed;
    ui_render.diff_added_marker_style = "[G]";
    ui_render.diff_removed_marker_style = "[R]";

    const added = try accentTrailingDiffStats(alloc, "Wrote note.txt +143", "");
    defer alloc.free(added);
    try std.testing.expectEqualStrings("Wrote note.txt [G]+143\x1b[0m", added);

    const removed = try accentTrailingDiffStats(alloc, "Edited main.zig -27", "");
    defer alloc.free(removed);
    try std.testing.expectEqualStrings("Edited main.zig [R]-27\x1b[0m", removed);

    const both = try accentTrailingDiffStats(alloc, "Edited main.zig +12 / -3", "[dim]");
    defer alloc.free(both);
    try std.testing.expectEqualStrings("Edited main.zig [G]+12\x1b[0m[dim] / [R]-3\x1b[0m", both);

    const compact = try accentTrailingDiffStats(alloc, "Edited main.zig +12/-3", "[dim]");
    defer alloc.free(compact);
    try std.testing.expectEqualStrings("Edited main.zig [G]+12\x1b[0m[dim]/[R]-3\x1b[0m", compact);
    try std.testing.expectEqual(DiffTotals{ .added = 12, .removed = 3 }, diffTotalsOfPhrase("Edited main.zig +12/-3"));

    const bare_slash = try accentTrailingDiffStats(alloc, "Wrote notes/-3", "");
    defer alloc.free(bare_slash);
    try std.testing.expectEqualStrings("Wrote notes/-3", bare_slash);

    const plain = try accentTrailingDiffStats(alloc, "Read runtime.zig", "");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("Read runtime.zig", plain);

    const not_a_stat = try accentTrailingDiffStats(alloc, "Wrote notes v2", "");
    defer alloc.free(not_a_stat);
    try std.testing.expectEqualStrings("Wrote notes v2", not_a_stat);

    ui_render.diff_added_marker_style = "";
    ui_render.diff_removed_marker_style = "";
    const unstyled = try accentTrailingDiffStats(alloc, "Wrote note.txt +143", "");
    defer alloc.free(unstyled);
    try std.testing.expectEqualStrings("Wrote note.txt +143", unstyled);
}

test "a group's rows keep their diff count accents, and a collapsed group's header keeps the totals" {
    const alloc = std.testing.allocator;
    const saved_added = ui_render.diff_added_marker_style;
    const saved_removed = ui_render.diff_removed_marker_style;
    defer ui_render.diff_added_marker_style = saved_added;
    defer ui_render.diff_removed_marker_style = saved_removed;
    ui_render.diff_added_marker_style = "[G]";
    ui_render.diff_removed_marker_style = "[R]";

    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read\x1b[0m \x1b[38;5;245mruntime.zig\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Wrote\x1b[0m \x1b[38;5;245mnote.txt\x1b[0m \x1b[38;2;48;164;108m+143\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Edited\x1b[0m \x1b[38;5;245mmain.zig\x1b[0m \x1b[38;2;48;164;108m+12\x1b[0m \x1b[38;5;245m/\x1b[0m \x1b[38;2;229;72;77m-3\x1b[0m\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("write_file"), .activity_kind = .write, .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Edited files, read a file\n" ++
            "├ Read runtime.zig\n" ++
            "├ Wrote note.txt [G]+143\x1b[0m\n" ++
            "└ Edited main.zig [G]+12\x1b[0m/[R]-3\x1b[0m",
        projection.entry_actions.items[0].override.bytes,
    );

    var collapsed = try buildWithStyleAndStats(alloc, &entries, &details, 120, null, true, .{}, .{}, .compact, null, null);
    defer collapsed.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Edited files [G]+155\x1b[0m [R]-3\x1b[0m, read a file",
        collapsed.entry_actions.items[0].override.bytes,
    );
}

test "collapsed tool group keeps diff counts when the path is clipped" {
    const alloc = std.testing.allocator;
    const saved_added = ui_render.diff_added_marker_style;
    const saved_removed = ui_render.diff_removed_marker_style;
    defer ui_render.diff_added_marker_style = saved_added;
    defer ui_render.diff_removed_marker_style = saved_removed;
    ui_render.diff_added_marker_style = "[G]";
    ui_render.diff_removed_marker_style = "[R]";

    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Wrote\x1b[0m \x1b[38;5;245mdocs/release-notes/very-long-release-note-file-name.md\x1b[0m \x1b[38;2;48;164;108m+143\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Edited\x1b[0m \x1b[38;5;245msrc/ui/transcript/tool_group_projection.zig\x1b[0m \x1b[38;2;229;72;77m-27\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Edited\x1b[0m \x1b[38;5;245msrc/ui/transcript/tool_group_projection.zig\x1b[0m \x1b[38;2;48;164;108m+12\x1b[0m \x1b[38;5;245m/\x1b[0m \x1b[38;2;229;72;77m-3\x1b[0m\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("write_file"), .activity_kind = .write, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed },
    };
    const cols: u16 = 40;

    var projection = try build(alloc, &entries, &details, cols);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;

    try std.testing.expectEqualStrings(
        "● Edited files\n" ++
            "├ Wrote very-long-release-note-fil… [G]+143\x1b[0m\n" ++
            "└ Edited tool_group_p… [G]+12\x1b[0m/[R]-30\x1b[0m · 2 edits",
        bytes,
    );
    var rows = std.mem.splitScalar(u8, bytes, '\n');
    _ = rows.next();
    while (rows.next()) |row| {
        try std.testing.expectEqual(@as(usize, cols), try widthWithoutTestMarkersForTest(alloc, row));
    }
}

test "a collapsed group's header counts a failure its turn ended on" {
    const alloc = std.testing.allocator;
    const read_args = "{\"path\":\"/w/README.md\"}";
    const edit_args = "{\"path\":\"/w/README.md\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /w/README.md\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Failed /w/README.md: old_string not found in file\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "  2s", .class = .turn_summary } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast(read_args), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(edit_args), .outcome = .failed },
    };
    {
        var collapsed = try buildWithStyleAndStats(alloc, &entries, &details, 120, null, true, .{}, .{}, .compact, null, null);
        defer collapsed.deinit(alloc);
        const header = collapsed.entry_actions.items[0].override.bytes;
        errdefer std.debug.print("collapsed:\n{s}\n", .{header});
        try std.testing.expectEqualStrings("● Read a file · 1 failed", header);
    }
    {
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("expanded:\n{s}\n", .{text});
        try std.testing.expectEqualStrings("● Read a file", firstLineForTest(text));
        try std.testing.expect(std.mem.find(u8, text, "└ Couldn't edit README.md · old_string not found in file") != null);
    }
    {
        var mid_turn = try buildWithStyleAndStats(alloc, entries[0..2], &details, 120, null, true, .{}, .{}, .compact, null, null);
        defer mid_turn.deinit(alloc);
        const header = mid_turn.entry_actions.items[0].override.bytes;
        errdefer std.debug.print("mid turn:\n{s}\n", .{header});
        try std.testing.expectEqualStrings("● Read a file", header);
    }
}

test "a collapsed group's header keeps its edits' diff counts" {
    const alloc = std.testing.allocator;
    const saved_added = ui_render.diff_added_marker_style;
    const saved_removed = ui_render.diff_removed_marker_style;
    defer ui_render.diff_added_marker_style = saved_added;
    defer ui_render.diff_removed_marker_style = saved_removed;
    ui_render.diff_added_marker_style = "[G]";
    ui_render.diff_removed_marker_style = "[R]";

    const path = "packages/render-pipeline/transcript-projection/grouped-rows/edit-row-fixture.ts";
    const other = "packages/render-pipeline/transcript-projection/grouped-rows/edit-row-other.ts";
    const arguments = "{\"path\":\"" ++ path ++ "\"}";
    const other_arguments = "{\"path\":\"" ++ other ++ "\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited " ++ path ++ " +1 / -1\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Edited " ++ other ++ " +1 / -1\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed, .arguments_json = @constCast(arguments) },
        .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed, .arguments_json = @constCast(other_arguments) },
    };
    const cols: u16 = 60;

    var projection = try build(alloc, &entries, &details, cols);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    const header = bytes[0 .. std.mem.findScalar(u8, bytes, '\n') orelse bytes.len];
    try std.testing.expectEqualStrings("● Edited files", header);

    var collapsed = try buildWithStyleAndStats(alloc, &entries, &details, cols, null, true, .{}, .{}, .compact, null, null);
    defer collapsed.deinit(alloc);
    try std.testing.expectEqualStrings("● Edited files [G]+2\x1b[0m [R]-2\x1b[0m", collapsed.entry_actions.items[0].override.bytes);
}

test "a failed call whose row does not say so gets a failure mark" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Reading missing.txt\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .failed },
    };
    var projection = try build(alloc, &entries, &details, 80);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings("● Reading missing.txt ✗", projection.entry_actions.items[0].override.bytes);
}

test "a failure that names no target keeps its whole phrase" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Failed: Reading missing.txt: Path not found: missing.txt\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .failed },
    };
    var projection = try build(alloc, &entries, &details, 100);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Failed: Reading missing.txt: Path not found: missing.txt",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "a command whose row still says Running gets no mark" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Running printf notice-test > ask-notice.txt\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .completed },
    };
    var projection = try build(alloc, &entries, &details, 80);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, bytes, "● Running "));
    try std.testing.expect(std.mem.find(u8, bytes, "✓") == null);
}

fn widthWithoutTestMarkersForTest(alloc: std.mem.Allocator, row: []const u8) !usize {
    const without_added = try std.mem.replaceOwned(u8, alloc, row, "[G]", "");
    defer alloc.free(without_added);
    const plain = try std.mem.replaceOwned(u8, alloc, without_added, "[R]", "");
    defer alloc.free(plain);
    return display_width.visibleWidthIgnoringAnsi(plain);
}

test "clipped diff counts fall back to a plain clip below half the row" {
    const alloc = std.testing.allocator;
    const saved_added = ui_render.diff_added_marker_style;
    const saved_removed = ui_render.diff_removed_marker_style;
    defer ui_render.diff_added_marker_style = saved_added;
    defer ui_render.diff_removed_marker_style = saved_removed;
    ui_render.diff_added_marker_style = "[G]";
    ui_render.diff_removed_marker_style = "[R]";

    const both = "● Edited\x1b[0m \x1b[38;5;245mmain.zig\x1b[0m \x1b[38;2;48;164;108m+12\x1b[0m \x1b[38;5;245m/\x1b[0m \x1b[38;2;229;72;77m-3\x1b[0m\n";
    const wide = "● Edited\x1b[0m \x1b[38;5;245m文档文档文档文档文档文档.md\x1b[0m \x1b[38;2;229;72;77m-7\x1b[0m\n";
    const cases = [_]struct { bytes: []const u8, cols: u16, row: []const u8 }{
        .{ .bytes = both, .cols = 18, .row = "● Edited m… [G]+12\x1b[0m/[R]-3\x1b[0m" },
        .{ .bytes = both, .cols = 14, .row = "● Edit… [G]+12\x1b[0m/[R]-3\x1b[0m" },
        .{ .bytes = both, .cols = 13, .row = "● Edited mai…" },
        .{ .bytes = both, .cols = 12, .row = "● Edited ma…" },
        .{ .bytes = wide, .cols = 20, .row = "● Edited 文档文… [R]-7\x1b[0m" },
    };
    for (cases) |case| {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = case.bytes, .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed },
        };
        var projection = try build(alloc, &entries, &details, case.cols);
        defer projection.deinit(alloc);
        const row = projection.entry_actions.items[0].override.bytes;
        errdefer std.debug.print("cols {d}: {s}\n", .{ case.cols, row });
        try std.testing.expect(std.mem.findScalar(u8, row, '\n') == null);
        try std.testing.expectEqualStrings(case.row, row);
        try std.testing.expect(try widthWithoutTestMarkersForTest(alloc, row) <= case.cols);
    }
}

test "grouped command lines shell-highlight verbs and numeric flags" {
    const alloc = std.testing.allocator;
    const saved_added = ui_render.diff_added_marker_style;
    const saved_removed = ui_render.diff_removed_marker_style;
    defer ui_render.diff_added_marker_style = saved_added;
    defer ui_render.diff_removed_marker_style = saved_removed;
    ui_render.diff_added_marker_style = "[G]";
    ui_render.diff_removed_marker_style = "[R]";

    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran\x1b[0m \x1b[38;5;245mcat log.txt | head -80\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Wrote\x1b[0m \x1b[38;5;245mnote.txt\x1b[0m \x1b[38;2;48;164;108m+2\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Wrote\x1b[0m \x1b[38;5;245mdetached.txt\x1b[0m \x1b[38;2;48;164;108m+7\x1b[0m\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("write_file"), .activity_kind = .write, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Wrote a file, ran a command ✓\n" ++
            "├ Ran \x1b[38;5;252mcat\x1b[39m log.txt \x1b[38;5;252m|\x1b[39m \x1b[38;5;252mhead\x1b[39m \x1b[38;5;250m-80\x1b[39m\n" ++
            "├ Wrote note.txt [G]+2\x1b[0m\n" ++
            "└ Wrote detached.txt +7",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "expanded tool group keeps diff count accents" {
    const alloc = std.testing.allocator;
    const saved_added = ui_render.diff_added_marker_style;
    const saved_removed = ui_render.diff_removed_marker_style;
    defer ui_render.diff_added_marker_style = saved_added;
    defer ui_render.diff_removed_marker_style = saved_removed;
    ui_render.diff_added_marker_style = "[G]";
    ui_render.diff_removed_marker_style = "[R]";

    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Wrote\x1b[0m \x1b[38;5;245mnote.txt\x1b[0m \x1b[38;2;48;164;108m+143\x1b[0m\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("write_file"), .activity_kind = .write, .outcome = .completed },
    };

    var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 80, null);
    defer projection.deinit(alloc);
    const expanded = projection.entry_actions.items[0].override.bytes;

    try std.testing.expectEqualStrings("● Wrote note.txt [G]+143\x1b[0m", expanded);
}

test "clipSummary closes only a link that its cut leaves open" {
    const alloc = std.testing.allocator;
    const Case = struct { text: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{
            .text = "\x1b]8;;file:///x\x07name\x1b]8;;\x07 and more text here",
            .want = "\x1b]8;;file:///x\x07name\x1b]8;;\x07 an\u{2026}\x1b[0m",
        },
        .{
            .text = "\x1b]8;id=1;file:///x\x1b\\name\x1b]8;id=1;\x1b\\ and more text here",
            .want = "\x1b]8;id=1;file:///x\x1b\\name\x1b]8;id=1;\x1b\\ an\u{2026}\x1b[0m",
        },
        .{
            .text = "\x1b]8;;file:///x\x1b\\name\x1b]8;;\x1b\\ \x1b]8;bad\x1b\\and more text",
            .want = "\x1b]8;;file:///x\x1b\\name\x1b]8;;\x1b\\ \x1b]8;bad\x1b\\an\u{2026}\x1b[0m",
        },
        .{
            .text = "\x1b]8;;file:///x\x1b\\namenamename\x1b]8;;\x1b\\",
            .want = "\x1b]8;;file:///x\x1b\\namenam\x1b]8;;\x1b\\\u{2026}\x1b[0m",
        },
    };
    for (cases) |case| {
        const clipped = try clipSummary(alloc, case.text, 8);
        defer alloc.free(clipped);
        try std.testing.expectEqualStrings(case.want, clipped);
    }
}

test "clipSummary clips styled text by visible width and closes open SGR" {
    const alloc = std.testing.allocator;

    const before_style = try clipSummary(alloc, "├ Wrote a/very/long/path/that/overflows.zig \x1b[32m+143\x1b[0m", 20);
    defer alloc.free(before_style);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(before_style) <= 20);
    try std.testing.expect(std.mem.find(u8, before_style, "\x1b") == null);

    const inside_style = try clipSummary(alloc, "├ Wrote x \x1b[32m+143\x1b[0m", 13);
    defer alloc.free(inside_style);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(inside_style) <= 13);
    try std.testing.expect(std.mem.endsWith(u8, inside_style, "\x1b[0m"));
}

test "minimal tool groups keep instruction refresh neutral and denials visible" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "⊘ Denied by auto agent zig build\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "↻ Reading project instructions before continuing: runtime.zig\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("terminal"), .activity_kind = .command, .outcome = .denied },
        .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .deferred },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Denied by auto agent \x1b[38;5;252mzig\x1b[39m build",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "minimal tool group counts instruction refresh attempts without failure counts" {
    const alloc = std.testing.allocator;
    var summary = Summary{};
    for (0..3) |_| {
        observeTool(&summary, &.{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .activity_kind = .command,
            .outcome = .deferred,
        });
    }
    const header = try formatGroupHeader(alloc, summary, 120, .{});
    defer alloc.free(header);

    try std.testing.expectEqualStrings("● 3 tool calls · 3 commands", header);
}

test "focused tool remains counted but is omitted from stable child rows" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read runtime.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Running zig build test\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("run_command"), .activity_kind = .command },
    };

    var projection = try buildStyledFocused(alloc, &entries, &details, 120, 2, false, .{}, .{});
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Running a command, read a file\n├ Read runtime.zig",
        projection.entry_actions.items[0].override.bytes,
    );
    try std.testing.expect(projection.entry_actions.items[1] == .hide);
}

test "minimal command details expose running completed and failed process states" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Running\x1b[0m \x1b[38;5;245mrg snapshot\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran\x1b[0m \x1b[38;5;245mzig build\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran\x1b[0m \x1b[38;5;245mzig build test\x1b[0m\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = null },
        .{ .entry_id = 2, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed, .command_process_presentation = .{ .exit_code = 0 } },
        .{ .entry_id = 3, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed, .command_process_presentation = .{ .exit_code = 7 } },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Ran commands ✗\n" ++
            "├ Running \x1b[38;5;252mrg\x1b[39m snapshot\n" ++
            "├ Ran \x1b[38;5;252mzig\x1b[39m build\n" ++
            "└ Ran \x1b[38;5;252mzig\x1b[39m build test",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "a command still running when its call returned gets no check mark" {
    const alloc = std.testing.allocator;
    const done = "echo ready";
    const still = "sleep 30; printf done";
    const done_args = try alloc.print("{{\"command\":{f}}}", .{std.json.fmt(done, .{})});
    defer alloc.free(done_args);
    const still_args = try alloc.print("{{\"command\":{f}}}", .{std.json.fmt(still, .{})});
    defer alloc.free(still_args);
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran " ++ done ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Still running " ++ still ++ "\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .captured_command = true,
            .activity_kind = .command,
            .arguments_json = done_args,
            .command_display = @constCast(done),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
            .command_process_presentation = .{ .exit_code = 0 },
        },
        .{
            .entry_id = 2,
            .tool_name = @constCast("shell"),
            .captured_command = true,
            .activity_kind = .command,
            .arguments_json = still_args,
            .command_display = @constCast(still),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
        },
    };

    var group = try build(alloc, &entries, &details, 120);
    defer group.deinit(alloc);
    var painted: std.ArrayList(u8) = .empty;
    defer painted.deinit(alloc);
    for (group.entry_actions.items) |action| switch (action) {
        .override => |override| {
            try painted.appendSlice(alloc, override.bytes);
            try painted.append(alloc, '\n');
        },
        else => {},
    };
    const group_text = try visibleLinesForTest(alloc, painted.items, 120);
    defer alloc.free(group_text);
    errdefer std.debug.print("group:\n{s}\n", .{group_text});
    const trimmed = std.mem.trim(u8, group_text, "\n");
    try std.testing.expectEqualStrings("● Still running echo, sleep, printf · 2 calls", trimmed);

    var single = try build(alloc, entries[1..], details[1..], 120);
    defer single.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Still running \x1b[38;5;252msleep\x1b[39m, \x1b[38;5;252mprintf\x1b[39m",
        single.entry_actions.items[0].override.bytes,
    );
}

test "edit rows name the file, and changes to one file share a row" {
    const alloc = std.testing.allocator;
    const main_path = "/Users/example/fx/src/main.zig";
    const notes_path = "/Users/example/fx/notes.md";
    const app_path = "/Users/example/fx/src/app.zig";
    const edit_args = "{\"path\":\"" ++ main_path ++ "\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const write_args = "{\"path\":\"" ++ notes_path ++ "\",\"content\":\"x\"}";
    const failed_args = "{\"path\":\"" ++ app_path ++ "\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited " ++ main_path ++ " +4 / -2\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Wrote " ++ notes_path ++ " +7\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Edited " ++ main_path ++ " +1 / -1\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Failed " ++ app_path ++ ": old_string not found\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(edit_args), .resolved_path = @constCast(main_path), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("write_file"), .activity_kind = .write, .arguments_json = @constCast(write_args), .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(edit_args), .resolved_path = @constCast(main_path), .outcome = .completed },
        .{ .entry_id = 4, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(failed_args), .outcome = .failed },
    };

    var group = try build(alloc, &entries, &details, 120);
    defer group.deinit(alloc);
    var painted: std.ArrayList(u8) = .empty;
    defer painted.deinit(alloc);
    for (group.entry_actions.items) |action| switch (action) {
        .override => |override| {
            try painted.appendSlice(alloc, override.bytes);
            try painted.append(alloc, '\n');
        },
        else => {},
    };
    const group_text = try visibleLinesForTest(alloc, painted.items, 120);
    defer alloc.free(group_text);
    errdefer std.debug.print("group:\n{s}\n", .{group_text});
    const trimmed = std.mem.trim(u8, group_text, "\n");
    try std.testing.expect(std.mem.find(u8, trimmed, "├ Edited main.zig +5/-3 · 2 edits\n") != null);
    try std.testing.expect(std.mem.find(u8, trimmed, "├ Wrote notes.md +7\n") != null);
    try std.testing.expect(std.mem.find(u8, trimmed, "└ Couldn't edit app.zig") != null);
    try std.testing.expect(std.mem.find(u8, trimmed, "old_string") == null);
    try std.testing.expect(std.mem.find(u8, trimmed, "/Users/example") == null);
    try std.testing.expect(std.mem.find(u8, painted.items, "\x1b]8;;file://" ++ main_path ++ "\x1b\\main.zig" ++ link_close) != null);

    var single = try build(alloc, entries[0..1], details[0..1], 120);
    defer single.deinit(alloc);
    const single_line = try std.mem.concat(alloc, u8, &.{ single.entry_actions.items[0].override.bytes, "\n" });
    defer alloc.free(single_line);
    const single_text = try visibleLinesForTest(alloc, single_line, 120);
    defer alloc.free(single_text);
    try std.testing.expectEqualStrings("● Edited main.zig +4/-2", std.mem.trim(u8, single_text, "\n"));

    const same_entries = [_]TranscriptEntry{ entries[0], entries[2] };
    const same_details = [_]ToolDetailRecord{ details[0], details[2] };
    var same = try build(alloc, &same_entries, &same_details, 120);
    defer same.deinit(alloc);
    const same_line = try std.mem.concat(alloc, u8, &.{ same.entry_actions.items[0].override.bytes, "\n" });
    defer alloc.free(same_line);
    const same_text = try visibleLinesForTest(alloc, same_line, 120);
    defer alloc.free(same_text);
    try std.testing.expectEqualStrings("● Edited main.zig +5/-3 · 2 edits", std.mem.trim(u8, same_text, "\n"));
}

test "an edit row adds up its counts when core names the file another way" {
    const alloc = std.testing.allocator;
    const odd = "/Users/example/fx/odd\tname.zig";
    const odd_args = "{\"path\":\"/Users/example/fx/odd\\tname.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const first = try alloc.print("● Edited {f} +4 / -2\n", .{text_utils.terminalSafe(odd)});
    defer alloc.free(first);
    const second = try alloc.print("● Edited {f} +1 / -1\n", .{text_utils.terminalSafe(odd)});
    defer alloc.free(second);
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = first, .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = second, .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(odd_args), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(odd_args), .outcome = .completed },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Edited odd\\x09name.zig +5/-3 · 2 edits", std.mem.trim(u8, text, "\n"));
    }
    {
        const args = "{\"path\":\"/Users/example/fx/src/main.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}";
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited …/src/main.zig +4 / -2\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Edited …/src/main.zig +1 / -1\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(args), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(args), .outcome = .completed },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Edited main.zig +5/-3 · 2 edits", std.mem.trim(u8, text, "\n"));
    }
}

test "a file outside the project shows by its name when core names its real path" {
    const alloc = std.testing.allocator;
    const write_args = "{\"path\":\"/tmp/steer-ab2.ts\",\"content\":\"x\"}";
    const read_args = "{\"path\":\"/tmp/followup-checks.sh\"}";
    const body_args = "{\"path\":\"/tmp/pr-body-steer.md\",\"content\":\"x\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Wrote /private/tmp/steer-ab2.ts +80\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /private/tmp/followup-checks.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Wrote /private/tmp/pr-body-steer.md +7 / -3\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("write_file"), .activity_kind = .write, .arguments_json = @constCast(write_args), .resolved_path = @constCast("/private/tmp/steer-ab2.ts"), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast(read_args), .resolved_path = @constCast("/private/tmp/followup-checks.sh"), .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("write_file"), .activity_kind = .write, .arguments_json = @constCast(body_args), .resolved_path = @constCast("/private/tmp/pr-body-steer.md"), .outcome = .completed },
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    var rows = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\n"), '\n');
    _ = rows.next();
    try std.testing.expectEqualStrings("├ Wrote steer-ab2.ts +80", rows.next().?);
    try std.testing.expectEqualStrings("├ Read followup-checks.sh", rows.next().?);
    try std.testing.expectEqualStrings("└ Wrote pr-body-steer.md +7/-3", rows.next().?);
    var compact = try build(alloc, &entries, &details, 120);
    defer compact.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact.entry_actions.items[0].override.bytes, "file:///private/tmp/steer-ab2.ts") != null);

    const linked = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Wrote /Users/example/real/notes.ts +3\n", .class = .tool_status } }};
    const linked_details = [_]ToolDetailRecord{.{ .entry_id = 1, .tool_name = @constCast("write_file"), .activity_kind = .write, .arguments_json = @constCast("{\"path\":\"/Users/example/link/notes.ts\",\"content\":\"x\"}"), .outcome = .completed }};
    const linked_text = try groupTextForTest(alloc, &linked, &linked_details);
    defer alloc.free(linked_text);
    try std.testing.expectEqualStrings("● Wrote notes.ts +3", std.mem.trim(u8, linked_text, "\n"));

    const running = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Writing /private/tmp/pr-body-steer.md\n", .class = .tool_status } }};
    const running_details = [_]ToolDetailRecord{.{ .entry_id = 1, .tool_name = @constCast("write_file"), .activity_kind = .write, .arguments_json = @constCast(body_args) }};
    const running_text = try groupTextForTest(alloc, &running, &running_details);
    defer alloc.free(running_text);
    try std.testing.expectEqualStrings("● Writing pr-body-steer.md", std.mem.trim(u8, running_text, "\n"));

    var expanded = try buildExpandedStyledInterruptible(alloc, &entries, &details, 120, null);
    defer expanded.deinit(alloc);
    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(alloc);
    for (expanded.entry_actions.items, entries) |action, entry| switch (action) {
        .override => |override| try full.appendSlice(alloc, override.bytes),
        .keep => try full.appendSlice(alloc, entry.raw_bytes.bytes),
        else => {},
    };
    try std.testing.expect(std.mem.find(u8, full.items, "/private/tmp/steer-ab2.ts") != null);
    try std.testing.expect(std.mem.find(u8, full.items, "/private/tmp/pr-body-steer.md") != null);
}

test "a denied or cancelled change keeps its own row beside the file's edits" {
    const alloc = std.testing.allocator;
    const path = "/Users/example/fx/src/main.zig";
    const args = "{\"path\":\"" ++ path ++ "\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const edited = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● Edited " ++ path ++ " +3 / -2\n", .class = .tool_status } };
    const denied = TranscriptEntry{ .raw_bytes = .{ .id = 2, .bytes = "● Denied edit " ++ path ++ "\n", .class = .tool_status } };
    const cancelled = TranscriptEntry{ .raw_bytes = .{ .id = 3, .bytes = "● Cancelled edit " ++ path ++ "\n", .class = .tool_status } };
    const running = TranscriptEntry{ .raw_bytes = .{ .id = 4, .bytes = "● Editing " ++ path ++ "\n", .class = .tool_status } };
    const edited_detail = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(args), .outcome = .completed };
    const denied_detail = ToolDetailRecord{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(args), .outcome = .denied };
    const cancelled_detail = ToolDetailRecord{ .entry_id = 3, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(args), .outcome = .cancelled };
    const running_detail = ToolDetailRecord{ .entry_id = 4, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(args) };

    const orders = [_][2]usize{ .{ 0, 1 }, .{ 1, 0 } };
    const pair_entries = [_]TranscriptEntry{ edited, denied };
    const pair_details = [_]ToolDetailRecord{ edited_detail, denied_detail };
    for (orders) |order| {
        const entries = [_]TranscriptEntry{ pair_entries[order[0]], pair_entries[order[1]] };
        const details = [_]ToolDetailRecord{ pair_details[order[0]], pair_details[order[1]] };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Edited main.zig +3/-2") != null);
        try std.testing.expect(std.mem.find(u8, text, "Denied edit main.zig") != null);
        try std.testing.expect(std.mem.find(u8, text, " edits") == null);
    }

    {
        const entries = [_]TranscriptEntry{ edited, cancelled };
        const details = [_]ToolDetailRecord{ edited_detail, cancelled_detail };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Edited main.zig +3/-2") != null);
        try std.testing.expect(std.mem.find(u8, text, " edits") == null);
    }

    {
        const entries = [_]TranscriptEntry{ edited, running };
        const details = [_]ToolDetailRecord{ edited_detail, running_detail };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expectEqualStrings("● Editing main.zig +3/-2 · 2 edits", std.mem.trim(u8, text, "\n"));
    }
}

test "a failed call says what it tried, and why only when its turn ended on it" {
    const alloc = std.testing.allocator;
    const skill_args = "{\"open\":\"fx-commit\"}";
    const failed_skill = TranscriptEntry{ .raw_bytes = .{
        .id = 1,
        .bytes = "● Failed fx-commit: Skill \"fx-commit\" is ambiguous. Retry with the name and one advertised location: \"/a/fx-commit\", \"/b/fx-commit\"\n",
        .class = .tool_status,
    } };
    const failed_skill_detail = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("toolbox"), .activity_kind = .read, .arguments_json = @constCast(skill_args), .outcome = .failed };
    const turn_ended = TranscriptEntry{ .raw_bytes = .{ .id = 99, .bytes = "  2s", .class = .turn_summary } };

    {
        const text = try groupTextForTest(alloc, &.{failed_skill}, &.{failed_skill_detail});
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Couldn't open fx-commit", std.mem.trim(u8, text, "\n"));
    }
    {
        const text = try groupTextForTest(alloc, &.{ failed_skill, turn_ended }, &.{failed_skill_detail});
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Couldn't open fx-commit · Skill \"fx-commit\" is ambiguous", firstLineForTest(text));
    }

    const path = "/Users/example/fx/src/main.zig";
    const read_args = "{\"path\":\"/Users/example/fx/src/app.zig\"}";
    const edit_args = "{\"path\":\"" ++ path ++ "\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /Users/example/fx/src/app.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Failed " ++ path ++ ": old_string not found in file\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Read /Users/example/fx/src/app.zig\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast(read_args), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(edit_args), .outcome = .failed },
        .{ .entry_id = 3, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast(read_args), .outcome = .completed },
    };
    {
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "failed") == null);
        try std.testing.expect(std.mem.find(u8, text, "└ Couldn't edit main.zig") != null);
        try std.testing.expect(std.mem.find(u8, text, "old_string") == null);
        try std.testing.expect(std.mem.find(u8, text, "✗") == null);
    }
    {
        var expanded = try buildExpandedStyledInterruptible(alloc, &entries, &details, 120, null);
        defer expanded.deinit(alloc);
        var shown: std.ArrayList(u8) = .empty;
        defer shown.deinit(alloc);
        for (expanded.entry_actions.items, entries) |action, entry| switch (action) {
            .override => |override| try shown.appendSlice(alloc, override.bytes),
            .keep => try shown.appendSlice(alloc, entry.raw_bytes.bytes),
            else => {},
        };
        try std.testing.expect(std.mem.find(u8, shown.items, "old_string not found in file") != null);
    }
    {
        const text = try groupTextForTest(alloc, &(entries ++ [_]TranscriptEntry{turn_ended}), &details);
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "old_string") == null);
    }

    {
        const entry = TranscriptEntry{ .raw_bytes = .{ .id = 4, .bytes = "● Failed more output\n", .class = .tool_status } };
        const detail = ToolDetailRecord{
            .entry_id = 4,
            .tool_name = @constCast("read_tool_result"),
            .activity_kind = .read,
            .arguments_json = @constCast("{\"handle\":\"h1\"}"),
            .result = @constCast("{\"error\":\"read_tool_result failed for handle h1: ResultHandleNotFound. Copy handles exactly.\"}"),
            .outcome = .failed,
        };
        const result_text = try groupTextForTest(alloc, &.{ entry, turn_ended }, &.{detail});
        defer alloc.free(result_text);
        try std.testing.expectEqualStrings("● Couldn't read more output · read_tool_result failed for handle h1: ResultHandleNotFound", firstLineForTest(result_text));
    }

    const mcp = TranscriptEntry{ .raw_bytes = .{ .id = 3, .bytes = "● Failed mcp_plain_getThreads: Invalid input. Labels need one item.\n", .class = .tool_status } };
    const mcp_detail = ToolDetailRecord{ .entry_id = 3, .tool_name = @constCast("mcp_plain_getThreads"), .activity_kind = .read, .arguments_json = @constCast("{}"), .outcome = .failed };
    const mcp_text = try groupTextForTest(alloc, &.{ mcp, turn_ended }, &.{mcp_detail});
    defer alloc.free(mcp_text);
    try std.testing.expectEqualStrings("● Couldn't run mcp_plain_getThreads · Invalid input", firstLineForTest(mcp_text));

    var narrow = try build(alloc, &.{ failed_skill, turn_ended }, &.{failed_skill_detail}, 40);
    defer narrow.deinit(alloc);
    const narrow_row = narrow.entry_actions.items[0].override.bytes;
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow_row) <= 40);
    try std.testing.expect(std.mem.find(u8, narrow_row, "Couldn't open fx-commit · ") != null);
    var tiny = try build(alloc, &.{ failed_skill, turn_ended }, &.{failed_skill_detail}, 30);
    defer tiny.deinit(alloc);
    const tiny_row = tiny.entry_actions.items[0].override.bytes;
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(tiny_row) <= 30);
    try std.testing.expect(std.mem.find(u8, tiny_row, " · ") == null);
}

test "a toolbox run of a built-in tool reads as a direct call of it, by the tool core names its record for" {
    const alloc = std.testing.allocator;
    const turn_ended = TranscriptEntry{ .raw_bytes = .{ .id = 99, .bytes = "  2s", .class = .turn_summary } };
    const Case = struct { status: []const u8, tool_name: []const u8, activity_kind: types.ToolActivityKind, arguments_json: ?[]const u8, outcome: types.ToolOutcomeKind, row: []const u8 };
    const cases = [_]Case{
        .{ .status = "● Failed http://127.0.0.1/page\n", .tool_name = "web_fetch", .activity_kind = .read, .arguments_json = null, .outcome = .failed, .row = "● Couldn't fetch page · 127.0.0.1" },
        .{ .status = "● Failed zig release notes\n", .tool_name = "web_search", .activity_kind = .read, .arguments_json = null, .outcome = .failed, .row = "● Couldn't search zig release notes" },
        .{ .status = "● Failed notes.txt\n", .tool_name = "read_file", .activity_kind = .read, .arguments_json = "{\"path\":\"notes.txt\"}", .outcome = .failed, .row = "● Couldn't read notes.txt" },
        .{ .status = "● Read notes.txt\n", .tool_name = "read_file", .activity_kind = .read, .arguments_json = "{\"path\":\"notes.txt\"}", .outcome = .completed, .row = "● Read notes.txt" },
        .{ .status = "● Failed mcp_fixture_echo\n", .tool_name = "toolbox", .activity_kind = .mcp, .arguments_json = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}", .outcome = .failed, .row = "● Couldn't use Fixture to echo" },
    };
    for (cases) |case| {
        const entry = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = case.status, .class = .tool_status } };
        const detail = ToolDetailRecord{
            .entry_id = 1,
            .tool_name = @constCast(case.tool_name),
            .activity_kind = case.activity_kind,
            .arguments_json = if (case.arguments_json) |value| @constCast(value) else null,
            .outcome = case.outcome,
        };
        const text = try groupTextForTest(alloc, &.{ entry, turn_ended }, &.{detail});
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expectEqualStrings(case.row, firstLineForTest(text));
    }
}

test "a failed call's mark and words take the failure style" {
    const alloc = std.testing.allocator;
    const style: SummaryStyle = .{ .text_style = "<text>", .reset_style = "<reset>", .failure_style = "<failure>" };
    const edit_args = "{\"path\":\"/w/main.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}";
    const read_args = "{\"path\":\"/w/app.zig\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /w/app.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Failed /w/main.zig: old_string not found\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast(read_args), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(edit_args), .outcome = .failed },
    };
    var projection = try buildStyled(alloc, &entries, &details, 120, style, .{});
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    errdefer std.debug.print("group:\n{s}\n", .{bytes});
    try std.testing.expect(std.mem.find(u8, bytes, "<failure>Couldn't edit ") != null);

    const command_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Exited 1 zig build\n", .class = .tool_status } },
    };
    var command_detail = storyCommandDetail(3, "{\"action\":\"run\",\"command\":\"zig build\"}", 1, "error: expected ';'\n");
    command_detail.outcome = .failed;
    var command = try buildStyled(alloc, &command_entries, &.{command_detail}, 120, style, .{});
    defer command.deinit(alloc);
    const command_bytes = command.entry_actions.items[0].override.bytes;
    errdefer std.debug.print("command:\n{s}\n", .{command_bytes});
    try std.testing.expect(std.mem.find(u8, command_bytes, "<failure>expected ';'<reset><text>") != null);
}

test "a running read or edit names its file before its arguments arrive" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { bytes: []const u8, tool: []const u8, kind: types.ToolActivityKind, row: []const u8 }{
        .{ .bytes = "● Reading /Users/example/fx/src/main.zig\n", .tool = "read_file", .kind = .read, .row = "● Reading main.zig" },
        .{ .bytes = "● Editing /Users/example/fx/src/app.zig\n", .tool = "edit_file", .kind = .edit, .row = "● Editing app.zig" },
        .{ .bytes = "● Reading notes.md\n", .tool = "read_file", .kind = .read, .row = "● Reading notes.md" },
    };
    for (cases) |case| {
        const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = case.bytes, .class = .tool_status } }};
        const details = [_]ToolDetailRecord{.{ .entry_id = 1, .tool_name = @constCast(case.tool), .activity_kind = case.kind }};
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.row, std.mem.trim(u8, text, "\n"));
    }
}

test "a call joins its row at once, without a row of its own first" {
    const alloc = std.testing.allocator;
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran echo ready\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Running sleep 5\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("shell"), .captured_command = true, .activity_kind = .command, .arguments_json = @constCast("{\"command\":\"echo ready\"}"), .command_display = @constCast("echo ready"), .command_action_label = @constCast("Ran"), .outcome = .completed, .command_process_presentation = .{ .exit_code = 0 } },
            .{ .entry_id = 2, .tool_name = @constCast("shell"), .captured_command = true, .activity_kind = .command, .arguments_json = @constCast("{\"command\":\"sleep 5\"}"), .command_display = @constCast("sleep 5"), .command_action_label = @constCast("Ran") },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Running echo, sleep · 2 calls", std.mem.trim(u8, text, "\n"));
    }
    const Pending = struct { done: TranscriptEntry, done_detail: ToolDetailRecord, pending: TranscriptEntry, pending_tool: []const u8, kind: types.ToolActivityKind, row: []const u8 };
    const cases = [_]Pending{
        .{
            .done = .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /Users/example/a.zig\n", .class = .tool_status } },
            .done_detail = .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/Users/example/a.zig\"}"), .outcome = .completed },
            .pending = .{ .raw_bytes = .{ .id = 2, .bytes = "● Reading\n", .class = .tool_status } },
            .pending_tool = "read_file",
            .kind = .read,
            .row = "● Read a.zig",
        },
        .{
            .done = .{ .raw_bytes = .{ .id = 1, .bytes = "● Searched foo\n", .class = .tool_status } },
            .done_detail = .{ .entry_id = 1, .tool_name = @constCast("grep_files"), .activity_kind = .read, .arguments_json = @constCast("{\"pattern\":\"foo\"}"), .outcome = .completed },
            .pending = .{ .raw_bytes = .{ .id = 2, .bytes = "● Searching\n", .class = .tool_status } },
            .pending_tool = "grep_files",
            .kind = .read,
            .row = "● Searched foo",
        },
        .{
            .done = .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited /Users/example/a.zig +1 / -1\n", .class = .tool_status } },
            .done_detail = .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast("{\"path\":\"/Users/example/a.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}"), .outcome = .completed },
            .pending = .{ .raw_bytes = .{ .id = 2, .bytes = "● Editing\n", .class = .tool_status } },
            .pending_tool = "edit_file",
            .kind = .edit,
            .row = "● Edited a.zig +1/-1",
        },
    };
    for (cases) |case| {
        const entries = [_]TranscriptEntry{ case.done, case.pending };
        const details = [_]ToolDetailRecord{ case.done_detail, .{ .entry_id = 2, .tool_name = @constCast(case.pending_tool), .activity_kind = case.kind } };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.row, std.mem.trim(u8, text, "\n"));
    }
}

test "a read row names a file whose path core wrote escaped" {
    const alloc = std.testing.allocator;
    const odd = "/Users/example/fx/odd\tname.zig";
    const status = try alloc.print("● Read {f}\n", .{text_utils.terminalSafe(odd)});
    defer alloc.free(status);
    const entries = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = status, .class = .tool_status } }};
    const details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("read_file"),
        .activity_kind = .read,
        .arguments_json = @constCast("{\"path\":\"/Users/example/fx/odd\\tname.zig\",\"start_line\":3,\"line_count\":4}"),
        .outcome = .completed,
    }};
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("● Read odd\\x09name.zig L3-6", std.mem.trim(u8, text, "\n"));
}

test "a denied or cancelled read, search, or command keeps its own row" {
    const alloc = std.testing.allocator;
    const read_a = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● Read /Users/example/a.zig\n", .class = .tool_status } };
    const denied_b = TranscriptEntry{ .raw_bytes = .{ .id = 2, .bytes = "● Denied read /Users/example/b.zig\n", .class = .tool_status } };
    const cancelled_c = TranscriptEntry{ .raw_bytes = .{ .id = 3, .bytes = "● Cancelled read /Users/example/c.zig\n", .class = .tool_status } };
    const read_a_detail = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/Users/example/a.zig\"}"), .outcome = .completed };
    const denied_b_detail = ToolDetailRecord{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/Users/example/b.zig\"}"), .outcome = .denied };
    const cancelled_c_detail = ToolDetailRecord{ .entry_id = 3, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/Users/example/c.zig\"}"), .outcome = .cancelled };

    {
        const text = try groupTextForTest(alloc, &.{ read_a, denied_b }, &.{ read_a_detail, denied_b_detail });
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "1 denied") != null);
        try std.testing.expect(std.mem.find(u8, text, "Read a.zig\n") != null);
        try std.testing.expect(std.mem.find(u8, text, "Denied read b.zig") != null);
        try std.testing.expect(std.mem.find(u8, text, "a.zig, b.zig") == null);
    }
    {
        const text = try groupTextForTest(alloc, &.{ read_a, cancelled_c }, &.{ read_a_detail, cancelled_c_detail });
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "a.zig, c.zig") == null);
        try std.testing.expect(std.mem.find(u8, text, "Read a.zig") != null);
    }
    {
        const denied_run = TranscriptEntry{ .raw_bytes = .{ .id = 6, .bytes = "● Denied zig build\n", .class = .tool_status } };
        const ran = TranscriptEntry{ .raw_bytes = .{ .id = 7, .bytes = "● Ran zig build\n", .class = .tool_status } };
        const denied_run_detail = ToolDetailRecord{ .entry_id = 6, .tool_name = @constCast("shell"), .captured_command = true, .activity_kind = .command, .arguments_json = @constCast("{\"command\":\"zig build\"}"), .command_display = @constCast("zig build"), .command_action_label = @constCast("Ran"), .outcome = .denied };
        const ran_detail = ToolDetailRecord{ .entry_id = 7, .tool_name = @constCast("shell"), .captured_command = true, .activity_kind = .command, .arguments_json = @constCast("{\"command\":\"zig build\"}"), .command_display = @constCast("zig build"), .command_action_label = @constCast("Ran"), .outcome = .completed, .command_process_presentation = .{ .exit_code = 0 } };
        const text = try groupTextForTest(alloc, &.{ denied_run, ran }, &.{ denied_run_detail, ran_detail });
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "×2") == null);
        try std.testing.expect(std.mem.find(u8, text, "1 denied") != null);
        try std.testing.expect(std.mem.find(u8, text, "Denied") != null);
    }
    {
        const searched = TranscriptEntry{ .raw_bytes = .{ .id = 4, .bytes = "● Searched foo\n", .class = .tool_status } };
        const denied_search = TranscriptEntry{ .raw_bytes = .{ .id = 5, .bytes = "● Denied search bar\n", .class = .tool_status } };
        const searched_detail = ToolDetailRecord{ .entry_id = 4, .tool_name = @constCast("grep_files"), .activity_kind = .read, .arguments_json = @constCast("{\"pattern\":\"foo\"}"), .outcome = .completed };
        const denied_search_detail = ToolDetailRecord{ .entry_id = 5, .tool_name = @constCast("grep_files"), .activity_kind = .read, .arguments_json = @constCast("{\"pattern\":\"bar\"}"), .outcome = .denied };
        const text = try groupTextForTest(alloc, &.{ searched, denied_search }, &.{ searched_detail, denied_search_detail });
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "foo, bar") == null);
        try std.testing.expect(std.mem.find(u8, text, "Denied search bar") != null);
    }
}

test "a group of one row that lists names is that one line" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Searched subagent\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched Subagents\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Searched subagents\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("grep_files"), .activity_kind = .read, .arguments_json = @constCast("{\"pattern\":\"subagent\"}"), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("grep_files"), .activity_kind = .read, .arguments_json = @constCast("{\"pattern\":\"Subagents\"}"), .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("grep_files"), .activity_kind = .read, .arguments_json = @constCast("{\"pattern\":\"subagents\"}"), .outcome = .completed },
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("● Searched subagent, Subagents, subagents", std.mem.trim(u8, text, "\n"));
}

test "a failure the model fixed at once shows as the try that worked" {
    const alloc = std.testing.allocator;
    const failed_open = TranscriptEntry{ .raw_bytes = .{ .id = 1, .bytes = "● Failed fx-commit: Skill \"fx-commit\" is ambiguous.\n", .class = .tool_status } };
    const failed_again = TranscriptEntry{ .raw_bytes = .{ .id = 2, .bytes = "● Failed fx-commit: Skill \"fx-commit\" is ambiguous.\n", .class = .tool_status } };
    const opened = TranscriptEntry{ .raw_bytes = .{ .id = 3, .bytes = "● Used /a/fx-commit\n", .class = .tool_status } };
    const other = TranscriptEntry{ .raw_bytes = .{ .id = 4, .bytes = "● Used other-skill\n", .class = .tool_status } };
    const failed_detail = ToolDetailRecord{ .entry_id = 1, .tool_name = @constCast("toolbox"), .activity_kind = .read, .arguments_json = @constCast("{\"open\":\"fx-commit\"}"), .outcome = .failed };
    const failed_again_detail = ToolDetailRecord{ .entry_id = 2, .tool_name = @constCast("toolbox"), .activity_kind = .read, .arguments_json = @constCast("{\"open\":\"fx-commit\"}"), .outcome = .failed };
    const opened_detail = ToolDetailRecord{ .entry_id = 3, .tool_name = @constCast("toolbox"), .activity_kind = .read, .arguments_json = @constCast("{\"open\":\"/a/fx-commit\"}"), .outcome = .completed };
    const other_detail = ToolDetailRecord{ .entry_id = 4, .tool_name = @constCast("toolbox"), .activity_kind = .read, .arguments_json = @constCast("{\"open\":\"other-skill\"}"), .outcome = .completed };

    {
        const text = try groupTextForTest(alloc, &.{ failed_open, opened }, &.{ failed_detail, opened_detail });
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Used /a/fx-commit · 2nd try", std.mem.trim(u8, text, "\n"));
    }
    {
        const text = try groupTextForTest(alloc, &.{ failed_open, failed_again, opened }, &.{ failed_detail, failed_again_detail, opened_detail });
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Used /a/fx-commit · 3rd try", std.mem.trim(u8, text, "\n"));
    }
    {
        const failed_edit = TranscriptEntry{ .raw_bytes = .{ .id = 5, .bytes = "● Failed /Users/example/fx/tests/main.zig: old_string not found\n", .class = .tool_status } };
        const other_edit = TranscriptEntry{ .raw_bytes = .{ .id = 6, .bytes = "● Edited /Users/example/fx/src/main.zig +1 / -1\n", .class = .tool_status } };
        const failed_edit_detail = ToolDetailRecord{ .entry_id = 5, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast("{\"path\":\"/Users/example/fx/tests/main.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}"), .outcome = .failed };
        const other_edit_detail = ToolDetailRecord{ .entry_id = 6, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast("{\"path\":\"/Users/example/fx/src/main.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}"), .outcome = .completed };
        const text = try groupTextForTest(alloc, &.{ failed_edit, other_edit }, &.{ failed_edit_detail, other_edit_detail });
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "1 failed") == null);
        try std.testing.expect(std.mem.find(u8, text, "Couldn't edit main.zig") != null);
        try std.testing.expect(std.mem.find(u8, text, "old_string") == null);
        try std.testing.expect(std.mem.find(u8, text, "try") == null);
    }
    {
        const failed_mcp = TranscriptEntry{ .raw_bytes = .{ .id = 7, .bytes = "● Failed mcp_issues_create: Invalid input\n", .class = .tool_status } };
        const done_mcp = TranscriptEntry{ .raw_bytes = .{ .id = 8, .bytes = "● Ran mcp_issues_create\n", .class = .tool_status } };
        const failed_mcp_detail = ToolDetailRecord{ .entry_id = 7, .tool_name = @constCast("mcp_issues_create"), .activity_kind = .read, .arguments_json = @constCast("{\"title\":\"a\"}"), .outcome = .failed };
        const done_mcp_detail = ToolDetailRecord{ .entry_id = 8, .tool_name = @constCast("mcp_issues_create"), .activity_kind = .read, .arguments_json = @constCast("{\"title\":\"b\"}"), .outcome = .completed };
        const text = try groupTextForTest(alloc, &.{ failed_mcp, done_mcp }, &.{ failed_mcp_detail, done_mcp_detail });
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "1 failed") == null);
        try std.testing.expect(std.mem.find(u8, text, "Couldn't run mcp_issues_create") != null);
        try std.testing.expect(std.mem.find(u8, text, "Invalid input") == null);
        try std.testing.expect(std.mem.find(u8, text, "try") == null);
    }
    {
        const text = try groupTextForTest(alloc, &.{ failed_open, other }, &.{ failed_detail, other_detail });
        defer alloc.free(text);
        errdefer std.debug.print("group:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "1 failed") == null);
        try std.testing.expect(std.mem.find(u8, text, "Couldn't open fx-commit") != null);
        try std.testing.expect(std.mem.find(u8, text, "ambiguous") == null);
        try std.testing.expect(std.mem.find(u8, text, "try") == null);
    }
}

test "completed command rows shell-highlight quoted strings without coloring the action" {
    const alloc = std.testing.allocator;
    const command = "printf 'hello world'";
    const arguments_json = try alloc.print(
        "{{\"command\":{f}}}",
        .{std.json.fmt(command, .{})},
    );
    defer alloc.free(arguments_json);
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran\x1b[0m \x1b[38;5;245mprintf 'hello world'\x1b[0m\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("shell"),
        .captured_command = true,
        .activity_kind = .command,
        .arguments_json = arguments_json,
        .command_display = @constCast(command),
        .command_action_label = @constCast("Ran"),
        .outcome = .completed,
        .command_process_presentation = .{ .exit_code = 0 },
    }};

    var projection = try build(alloc, &entries, &details, 240);
    defer projection.deinit(alloc);
    const row = projection.entry_actions.items[0].override.bytes;

    try std.testing.expect(std.mem.startsWith(u8, row, "● Ran \x1b[38;5;252mprintf\x1b[39m "));
    try std.testing.expect(std.mem.endsWith(u8, row, " ✓"));
    try std.testing.expect(std.mem.find(u8, row, "\x1b[38;5;250m'hello world'\x1b[39m") != null);
}

test "completed command rows reproject stored commands, then show their short form" {
    const alloc = std.testing.allocator;
    const command = "printf " ++ text_utils.repeat("alpha-beta-gamma-delta-", 8);
    const arguments_json = try alloc.print(
        "{{\"command\":{f}}}",
        .{std.json.fmt(command, .{})},
    );
    defer alloc.free(arguments_json);
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran\x1b[0m \x1b[38;5;245mprintf alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-...\x1b[0m\n",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .captured_command = true,
            .activity_kind = .command,
            .arguments_json = arguments_json,
            .command_display = @constCast(command),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
            .command_process_presentation = .{ .exit_code = 0 },
        },
    };

    var narrow = try build(alloc, &entries, &details, 80);
    defer narrow.deinit(alloc);
    try std.testing.expectEqualStrings("● Ran \x1b[38;5;252mprintf\x1b[39m ✓", narrow.entry_actions.items[0].override.bytes);

    var wide = try build(alloc, &entries, &details, 240);
    defer wide.deinit(alloc);
    try std.testing.expectEqualStrings("● Ran \x1b[38;5;252mprintf\x1b[39m ✓", wide.entry_actions.items[0].override.bytes);

    const legacy_details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .outcome = .completed,
        },
    };
    var legacy = try build(alloc, &entries, &legacy_details, 240);
    defer legacy.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, legacy.entry_actions.items[0].override.bytes, "... ✓"));

    const relative_command = "cd ./packages/cli && " ++ text_utils.repeat("printf relative-path ", 6);
    const relative_arguments_json = try alloc.print(
        "{{\"command\":{f}}}",
        .{std.json.fmt(relative_command, .{})},
    );
    defer alloc.free(relative_arguments_json);
    const relative_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran cd ./packages/cli && printf relative-path printf relative-path printf relative-path printf relative-path printf relative-path pri...\n",
            .class = .tool_status,
        } },
    };
    const relative_details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .captured_command = true,
            .activity_kind = .command,
            .arguments_json = relative_arguments_json,
            .command_display = @constCast(relative_command),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
            .command_process_presentation = .{ .exit_code = 0 },
        },
    };
    var relative = try build(alloc, &relative_entries, &relative_details, 240);
    defer relative.deinit(alloc);
    try std.testing.expectEqualStrings("● Ran \x1b[38;5;252mprintf\x1b[39m ✓", relative.entry_actions.items[0].override.bytes);

    const compatibility_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Installed skill printf alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-...\n",
            .class = .tool_status,
        } },
    };
    const compatibility_details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("shell"),
        .captured_command = true,
        .activity_kind = .command,
        .arguments_json = arguments_json,
        .command_display = @constCast(command),
        .command_action_label = @constCast("Installed skill"),
        .outcome = .completed,
        .command_process_presentation = .{ .exit_code = 0 },
    }};
    var compatibility = try build(alloc, &compatibility_entries, &compatibility_details, 240);
    defer compatibility.deinit(alloc);
    try std.testing.expectEqualStrings("● Installed skill \x1b[38;5;252mprintf\x1b[39m ✓", compatibility.entry_actions.items[0].override.bytes);
}

test "completed session and tty command rows reproject stored commands at the current width" {
    const alloc = std.testing.allocator;
    const tty_command = "bun run " ++ text_utils.repeat("pipeline-stage-", 10);
    const observe_command = "npm run " ++ text_utils.repeat("dev-server-", 12);
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran\x1b[0m \x1b[38;5;245mbun run pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeli...\x1b[0m\n",
            .class = .tool_status,
        } },
        .{ .raw_bytes = .{
            .id = 2,
            .bytes = "● Observed\x1b[0m \x1b[38;5;245mnpm run dev-server-dev-server-dev-server-dev-server-dev-server-dev-server-dev-server-dev-server-dev-s...\x1b[0m\n",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .captured_command = false,
            .activity_kind = .command,
            .command_display = @constCast(tty_command),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
            .command_process_presentation = .{ .exit_code = 0 },
        },
        .{
            .entry_id = 2,
            .tool_name = @constCast("shell"),
            .captured_command = false,
            .activity_kind = .command,
            .command_display = @constCast(observe_command),
            .command_action_label = @constCast("Observed"),
            .outcome = .completed,
        },
    };

    var narrow = try build(alloc, &entries, &details, 80);
    defer narrow.deinit(alloc);
    const narrow_rows = narrow.entry_actions.items[0].override.bytes;
    var narrow_lines = std.mem.splitScalar(u8, narrow_rows, '\n');
    _ = narrow_lines.next();
    const narrow_tty = narrow_lines.next().?;
    const narrow_observe = narrow_lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, narrow_tty, "├ Ran \x1b[38;5;252mbun\x1b[39m run pipeline-stage-"));
    try std.testing.expect(std.mem.endsWith(u8, narrow_tty, "…\x1b[0m"));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow_tty) <= 80);
    try std.testing.expect(std.mem.startsWith(u8, narrow_observe, "└ Observed \x1b[38;5;252mnpm\x1b[39m run dev-server-"));
    try std.testing.expect(std.mem.endsWith(u8, narrow_observe, "…\x1b[0m"));
    try std.testing.expect(std.mem.find(u8, narrow_rows, "...") == null);

    var wide = try build(alloc, &entries, &details, 400);
    defer wide.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Ran commands ✓\n" ++
            "├ Ran \x1b[38;5;252mbun\x1b[39m run " ++ text_utils.repeat("pipeline-stage-", 10) ++ "\n" ++
            "└ Observed \x1b[38;5;252mnpm\x1b[39m run " ++ text_utils.repeat("dev-server-", 12),
        wide.entry_actions.items[0].override.bytes,
    );
}

fn paintExpandedRowsForTest(alloc: std.mem.Allocator, bytes: []const u8, cols: u16) !vt_emulator.Grid {
    var rows: u16 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| : (rows += 1) {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
    }
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    errdefer grid.deinit();
    try grid.feed(bytes);
    return grid;
}

fn paintedTreeTextForTest(
    alloc: std.mem.Allocator,
    grid: *const vt_emulator.Grid,
    first: u16,
    last: u16,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    var row = first;
    while (row <= last) : (row += 1) {
        row_text.clearRetainingCapacity();
        try grid.rowTextTrimmed(row, &row_text);
        var text: []const u8 = row_text.items;
        for ([_][]const u8{ "├", "└", "│" }) |glyph| {
            if (std.mem.startsWith(u8, text, glyph)) {
                text = text[glyph.len..];
                break;
            }
        }
        for (text) |byte| {
            if (byte != ' ') try out.append(alloc, byte);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn groupTextForTest(alloc: std.mem.Allocator, entries: []const TranscriptEntry, details: []const ToolDetailRecord) ![]u8 {
    var group = try build(alloc, entries, details, 120);
    defer group.deinit(alloc);
    var painted: std.ArrayList(u8) = .empty;
    defer painted.deinit(alloc);
    for (group.entry_actions.items) |action| switch (action) {
        .override => |override| {
            try painted.appendSlice(alloc, override.bytes);
            try painted.append(alloc, '\n');
        },
        else => {},
    };
    return visibleLinesForTest(alloc, painted.items, 120);
}

fn firstLineForTest(text: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, text, "\n");
    return if (std.mem.findScalar(u8, trimmed, '\n')) |at| trimmed[0..at] else trimmed;
}

fn visibleLinesForTest(alloc: std.mem.Allocator, bytes: []const u8, cols: u16) ![]u8 {
    var grid = try paintExpandedRowsForTest(alloc, bytes, cols);
    defer grid.deinit();
    const rows: u16 = @intCast(std.mem.countScalar(u8, bytes, '\n') + 1);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(alloc);
    var row: u16 = 0;
    while (row < rows) : (row += 1) {
        row_text.clearRetainingCapacity();
        try grid.rowTextTrimmed(row, &row_text);
        if (row > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, row_text.items);
    }
    return out.toOwnedSlice(alloc);
}

fn withoutSpacesForTest(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (text) |byte| {
        if (byte != ' ') try out.append(alloc, byte);
    }
    return out.toOwnedSlice(alloc);
}

fn lastContentCellForTest(grid: *const vt_emulator.Grid, row: u16) vt_emulator.Cell {
    var col = grid.cols;
    while (col > 1) : (col -= 1) {
        const cell = grid.cellAt(row, col).?;
        if (cell.width > 0 and cell.codepoint != ' ') return cell;
    }
    return grid.cellAt(row, 1).?;
}

test "Ctrl+O tool lines wrap under the detail indent and keep command styling" {
    const alloc = std.testing.allocator;
    const first_command = "printf 'alpha beta gamma delta epsilon zeta eta theta'";
    const last_command = "printf 'iota kappa lambda mu nu xi omicron pi rho'";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran\x1b[0m \x1b[38;5;245m" ++ first_command ++ "\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran\x1b[0m \x1b[38;5;245m" ++ last_command ++ "\x1b[0m\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .activity_kind = .command,
            .command_display = @constCast(first_command),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
        },
        .{
            .entry_id = 2,
            .tool_name = @constCast("shell"),
            .activity_kind = .command,
            .command_display = @constCast(last_command),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
        },
    };
    const cols: u16 = 24;

    var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, cols, null);
    defer projection.deinit(alloc);
    const rows = try alloc.print("{s}\n{s}", .{
        projection.entry_actions.items[0].override.bytes,
        projection.entry_actions.items[1].override.bytes,
    });
    defer alloc.free(rows);
    try std.testing.expect(std.mem.find(u8, rows, "…") == null);

    var grid = try paintExpandedRowsForTest(alloc, rows, cols);
    defer grid.deinit();
    try std.testing.expectEqual(@as(u21, 'R'), grid.cellAt(1, 3).?.codepoint);
    var second_row: u16 = 2;
    while (second_row <= grid.rows and grid.cellAt(second_row, 3).?.codepoint != 'R') : (second_row += 1) {}
    try std.testing.expect(second_row > 2 and second_row < grid.rows);

    var row: u16 = 2;
    while (row <= grid.rows) : (row += 1) {
        if (row == second_row) continue;
        for (1..5) |col| try std.testing.expectEqual(@as(u21, ' '), grid.cellAt(row, @intCast(col)).?.codepoint);
        const first = grid.cellAt(row, 5).?;
        try std.testing.expect(first.codepoint != ' ');
        try std.testing.expect(!first.style.fg.eql(.default));
    }

    const first_painted = try paintedTreeTextForTest(alloc, &grid, 1, second_row - 1);
    defer alloc.free(first_painted);
    const first_expected = try withoutSpacesForTest(alloc, "● Ran " ++ first_command);
    defer alloc.free(first_expected);
    try std.testing.expectEqualStrings(first_expected, first_painted);
    const last_painted = try paintedTreeTextForTest(alloc, &grid, second_row, grid.rows);
    defer alloc.free(last_painted);
    const last_expected = try withoutSpacesForTest(alloc, "● Ran " ++ last_command);
    defer alloc.free(last_expected);
    try std.testing.expectEqualStrings(last_expected, last_painted);
}

test "Ctrl+O keeps each call's own state mark and its color" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "\x1b[31m⊘\x1b[0m Denied write note.txt\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "\x1b[33m▪ Ran sleep 5\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("write_file"), .activity_kind = .write, .outcome = .denied },
        .{ .entry_id = 2, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .cancelled },
    };

    var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 80, null);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings("\x1b[31m⊘\x1b[0m Denied write note.txt", projection.entry_actions.items[0].override.bytes);
    const cancelled = projection.entry_actions.items[1].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, cancelled, "\x1b[33m▪" ++ ui_render.reset_style ++ " Ran"));
}

test "Ctrl+O shows every call of a group on its own line, with no group header" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read a.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran zig build\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read },
        .{ .entry_id = 2, .tool_name = @constCast("shell"), .activity_kind = .command, .outcome = .failed },
    };

    var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 16, null);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings("● Read a.zig", projection.entry_actions.items[0].override.bytes);
    const second = projection.entry_actions.items[1].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, second, "● Ran"));
    try std.testing.expect(std.mem.find(u8, second, "zig") != null);
    try std.testing.expect(std.mem.find(u8, second, "tool call") == null);
}

test "expanded group children reproject stored commands at the current width" {
    const alloc = std.testing.allocator;
    const command = "bun run " ++ text_utils.repeat("pipeline-stage-", 10);
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran\x1b[0m \x1b[38;5;245mbun run pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeline-stage-pipeli...\x1b[0m\n",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("shell"),
        .captured_command = false,
        .activity_kind = .command,
        .command_display = @constCast(command),
        .command_action_label = @constCast("Ran"),
        .outcome = .completed,
        .command_process_presentation = .{ .exit_code = 0 },
    }};

    var wide = try buildExpandedStyledInterruptible(alloc, &entries, &details, 400, null);
    defer wide.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Ran \x1b[38;5;252mbun\x1b[39m run " ++ text_utils.repeat("pipeline-stage-", 10),
        wide.entry_actions.items[0].override.bytes,
    );

    var narrow = try buildExpandedStyledInterruptible(alloc, &entries, &details, 80, null);
    defer narrow.deinit(alloc);
    const narrow_rows = narrow.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.find(u8, narrow_rows, "…") == null);
    try std.testing.expect(std.mem.find(u8, narrow_rows, "...") == null);
    var grid = try paintExpandedRowsForTest(alloc, narrow_rows, 80);
    defer grid.deinit();
    try std.testing.expect(grid.rows > 1);
    const painted = try paintedTreeTextForTest(alloc, &grid, 1, grid.rows);
    defer alloc.free(painted);
    const expected = try withoutSpacesForTest(alloc, "● Ran " ++ command);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, painted);
}

test "command reprojection rejects a record carrying a different command" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "● Ran\x1b[0m \x1b[38;5;245mprintf alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-...\x1b[0m\n",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("shell"),
        .activity_kind = .command,
        .command_display = @constCast("zig build test --release"),
        .command_action_label = @constCast("Ran"),
        .outcome = .completed,
        .command_process_presentation = .{ .exit_code = 0 },
    }};

    var projection = try build(alloc, &entries, &details, 240);
    defer projection.deinit(alloc);
    try std.testing.expect(std.mem.endsWith(u8, projection.entry_actions.items[0].override.bytes, "... ✓"));
    try std.testing.expect(std.mem.find(u8, projection.entry_actions.items[0].override.bytes, "zig build") == null);
}

test "command reprojection keeps the row's own label across lifecycle states" {
    const alloc = std.testing.allocator;
    const command = "printf " ++ text_utils.repeat("alpha-beta-gamma-delta-", 8);
    const frozen_tail = "printf alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-delta-alpha-beta-gamma-";

    const Case = struct {
        label: []const u8,
        outcome: ?types.ToolOutcomeKind,
        stored_action: []const u8,
    };
    const cases = [_]Case{
        .{ .label = "Running", .outcome = null, .stored_action = "Ran" },
        .{ .label = "Ran", .outcome = .completed, .stored_action = "Ran" },
        .{ .label = "Exited 1", .outcome = .completed, .stored_action = "Ran" },
        .{ .label = "Failed", .outcome = .failed, .stored_action = "Observed" },
    };

    for (cases, 0..) |case, index| {
        const bytes = try alloc.print(
            "● {s}\x1b[0m \x1b[38;5;245m{s}...\x1b[0m\n",
            .{ case.label, frozen_tail },
        );
        defer alloc.free(bytes);
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = @intCast(index + 1), .bytes = bytes, .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{.{
            .entry_id = @intCast(index + 1),
            .tool_name = @constCast("shell"),
            .activity_kind = .command,
            .command_display = @constCast(command),
            .command_action_label = @constCast(case.stored_action),
            .outcome = case.outcome,
        }};

        var projection = try build(alloc, &entries, &details, 240);
        defer projection.deinit(alloc);
        const row = projection.entry_actions.items[0].override.bytes;

        try std.testing.expect(std.mem.find(u8, row, "...") == null);
        try std.testing.expect(std.mem.find(u8, row, "alpha-beta") == null);
        try std.testing.expect(std.mem.find(u8, row, "printf") != null);
        const expected_prefix = try alloc.print("● {s} ", .{case.label});
        defer alloc.free(expected_prefix);
        try std.testing.expect(std.mem.startsWith(u8, row, expected_prefix));
    }
}

test "command tail match requires an identity-length prefix" {
    try std.testing.expect(commandTailMatch("Ran zig build test --release", "zig build test --release --verbose") != null);
    try std.testing.expect(commandTailMatch("Ran head -6; echo done", "git status") == null);
    try std.testing.expect(commandTailMatch("Ran x", "x") == null);
    try std.testing.expect(commandTailMatch("", "anything") == null);
}

test "minimal command timeout uses its typed cause in the row and group" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Timed out sleep 5\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .outcome = .failed,
            .command_process_presentation = .timed_out,
        },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Timed out \x1b[38;5;252msleep\x1b[39m 5",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "tool-heavy groups render every canonical action" {
    const alloc = std.testing.allocator;
    const tool_count = 20;
    var entries: [tool_count]TranscriptEntry = undefined;
    var details: [tool_count]ToolDetailRecord = undefined;

    for (&entries, &details, 0..) |*entry, *detail, index| {
        const entry_id: u32 = @intCast(index + 1);
        const is_command = index >= 10 and index < 18;
        const is_edit = index >= 18;
        const is_failed_command = index == 17;
        const is_current_edit = index == 19;
        entry.* = .{ .raw_bytes = .{
            .id = entry_id,
            .bytes = if (is_failed_command)
                @constCast("● Ran\x1b[0m \x1b[38;5;245mrg snapshot\x1b[0m\n")
            else if (is_current_edit)
                @constCast("● Editing\x1b[0m \x1b[38;5;245mruntime.zig\x1b[0m\n")
            else if (is_command)
                @constCast("● Ran\x1b[0m \x1b[38;5;245mzig build\x1b[0m\n")
            else if (is_edit)
                @constCast("● Edited\x1b[0m \x1b[38;5;245mstore.zig\x1b[0m\n")
            else
                @constCast("● Read\x1b[0m \x1b[38;5;245mfile.zig\x1b[0m\n"),
            .class = .tool_status,
        } };
        detail.* = .{
            .entry_id = entry_id,
            .tool_name = if (is_command) @constCast("run_command") else if (is_edit) @constCast("edit_file") else @constCast("read_file"),
            .activity_kind = if (is_command) .command else if (is_edit) .edit else .read,
            .outcome = if (is_current_edit) null else .completed,
            .command_process_presentation = if (is_command)
                if (is_failed_command) .{ .exit_code = 1 } else .{ .exit_code = 0 }
            else
                null,
        };
    }

    var projection = try build(alloc, &entries, &details, 100);
    defer projection.deinit(alloc);
    const summary = projection.entry_actions.items[0].override.bytes;

    try std.testing.expect(std.mem.startsWith(u8, summary, "● Editing files, read files, ran commands ✗\n"));
    try std.testing.expect(std.mem.find(u8, summary, "Ran \x1b[38;5;252mrg\x1b[39m snapshot") != null);
    try std.testing.expect(std.mem.find(u8, summary, "Editing runtime.zig") != null);
    try std.testing.expectEqual(@as(usize, tool_count), std.mem.count(u8, summary, "\n"));
    var lines = std.mem.splitScalar(u8, summary, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 100);
    }

    entries[19].raw_bytes.bytes = @constCast("● Edited\x1b[0m \x1b[38;5;245mruntime.zig\x1b[0m\n");
    details[19].outcome = .completed;
    var completed_projection = try build(alloc, &entries, &details, 100);
    defer completed_projection.deinit(alloc);
    const completed_summary = completed_projection.entry_actions.items[0].override.bytes;

    try std.testing.expect(std.mem.startsWith(u8, completed_summary, "● Edited files, read files, ran commands ✗\n"));
    try std.testing.expect(std.mem.find(u8, completed_summary, "Edited runtime.zig") != null);
    try std.testing.expectEqual(@as(usize, tool_count), std.mem.count(u8, completed_summary, "\n"));
}

test "a cancelled call is its group's header above the cancellation block" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "▪ Cancelled sleep 30 · What can fx do differently?", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .cancelled },
    };
    var projection = try buildStyled(alloc, &entries, &details, 120, .{}, .{});
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expectEqualStrings(
        "● Cancelled \x1b[38;5;252msleep\x1b[39m 30\n\n" ++
            "▪ Cancelled · What can fx do differently?",
        projection.entry_actions.items[0].override.bytes,
    );

    var expanded = try buildExpandedStyledInterruptible(alloc, &entries, &details, 120, null);
    defer expanded.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, expanded.entry_actions.items[0].override.bytes, "sleep") != null);
}

test "a cancelled command's notice drops only the command and keeps the line's styles" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const warn = ui_render.warning_style;
    const reset = ui_render.reset_style;
    const hint = ui_render.hint_style;
    const follow_up = " · What can fx do differently?\n";

    try std.testing.expectEqualStrings(
        try std.mem.concat(a, u8, &.{ warn, "▪", reset, " ", hint, "Cancelled", reset, follow_up }),
        (try cancelledNotice(a, try std.mem.concat(a, u8, &.{ warn, "▪", reset, " ", hint, "Cancelled touch .ready && sleep 60", reset, follow_up }), "")).?,
    );
    try std.testing.expectEqualStrings(
        try std.mem.concat(a, u8, &.{ warn, "▪", reset, hint, " Cancelled\x1b[0m\x1b[38;5;245m\x1b[0m", reset, follow_up }),
        (try cancelledNotice(a, try std.mem.concat(a, u8, &.{ warn, "▪", reset, hint, " Cancelled\x1b[0m \x1b[38;5;245msleep 30\x1b[0m", reset, follow_up }), "")).?,
    );
    try std.testing.expectEqualStrings(
        try std.mem.concat(a, u8, &.{ warn, "▪", reset, " ", hint, "Cancelled using Fixture to echo", reset, follow_up }),
        (try cancelledNotice(a, try std.mem.concat(a, u8, &.{ warn, "▪", reset, " ", hint, "Cancelled mcp_fixture_echo", reset, follow_up }), "using Fixture to echo")).?,
    );
    try std.testing.expectEqualStrings("▪ Cancelled · What can fx do differently?", (try cancelledNotice(a, "▪ Cancelled · What can fx do differently?", "")).?);
    try std.testing.expectEqualStrings("■ Cancelled\n", (try cancelledNotice(a, "■ Cancelled sleep 30\n", "")).?);
    try std.testing.expect(try cancelledNotice(a, "▪ Stopped sleep 30", "") == null);
    try std.testing.expect(try cancelledNotice(a, "cancelled", "") == null);
}

test "only a cancelled command's notice leaves out its text, in a group with an MCP call" {
    const alloc = std.testing.allocator;
    const command = "fx mcp call mcp_fixture_echo '{\\\"text\\\":\\\"hello\\\"}' > out.txt; wc -c < out.txt";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "▪ Cancelled fx mcp call mcp_fixture_echo '{\"text\":\"hello\"}' > out.txt; wc -c < out.txt · What can fx do differently?", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "▪ Cancelled mcp_fixture_echo · What can fx do differently?", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "▪ Cancelled sleep 30 · What can fx do differently?", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("shell"), .activity_kind = .command, .arguments_json = @constCast("{\"command\":\"" ++ command ++ "\"}"), .outcome = .cancelled },
        .{ .entry_id = 2, .tool_name = @constCast("mcp_fixture_echo"), .activity_kind = .mcp, .outcome = .cancelled },
        .{ .entry_id = 3, .tool_name = @constCast("shell"), .activity_kind = .command, .arguments_json = @constCast("{\"command\":\"sleep 30\"}"), .outcome = .cancelled },
    };
    var projection = try buildStyled(alloc, &entries, &details, 160, .{}, .{});
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;

    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\n\n▪ Cancelled · What can fx do differently?"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\n\n▪ Cancelled using Fixture to echo · What can fx do differently?"));
    try std.testing.expect(std.mem.find(u8, bytes, "Cancelled mcp_fixture_echo") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "> out.txt") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "Cancelled sleep 30 ·") == null);
}

test "a cancelled call clips its header to one row" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{
            .id = 1,
            .bytes = "▪ Cancelled sleep waiting command words extend past line two",
            .class = .tool_status,
        } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .cancelled },
    };

    var projection = try build(alloc, &entries, &details, 24);
    defer projection.deinit(alloc);

    const bytes = projection.entry_actions.items[0].override.bytes;
    const gap = std.mem.find(u8, bytes, "\n\n") orelse return error.TestExpectedEqual;
    var group_lines = std.mem.splitScalar(u8, bytes[0..gap], '\n');
    var group_line_count: usize = 0;
    while (group_lines.next()) |line| {
        group_line_count += 1;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 24);
    }
    try std.testing.expectEqual(@as(usize, 1), group_line_count);

    var feedback_lines = std.mem.splitScalar(u8, bytes[gap + 2 ..], '\n');
    while (feedback_lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 24);
    }
}

test "minimal tool group keeps later cancelled rows and hides other details" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "read", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "cancelled", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "output", .class = .command_output } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .cancelled },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(projection.entry_actions.items[1] == .hide);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
}

test "cancelled actions remain inside the message-delimited block" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "▪ Cancelled first", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "▪ Cancelled second", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "output", .class = .command_output } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "read", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .cancelled },
        .{ .entry_id = 2, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .cancelled },
        .{ .entry_id = 4, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(std.mem.find(u8, projection.entry_actions.items[0].override.bytes, "├ Cancelled \x1b[38;5;252mfirst\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, projection.entry_actions.items[0].override.bytes, "├ Cancelled \x1b[38;5;252msecond\x1b[39m") != null);
    try std.testing.expect(projection.entry_actions.items[1] == .hide);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
    try std.testing.expect(projection.entry_actions.items[3] == .hide);
}

test "assistant prose splits tool groups and attached rows stay inside their group" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "command", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "output", .class = .command_output } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "diff", .class = .diff_block } },
        .{ .assistant_turn = .{ .id = 4, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "read", .class = .tool_status } },
    };
    try entries[3].assistant_turn.segments.text.appendSlice(alloc, "assistant message");
    defer entries[3].assistant_turn.segments.deinit(alloc);
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
        .{ .entry_id = 5, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(projection.entry_actions.items[1] == .hide);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
    try std.testing.expect(projection.entry_actions.items[3] == .keep);
    try std.testing.expect(projection.entry_actions.items[4] == .override);
}

test "minimal hides command output separated from its tool status" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "command", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 2, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "output", .class = .command_output } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "diff", .class = .diff_block } },
    };
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, "provider bridge");
    defer entries[1].assistant_turn.segments.deinit(alloc);
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
    try std.testing.expect(projection.entry_actions.items[3] == .keep);
}

test "one presentation group keeps sibling tools in creation order across assistant prose" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Running second", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 2, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Running first", .class = .tool_status } },
    };
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, "provider bridge");
    defer entries[1].assistant_turn.segments.deinit(alloc);
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("first") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
        .{
            .entry_id = 3,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("second") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Running commands\n" ++
            "├ Running \x1b[38;5;252mfirst\x1b[39m\n" ++
            "└ Running \x1b[38;5;252msecond\x1b[39m",
        projection.entry_actions.items[0].override.bytes,
    );
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
}

test "different presentation groups remain separate within one turn" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read first", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read second", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("read_file"),
            .activity_kind = .read,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("first") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
        .{
            .entry_id = 2,
            .tool_name = @constCast("read_file"),
            .activity_kind = .read,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("second") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 12 },
        },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Read first",
        projection.entry_actions.items[0].override.bytes,
    );
    try std.testing.expectEqualStrings(
        "● Read second",
        projection.entry_actions.items[1].override.bytes,
    );
}

test "legacy lifecycle records without group identity respect transcript boundaries" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read first", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 2, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Running second", .class = .tool_status } },
    };
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, "next model step");
    defer entries[1].assistant_turn.segments.deinit(alloc);
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("read_file"),
            .activity_kind = .read,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("first") },
        },
        .{
            .entry_id = 3,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("second") },
        },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Read first",
        projection.entry_actions.items[0].override.bytes,
    );
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expectEqualStrings(
        "● Running \x1b[38;5;252msecond\x1b[39m",
        projection.entry_actions.items[2].override.bytes,
    );
}

fn checkPresentationGroupingAllocationFailures(alloc: std.mem.Allocator) !void {
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Running second", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 3, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Running first", .class = .tool_status } },
    };
    try entries[1].assistant_turn.segments.text.appendSlice(alloc, "provider bridge");
    defer entries[1].assistant_turn.segments.deinit(alloc);
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("first") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
        .{
            .entry_id = 2,
            .tool_name = @constCast("run_command"),
            .activity_kind = .command,
            .lifecycle_id = .{ .turn_id = 7, .call_id = @constCast("second") },
            .presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 },
        },
    };

    var projection = build(alloc, &entries, &details, 120) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Running commands\n" ++
            "├ Running \x1b[38;5;252mfirst\x1b[39m\n" ++
            "└ Running \x1b[38;5;252msecond\x1b[39m",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "presentation grouping is atomic across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkPresentationGroupingAllocationFailures,
        .{},
    );
}

test "entries hidden by compact presentation do not split tool groups" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "read", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 2, .segments = .{} } },
        .{ .semantic_notice = .{
            .id = 3,
            .topic = "context",
            .tone = .warning,
            .body = "hidden",
            .visibility = .full_only,
        } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "edit", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 4, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expectEqualStrings(
        "● Edited a file, read a file\n" ++
            "├ read_file\n" ++
            "└ edit_file",
        projection.entry_actions.items[0].override.bytes,
    );
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expect(projection.entry_actions.items[2] == .keep);
    try std.testing.expect(projection.entry_actions.items[3] == .hide);
}

test "tool status hidden by a display clear does not start a compact group" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "welcome", .class = .welcome } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "command", .class = .tool_status, .inline_hidden = true } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "output", .class = .command_output, .inline_hidden = true } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "4s", .class = .turn_summary, .inline_hidden = true } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 2, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .keep);
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
    try std.testing.expect(projection.entry_actions.items[3] == .keep);
}

test "visible tool status after a display clear keeps its compact group" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "command", .class = .tool_status, .inline_hidden = true } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "read", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .keep);
    try std.testing.expect(projection.entry_actions.items[1] == .override);
    const block = projection.entry_actions.items[1].override.bytes;
    try std.testing.expectEqualStrings("● read_file", block);
}

test "visible assistant messages split groups while silent entries do not" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "read one", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "read two", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "read three", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "list one", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "list two", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 6, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 7, .bytes = "command one", .class = .tool_status } },
        .{ .assistant_turn = .{ .id = 8, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 9, .bytes = "read four", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 10, .bytes = "read five", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 11, .bytes = "read six", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 12, .bytes = "command two", .class = .tool_status } },
    };
    try entries[5].assistant_turn.segments.text.appendSlice(alloc, "permission feedback");
    defer entries[5].assistant_turn.segments.deinit(alloc);
    try entries[7].assistant_turn.segments.text.appendSlice(alloc, "next model step");
    defer entries[7].assistant_turn.segments.deinit(alloc);

    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 4, .tool_name = @constCast("glob_files"), .activity_kind = .list, .outcome = .completed },
        .{ .entry_id = 5, .tool_name = @constCast("glob_files"), .activity_kind = .list, .outcome = .completed },
        .{ .entry_id = 7, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
        .{ .entry_id = 9, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 10, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 11, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 12, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Read files, searched\n" ++
            "├ read_file\n├ read_file\n├ read_file\n├ glob_files\n└ glob_files",
        projection.entry_actions.items[0].override.bytes,
    );
    for (projection.entry_actions.items[1..5]) |action| {
        try std.testing.expect(action == .hide);
    }
    try std.testing.expect(projection.entry_actions.items[5] == .keep);
    try std.testing.expect(projection.entry_actions.items[6] == .override);
    try std.testing.expect(projection.entry_actions.items[7] == .keep);
    try std.testing.expectEqualStrings(
        "● Read files, ran a command ✓\n" ++
            "├ read_file\n├ read_file\n├ read_file\n└ run_command",
        projection.entry_actions.items[8].override.bytes,
    );
    for (projection.entry_actions.items[9..12]) |action| {
        try std.testing.expect(action == .hide);
    }
}

test "message-delimited groups hide attached detail across compact-only entries" {
    const alloc = std.testing.allocator;
    var entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "command", .class = .tool_status } },
        .{ .semantic_notice = .{
            .id = 2,
            .topic = "permission",
            .tone = .information,
            .body = "full detail",
            .visibility = .full_only,
        } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "diff", .class = .diff_block } },
        .{ .assistant_turn = .{ .id = 4, .segments = .{} } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "read", .class = .tool_status } },
    };
    try entries[3].assistant_turn.segments.text.appendSlice(alloc, "visible message");
    defer entries[3].assistant_turn.segments.deinit(alloc);
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
        .{ .entry_id = 5, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
    try std.testing.expect(projection.entry_actions.items[3] == .keep);
    try std.testing.expect(projection.entry_actions.items[4] == .override);
}

test "ask activity remains outside tool groups" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "question", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "read", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("ask_user_question"), .activity_kind = .ask, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = null },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .keep);
    try std.testing.expect(projection.entry_actions.items[1] == .override);
    try std.testing.expectEqualStrings(
        "● read_file",
        projection.entry_actions.items[1].override.bytes,
    );
}

test "ask activity remains outside tool groups without complete detail metadata" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Reading /tmp/ask_user_question", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● ask_user_question\x1b[0m\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "read", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● ask_user_question", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 3, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 4, .tool_name = @constCast("ask_user_question"), .activity_kind = null, .outcome = .failed },
    };

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);

    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expect(projection.entry_actions.items[2] == .override);
    try std.testing.expect(projection.entry_actions.items[3] == .keep);
    try std.testing.expectEqualStrings(
        "● Reading /tmp/ask_user_question",
        projection.entry_actions.items[0].override.bytes,
    );
    try std.testing.expectEqualStrings(
        "● read_file",
        projection.entry_actions.items[2].override.bytes,
    );
}

test "narrow block clips every row without wrapping" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "read", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "edit", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "command", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .outcome = .failed },
        .{ .entry_id = 3, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed },
    };
    var projection = try build(alloc, &entries, &details, 45);
    defer projection.deinit(alloc);

    const block = projection.entry_actions.items[0].override.bytes;
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, block, "\n"));
    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 45);
    }
}

test "mixed group keeps its header before every action" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read one.zig", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read two.zig", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Read three.zig", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Read four.zig", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "● Read five.zig", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 6, .bytes = "● Ran git -C /workspace status --short", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 3, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 4, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 5, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed },
        .{ .entry_id = 6, .tool_name = @constCast("run_command"), .activity_kind = .command, .outcome = .completed, .command_process_presentation = .{ .exit_code = 0 } },
    };

    var projection = try build(alloc, &entries, &details, 60);
    defer projection.deinit(alloc);

    try std.testing.expectEqualStrings(
        "● Read files, ran a command ✓\n" ++
            "├ Read one.zig\n" ++
            "├ Read two.zig\n" ++
            "├ Read three.zig\n" ++
            "├ Read four.zig\n" ++
            "├ Read five.zig\n" ++
            "└ Ran \x1b[38;5;252mgit\x1b[39m \x1b[38;5;250m-C\x1b[39m /workspace status \x1b[38;5;250m--short\x1b[39m",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "styled minimal summary preserves the clipped width" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "read", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read },
    };

    var projection = try buildStyled(alloc, &entries, &details, 2, .{
        .marker_style = "\x1b[38;5;81m",
        .text_style = "\x1b[1;3m",
        .reset_style = "\x1b[0m",
    }, .{});
    defer projection.deinit(alloc);
    const summary = projection.entry_actions.items[0].override.bytes;

    var lines = std.mem.splitScalar(u8, summary, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        line_count += 1;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 2);
    }
    try std.testing.expectEqual(@as(usize, 1), line_count);
}

test "Ctrl+O shows a tool call as its own line with no group header or tree marks" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "Listed .", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("glob_files"), .activity_kind = .list },
    };

    var projection = try buildExpandedStyledInterruptible(alloc, &entries, &details, 80, null);
    defer projection.deinit(alloc);
    const expanded = projection.entry_actions.items[0].override.bytes;

    try std.testing.expectEqualStrings("● Listed .", expanded);
}

test "expanded tool relationships materialize at multiple widths" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "Listed .", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("glob_files"), .activity_kind = .list },
    };
    var relationships = try buildExpandedRelationshipsInterruptible(
        alloc,
        &entries,
        &details,
        null,
    );
    defer relationships.deinit(alloc);
    var narrow = try materializeExpandedRelationshipsRangeInterruptible(
        alloc,
        &relationships,
        0,
        2,
        null,
    );
    defer narrow.deinit(alloc);
    var wide = try materializeExpandedRelationshipsRangeInterruptible(
        alloc,
        &relationships,
        0,
        80,
        null,
    );
    defer wide.deinit(alloc);

    var narrow_lines = std.mem.splitScalar(u8, narrow.entry_actions.items[0].override.bytes, '\n');
    while (narrow_lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 2);
    }
    try std.testing.expectEqualStrings("● Listed .", wide.entry_actions.items[0].override.bytes);
}

test "ordinary append does not reopen a retained tool run" {
    const alloc = std.testing.allocator;
    const retained_count = 5_000;
    const entries = try alloc.alloc(TranscriptEntry, retained_count + 1);
    defer alloc.free(entries);
    for (entries[0..retained_count], 0..) |*entry, index| {
        entry.* = .{ .raw_bytes = .{
            .id = @intCast(index),
            .bytes = "● Read file.zig\n",
            .class = .tool_status,
        } };
    }
    entries[retained_count] = .{ .raw_bytes = .{
        .id = @intCast(retained_count),
        .bytes = "new message\n",
    } };

    try std.testing.expectEqual(
        retained_count,
        incrementalRebuildStart(entries, &.{}, @intCast(retained_count)).?,
    );
}

test "incremental rebuild uses transcript order after lifecycle reposition" {
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 2, .bytes = "second\n" } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "third\n" } },
        .{ .raw_bytes = .{ .id = 1, .bytes = "repositioned\n" } },
    };

    try std.testing.expectEqual(
        @as(usize, 2),
        incrementalRebuildStart(&entries, &.{}, 2).?,
    );
}

test "tool-heavy projection performs a bounded number of indexed detail lookups" {
    const alloc = std.testing.allocator;
    const tool_count = 2_000;
    const entries = try alloc.alloc(TranscriptEntry, tool_count);
    defer alloc.free(entries);
    const details = try alloc.alloc(ToolDetailRecord, tool_count);
    defer alloc.free(details);

    for (entries, details, 0..) |*entry, *detail, index| {
        const entry_id: u32 = @intCast(index + 1);
        entry.* = .{ .raw_bytes = .{
            .id = entry_id,
            .bytes = @constCast("tool"),
            .class = .tool_status,
        } };
        detail.* = .{
            .entry_id = entry_id,
            .tool_name = @constCast("read_file"),
            .activity_kind = .read,
            .outcome = .completed,
        };
    }

    var stats: BuildStats = .{};
    var projection = try buildWithStats(alloc, entries, details, 120, &stats);
    defer projection.deinit(alloc);

    try std.testing.expectEqual(tool_count, projection.entry_actions.items.len);
    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(projection.entry_actions.items[tool_count - 1] == .hide);
    try std.testing.expect(stats.detail_lookups <= tool_count * 3);
}

test "many presentation groups perform a bounded number of indexed detail lookups" {
    const alloc = std.testing.allocator;
    const tool_count = 200;
    const entries = try alloc.alloc(TranscriptEntry, tool_count);
    defer alloc.free(entries);
    const details = try alloc.alloc(ToolDetailRecord, tool_count);
    defer alloc.free(details);

    for (entries, details, 0..) |*entry, *detail, index| {
        const entry_id: u32 = @intCast(index + 1);
        entry.* = .{ .raw_bytes = .{
            .id = entry_id,
            .bytes = @constCast("tool"),
            .class = .tool_status,
        } };
        detail.* = .{
            .entry_id = entry_id,
            .tool_name = @constCast("read_file"),
            .activity_kind = .read,
            .outcome = .completed,
            .lifecycle_id = .{
                .turn_id = index + 1,
                .call_id = @constCast("call"),
            },
            .presentation_group_id = .{
                .turn_id = index + 1,
                .anchor_step_id = index + 1,
            },
        };
    }

    var stats: BuildStats = .{};
    var projection = try buildWithStats(alloc, entries, details, 120, &stats);
    defer projection.deinit(alloc);

    try std.testing.expectEqual(tool_count, projection.entry_actions.items.len);
    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(projection.entry_actions.items[tool_count - 1] == .override);
    try std.testing.expect(stats.detail_lookups <= tool_count * 4);
}

test "prose-prefixed command rows highlight only the trailing stored command" {
    const alloc = std.testing.allocator;
    const command = "cat AGENTS.md && printf done";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran echo ok\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "↻ Reading project instructions before continuing: cat AGENTS.md && printf done\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("shell"),
            .captured_command = true,
            .activity_kind = .command,
            .command_display = @constCast("echo ok"),
            .command_action_label = @constCast("Ran"),
            .outcome = .completed,
            .command_process_presentation = .{ .exit_code = 0 },
        },
        .{
            .entry_id = 2,
            .tool_name = @constCast("shell"),
            .activity_kind = .command,
            .arguments_json = @constCast("{\"command\":\"cat AGENTS.md && printf done\"}"),
            .command_display = @constCast(command),
            .outcome = .deferred,
        },
    };

    var projection = try build(alloc, &entries, &details, 200);
    defer projection.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, projection.entry_actions.items[0].override.bytes, "Reading project instructions") == null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const phrase = "Reading project instructions before continuing: " ++ command;
    const highlighted = (try highlightCommandPhrase(arena_state.allocator(), phrase, &details[1], "")).?;
    try std.testing.expect(std.mem.startsWith(u8, highlighted, "Reading project instructions before continuing: \x1b[38;5;252mcat\x1b[39m"));
    try std.testing.expect(std.mem.find(u8, highlighted, "\x1b[38;5;252m&&\x1b[39m") != null);
    try std.testing.expect(std.mem.find(u8, highlighted, "\x1b[38;5;252mprintf\x1b[39m") != null);
}

test "subagent rows name the action and the subagent, not the message" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { phrase: []const u8, args: ?[]const u8, want: []const u8 };
    const message = "{\"action\":\"message\",\"agent\":\"pr-lister\",\"message\":\"List open PRs\"}";
    const cases = [_]Case{
        .{ .phrase = "sent to pr-lister · List open PRs", .args = message, .want = "Messaged pr-lister" },
        .{ .phrase = "pr-lister working · List open PRs", .args = message, .want = "Messaging pr-lister" },
        .{ .phrase = "Managing pr-lister", .args = message, .want = "Messaging pr-lister" },
        .{ .phrase = "Managing pr-lister", .args = "{\"action\":\"message\",\"agent\":\"pr-lister\",\"mess", .want = "Messaging pr-lister" },
        .{ .phrase = "Managing pr-lister", .args = "{\"agent\":\"pr-lister\",\"act", .want = "Messaging pr-lister" },
        .{ .phrase = "Managing pr-lister", .args = "{\"action\":\"wait\",\"agent\":\"pr-lister\"", .want = "Waiting for pr-lister" },
        .{ .phrase = "Managing pr-lister", .args = "{\"action\":\"close\",\"agent\":\"pr-lister\"", .want = "Closing pr-lister" },
        .{ .phrase = "pr-lister failed · List open PRs", .args = message, .want = "Couldn't message pr-lister" },
        .{ .phrase = "pr-lister busy; message not sent · List open PRs", .args = message, .want = "Couldn't message pr-lister (busy)" },
        .{ .phrase = "pr-lister interrupted · List open PRs", .args = message, .want = "Cancelled message to pr-lister" },
        .{ .phrase = "pr-lister feedback queued · List open PRs", .args = message, .want = "Sent feedback to pr-lister" },
        .{ .phrase = "pr-lister feedback not applied · List open PRs", .args = message, .want = "Feedback to pr-lister not applied" },
        .{ .phrase = "waited for pr-lister, tester", .args = "{\"action\":\"wait\"}", .want = "Waited for pr-lister, tester" },
        .{ .phrase = "checked pr-lister", .args = "{\"request\":{\"action\":\"status\",\"agent\":\"pr-lister\"}}", .want = "Checked pr-lister" },
        .{ .phrase = "closed pr-lister", .args = "{\"action\":\"close\",\"agent\":\"pr-lister\"}", .want = "Closed pr-lister" },
        .{ .phrase = "couldn't stop pr-lister", .args = "{\"action\":\"stop\",\"agent\":\"pr-lister\"}", .want = "Couldn't stop pr-lister" },
        .{ .phrase = "pr-lister completed · Open non-draft PRs in vercel-labs/fx", .args = "{}", .want = "pr-lister finished" },
        .{ .phrase = "pr-lister failed · the token expired", .args = "{}", .want = "pr-lister failed" },
        .{ .phrase = "pr-lister cancelled", .args = "{}", .want = "pr-lister was cancelled" },
        .{ .phrase = "pr-lister interrupted · stopped at step 3", .args = "{}", .want = "pr-lister was interrupted" },
        .{ .phrase = "from pr-lister · need the repo name", .args = "{}", .want = "Message from pr-lister" },
        .{ .phrase = "report from a subagent · done", .args = null, .want = "Report from a subagent" },
    };
    for (cases) |case| {
        const record: ToolDetailRecord = .{
            .entry_id = 1,
            .tool_name = @constCast("subagent"),
            .activity_kind = .subagent,
            .arguments_json = if (case.args) |args| @constCast(args) else null,
        };
        const got = (try subagentRowPhrase(arena, case.phrase, &record, false)) orelse "(null)";
        std.testing.expectEqualStrings(case.want, got) catch |err| {
            std.debug.print("phrase: {s}\n", .{case.phrase});
            return err;
        };
    }
}

test "a message that makes its subagent reads Starting, then Started" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const message = "{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"Map the TUI wiring\"}";
    const cases = [_]struct { phrase: []const u8, args: []const u8, outcome: ?types.ToolOutcomeKind, want: []const u8 }{
        .{ .phrase = "Managing scout", .args = "{\"action\":\"message\",\"agent\":\"scout\",\"instr", .outcome = null, .want = "Starting scout" },
        .{ .phrase = "scout working · Map the TUI wiring", .args = message, .outcome = null, .want = "Starting scout" },
        .{ .phrase = "sent to scout · Map the TUI wiring", .args = message, .outcome = .completed, .want = "Started scout" },
        .{ .phrase = "scout failed · Map the TUI wiring", .args = message, .outcome = .failed, .want = "Couldn't message scout" },
    };
    for (cases) |case| {
        const record: ToolDetailRecord = .{
            .entry_id = 1,
            .tool_name = @constCast("subagent"),
            .activity_kind = .subagent,
            .arguments_json = @constCast(case.args),
            .outcome = case.outcome,
        };
        try std.testing.expectEqualStrings(case.want, (try subagentRowPhrase(arena, case.phrase, &record, true)).?);
    }
}

test "only a message's host or its saved result says it made its subagent once it ended" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = "{\"action\":\"message\",\"agent\":\"ship-gate\",\"message\":\"Gate the PR\"}";
    const sent = "{\"ok\":true,\"result\":\"Sent to ship-gate, which works on it now.\",\"error_code\":null}";
    const new = "{\"ok\":true,\"result\":\"Sent to ship-gate, which works on it now. ship-gate is new and starts with no history.\",\"error_code\":null}";
    const message: ToolDetailRecord = .{ .entry_id = 5, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast(args), .outcome = .completed, .result = @constCast(sent) };
    const entry: TranscriptEntry = .{ .raw_bytes = .{ .id = 5, .bytes = "● sent to ship-gate · Gate the PR\n", .class = .tool_status } };
    var marked = message;
    marked.subagent_started = true;
    try std.testing.expect(try messageStarts(arena, &.{}, entry, &marked));
    try std.testing.expect(!try messageStarts(arena, &.{}, entry, &message));
    var said_new = message;
    said_new.result = @constCast(new);
    try std.testing.expect(try messageStarts(arena, &.{}, entry, &said_new));
    var wait = message;
    wait.arguments_json = @constCast("{\"action\":\"wait\"}");
    try std.testing.expect(!try messageStarts(arena, &.{}, entry, &wait));
}

test "a running message starts its subagent unless the transcript shows it open" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const to_scout = "{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"Map it\"}";
    const call = struct {
        fn of(entry_id: u32, args: []const u8, outcome: ?types.ToolOutcomeKind) ToolDetailRecord {
            return .{ .entry_id = entry_id, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast(args), .outcome = outcome };
        }
    }.of;
    const running = call(9, to_scout, null);
    const working: TranscriptEntry = .{ .raw_bytes = .{ .id = 9, .bytes = "● scout working · Map it\n", .class = .tool_status } };
    try std.testing.expect(try messageStarts(arena, &.{ call(1, "{\"action\":\"message\",\"agent\":\"scouts\",\"message\":\"x\"}", .completed), running }, working, &running));
    try std.testing.expect(!try messageStarts(arena, &.{ call(1, to_scout, .completed), running }, working, &running));
    const managing: TranscriptEntry = .{ .raw_bytes = .{ .id = 9, .bytes = "● Managing scout\n", .class = .tool_status } };
    const streaming = call(9, "{\"agent\":\"scout\",\"mes", null);
    try std.testing.expect(!try messageStarts(arena, &.{ call(1, to_scout, .completed), streaming }, managing, &streaming));
    var bare = streaming;
    bare.arguments_json = null;
    try std.testing.expect(!try messageStarts(arena, &.{ call(1, to_scout, .completed), bare }, managing, &bare));
    try std.testing.expect(try messageStarts(arena, &.{bare}, managing, &bare));
    try std.testing.expect(try messageStarts(arena, &.{ call(1, to_scout, .completed), call(3, "{\"action\":\"close\",\"agent\":\"scout\"}", .completed), running }, working, &running));
    var report = call(2, "{}", .completed);
    report.subagent_report = true;
    try std.testing.expect(try messageStarts(arena, &.{ call(1, to_scout, .failed), report, running }, working, &running));
    try std.testing.expect(try messageStarts(arena, &.{ running, call(12, to_scout, .completed) }, working, &running));
}

test "a deferred call gets no row and does not count as a run" {
    const alloc = std.testing.allocator;
    const arguments = "{\"command\":\"cat AGENTS.md\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "↻ Reading project instructions before continuing: cat AGENTS.md\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran cat AGENTS.md\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("shell"), .activity_kind = .command, .arguments_json = @constCast(arguments), .command_display = @constCast("cat AGENTS.md"), .outcome = .deferred },
        .{ .entry_id = 2, .tool_name = @constCast("shell"), .activity_kind = .command, .arguments_json = @constCast(arguments), .command_display = @constCast("cat AGENTS.md"), .outcome = .completed, .command_process_presentation = .{ .exit_code = 0 } },
    };
    var projection = try build(alloc, &entries, &details, 100);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, bytes, "● Ran "));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, bytes, "\n"), " ✓"));
    try std.testing.expect(std.mem.find(u8, bytes, "Reading project instructions") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "×") == null);

    var held = try build(alloc, entries[0..1], details[0..1], 100);
    defer held.deinit(alloc);
    try std.testing.expectEqualStrings("● Reading project instructions before continuing", std.mem.trimEnd(u8, held.entry_actions.items[0].override.bytes, "\n"));
}

test "commands one after the other share a row, and reads show the file by name" {
    const alloc = std.testing.allocator;
    const path = "/Users/example/fx worktree/src/core/agent/runtime/orchestrator.zig";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read " ++ path ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran rg -n retry src\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran sed -n 1,40p src/a.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Ran rg -n backoff src\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "● Exited 1 rg -n missing src\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 6, .bytes = "● Ran nl -ba src/b.zig\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"" ++ path ++ "\",\"start_line\":15,\"line_count\":186}"), .resolved_path = @constCast(path), .outcome = .completed },
        storyCommandDetail(2, "{\"command\":\"rg -n retry src\"}", 0, null),
        storyCommandDetail(3, "{\"command\":\"sed -n 1,40p src/a.zig\"}", 0, null),
        storyCommandDetail(4, "{\"command\":\"rg -n backoff src\"}", 0, null),
        storyCommandDetail(5, "{\"command\":\"rg -n missing src\"}", 1, null),
        storyCommandDetail(6, "{\"command\":\"nl -ba src/b.zig\"}", 0, null),
    };
    const displays = [_][]const u8{ "rg -n retry src", "sed -n 1,40p src/a.zig", "rg -n backoff src", "rg -n missing src", "nl -ba src/b.zig" };
    for (displays, 1..) |display, index| details[index].command_display = @constCast(display);
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, projection.entry_actions.items[0].override.bytes, "\n"), '\n');
    _ = rows.next();
    try std.testing.expectEqualStrings(
        "├ Read \x1b]8;;file:///Users/example/fx%20worktree/src/core/agent/runtime/orchestrator.zig\x1b\\orchestrator.zig" ++ link_close ++ " L15-200",
        rows.next().?,
    );
    try std.testing.expectEqualStrings("├ Ran \x1b[38;5;252msed\x1b[39m, \x1b[38;5;252mrg\x1b[39m · 3 calls", rows.next().?);
    try std.testing.expect(std.mem.startsWith(u8, rows.next().?, "├ Exited 1 "));
    const next = rows.next().?;
    const last = if (std.mem.startsWith(u8, next, "│ ")) rows.next().? else next;
    try std.testing.expectEqualStrings("└ Ran \x1b[38;5;252mnl\x1b[39m \x1b[38;5;250m-ba\x1b[39m src/b.zig", last);
    try std.testing.expect(rows.next() == null);

    var narrow = try build(alloc, entries[0..1], details[0..1], 16);
    defer narrow.deinit(alloc);
    const clipped = narrow.entry_actions.items[0].override.bytes;
    try std.testing.expect(!transcript_blocks.linkOpenAfter(clipped));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(std.mem.trimEnd(u8, clipped, "\n")) <= 16);

    const relative = [_]TranscriptEntry{.{ .raw_bytes = .{ .id = 1, .bytes = "● Read desktop/src/window.ts\n", .class = .tool_status } }};
    const relative_details = [_]ToolDetailRecord{.{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"desktop/src/window.ts\"}"), .outcome = .completed }};
    var plain = try build(alloc, &relative, &relative_details, 120);
    defer plain.deinit(alloc);
    try std.testing.expectEqualStrings("● Read window.ts", std.mem.trimEnd(u8, plain.entry_actions.items[0].override.bytes, "\n"));
}

fn storyCommandDetail(
    entry_id: u32,
    arguments_json: []const u8,
    exit_code: i64,
    result: ?[]const u8,
) ToolDetailRecord {
    return .{
        .entry_id = entry_id,
        .tool_name = @constCast("shell"),
        .activity_kind = .command,
        .arguments_json = @constCast(arguments_json),
        .result = if (result) |text| @constCast(text) else null,
        .outcome = .completed,
        .command_process_presentation = .{ .exit_code = exit_code },
    };
}

test "shell calls that never ran because their request was wrong read as the model's mistake" {
    const alloc = std.testing.allocator;
    const first = "ls -l zig-out/bin/fx 2>/dev/null && ./zig-out/bin/fx help 2>&1 | head -60";
    const second = "ls -l zig-out/bin/fx 2>/dev/null; ./zig-out/bin/fx help 2>&1 | head -50";
    const refused = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"Choose either profile or shell.\"]}}";
    const refused_twice = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"Choose either profile or shell.\",\"Set tty with shell.\"]}}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Failed " ++ first ++ " · 2 invalid fields\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Failed " ++ second ++ " · 1 invalid field\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran " ++ second ++ "\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"command\":\"" ++ first ++ "\",\"profile\":\"clean\",\"tty\":true}", 0, refused_twice),
        storyCommandDetail(2, "{\"command\":\"" ++ second ++ "\"}", 0, refused),
        storyCommandDetail(3, "{\"action\":\"run\",\"command\":\"" ++ second ++ "\"}", 0, null),
    };
    details[0].outcome = .failed;
    details[0].command_process_presentation = null;
    details[0].command_display = @constCast(first);
    details[1].outcome = .failed;
    details[1].command_process_presentation = null;
    details[1].command_display = @constCast(second);
    details[2].command_display = @constCast(second);

    const fixed = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(fixed);
    errdefer std.debug.print("fixed group:\n{s}\n", .{fixed});
    try std.testing.expect(std.mem.find(u8, fixed, "Ran ls, fx help · 3rd try") != null);
    try std.testing.expect(std.mem.find(u8, fixed, "Failed") == null);
    try std.testing.expect(std.mem.find(u8, fixed, "invalid") == null);
    try std.testing.expect(std.mem.find(u8, fixed, "failed") == null);
    try std.testing.expect(std.mem.find(u8, fixed, "passed on") == null);

    const alone = try groupTextForTest(alloc, entries[0..1], details[0..1]);
    defer alloc.free(alone);
    errdefer std.debug.print("alone group:\n{s}\n", .{alone});
    try std.testing.expectEqualStrings("● Couldn't run ls, fx help", std.mem.trim(u8, alone, "\n"));

    const other = [_]TranscriptEntry{
        entries[0],
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Ran printf done\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "  2s", .class = .turn_summary } },
    };
    var other_details = [_]ToolDetailRecord{ details[0], storyCommandDetail(4, "{\"action\":\"run\",\"command\":\"printf done\"}", 0, null) };
    other_details[1].command_display = @constCast("printf done");
    const before_other = try groupTextForTest(alloc, &other, &other_details);
    defer alloc.free(before_other);
    errdefer std.debug.print("before another command:\n{s}\n", .{before_other});
    try std.testing.expectEqualStrings("● Ran a command ✓", firstLineForTest(before_other));
    try std.testing.expect(std.mem.find(u8, before_other, "├ Couldn't run ls, fx help") != null);
    try std.testing.expect(std.mem.find(u8, before_other, "failed") == null);

    const last = [_]TranscriptEntry{ other[1], entries[0], other[2] };
    const last_details = [_]ToolDetailRecord{ other_details[1], details[0] };
    {
        var collapsed = try buildWithStyleAndStats(alloc, &last, &last_details, 120, null, true, .{}, .{}, .compact, null, null);
        defer collapsed.deinit(alloc);
        const header = collapsed.entry_actions.items[0].override.bytes;
        errdefer std.debug.print("collapsed:\n{s}\n", .{header});
        try std.testing.expect(std.mem.find(u8, header, "· 1 failed") != null);
    }
    const expanded = try groupTextForTest(alloc, &last, &last_details);
    defer alloc.free(expanded);
    errdefer std.debug.print("expanded:\n{s}\n", .{expanded});
    try std.testing.expect(std.mem.find(u8, firstLineForTest(expanded), "failed") == null);
    try std.testing.expect(std.mem.find(u8, expanded, "└ Couldn't run ls, fx help · 2 invalid fields") != null);
    try std.testing.expect(std.mem.find(u8, expanded, "Choose either") == null);

    const alone_last = [_]TranscriptEntry{ entries[1], other[2] };
    const alone_last_text = try groupTextForTest(alloc, &alone_last, details[1..2]);
    defer alloc.free(alone_last_text);
    errdefer std.debug.print("alone, last:\n{s}\n", .{alone_last_text});
    try std.testing.expectEqualStrings("● Couldn't run ls, fx help · 1 invalid field", firstLineForTest(alone_last_text));
}

test "repeated runs of one command share a row that keeps the earlier failures" {
    const alloc = std.testing.allocator;
    const args = "{\"action\":\"run\",\"command\":\"sh test.sh\"}";
    const passing = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 sh test.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Exited 1 sh test.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran sh test.sh\n", .class = .tool_status } },
    };
    const passing_details = [_]ToolDetailRecord{
        storyCommandDetail(1, args, 1, "Error: Test timed out."),
        storyCommandDetail(2, args, 1, "Error: Test timed out."),
        storyCommandDetail(3, args, 0, "Tests 24 passed (24)"),
    };
    var passed = try build(alloc, &passing, &passing_details, 120);
    defer passed.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Ran \x1b[38;5;252msh\x1b[39m test.sh ×3 · passed on the 3rd run ✓",
        passed.entry_actions.items[0].override.bytes,
    );
    try std.testing.expect(passed.entry_actions.items[1] == .hide);
    try std.testing.expect(passed.entry_actions.items[2] == .hide);

    const failing_details = [_]ToolDetailRecord{
        storyCommandDetail(1, args, 1, "Error: Test timed out."),
        storyCommandDetail(2, args, 1, "Error: Test timed out."),
        storyCommandDetail(3, args, 1, "running 4 tests\n FAIL  quits on click\nError: Test timed out."),
    };
    var failed = try build(alloc, &passing, &failing_details, 120);
    defer failed.deinit(alloc);
    const failed_bytes = failed.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.findScalar(u8, failed_bytes, '\n') == null);
    try std.testing.expect(std.mem.startsWith(u8, failed_bytes, "● Ran \x1b[38;5;252msh\x1b[39m test.sh ×3"));
    try std.testing.expect(std.mem.find(u8, failed_bytes, " · FAIL quits on click") != null);
    try std.testing.expect(std.mem.endsWith(u8, failed_bytes, " ✗"));
    try std.testing.expect(std.mem.find(u8, failed_bytes, "exit 1") == null);
}

fn storySearchDetail(entry_id: u32, tool_name: []const u8, kind: types.ToolActivityKind, arguments_json: []const u8) ToolDetailRecord {
    return .{
        .entry_id = entry_id,
        .tool_name = @constCast(tool_name),
        .activity_kind = kind,
        .arguments_json = @constCast(arguments_json),
        .outcome = .completed,
    };
}

test "a command that starts with a comment line shows the steps after it" {
    const alloc = std.testing.allocator;
    const display = "# check that the build left the tree clean git status --short && git diff --stat";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran " ++ display ++ "\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"command\":\"# check that the build left the tree clean\\ngit status --short && git diff --stat\"}", 0, null)};
    details[0].command_display = @constCast(display);
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    const row = projection.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, row, "● Ran \x1b[38;5;252mgit\x1b[39m status, \x1b[38;5;252mgit\x1b[39m diff ✓"));
    try std.testing.expect(std.mem.find(u8, row, "check that") == null);
}

test "searches for one pattern share a row that names their folders" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Searched P0\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched P0\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Matched *triage*\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        storySearchDetail(1, "grep_files", .read, "{\"pattern\":\"P0\",\"path\":\"/Users/example/fx/reviews\"}"),
        storySearchDetail(2, "grep_files", .read, "{\"pattern\":\"P0\",\"path\":\"/Users/example/fx/docs/\"}"),
        storySearchDetail(3, "glob_files", .list, "{\"pattern\":\"*triage*\",\"path\":\"/Users/example/fx\"}"),
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Searched\n├ Searched P0 in reviews, docs\n└ Matched *triage*",
        std.mem.trimEnd(u8, projection.entry_actions.items[0].override.bytes, "\n"),
    );

    var again = try build(alloc, entries[0..2], &.{ details[0], storySearchDetail(2, "grep_files", .read, details[0].arguments_json.?) }, 120);
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings("● Searched P0 ×2", std.mem.trimEnd(u8, again.entry_actions.items[0].override.bytes, "\n"));

    const mixed = [_]ToolDetailRecord{ details[0], storySearchDetail(2, "glob_files", .list, "{\"pattern\":\"P0\"}") };
    var apart = try build(alloc, entries[0..2], &mixed, 120);
    defer apart.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, apart.entry_actions.items[0].override.bytes, "● Searched\n├ Searched P0\n└ Searched P0"));
}

test "search folder names stay terminal-safe and short" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("reviews, docs", try searchFolderNames(arena, &.{ "/w/reviews", "/w/docs" }));
    try std.testing.expectEqualStrings("w, docs", try searchFolderNames(arena, &.{ "/w", "/w/docs" }));
    try std.testing.expectEqualStrings("., src", try searchFolderNames(arena, &.{ "", "src" }));
    try std.testing.expectEqualStrings("a/x, b/y", try searchFolderNames(arena, &.{ "/r/a/x", "/r/b/y" }));
    try std.testing.expectEqualStrings("+2, c, d, e", try searchFolderNames(arena, &.{ "/r/a", "/r/b", "/r/c", "/r/d", "/r/e" }));
    const hostile = try searchFolderNames(arena, &.{ "/w/a\x1b]0;owned\x07", "/w/b" });
    try std.testing.expect(std.mem.findScalar(u8, hostile, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, hostile, 0x07) == null);
}

test "input to a running session and its stop are not new commands" {
    const alloc = std.testing.allocator;
    const run = "{\"action\":\"run\",\"command\":\"npm run dev\",\"tty\":true}";
    const interact = "{\"action\":\"interact\",\"session_id\":\"shell-7\",\"chars\":\"q\"}";
    const stop = "{\"action\":\"stop\",\"session_id\":\"shell-7\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran npm run dev\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Observed npm run dev\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Stopped npm run dev\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "  2s", .class = .turn_summary } },
    };
    const details = [_]ToolDetailRecord{
        storyCommandDetail(1, run, 0, null),
        storyCommandDetail(2, interact, 0, null),
        storyCommandDetail(3, stop, 0, null),
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, bytes, "● Ran a command ✓\n"));
    try std.testing.expect(std.mem.find(u8, bytes, " · 2 calls") != null);
    try std.testing.expectEqualStrings("  Ran 1 command · 2s", projection.entry_actions.items[3].override.bytes);

    var follow_ups = try build(alloc, entries[1..3], details[1..3], 120);
    defer follow_ups.deinit(alloc);
    const follow_bytes = follow_ups.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, follow_bytes, "● Stopped "));
    try std.testing.expect(std.mem.endsWith(u8, follow_bytes, " · 2 calls ✓") or std.mem.endsWith(u8, follow_bytes, " · 2 calls"));
}

test "a running toolbox run of an MCP tool joins that tool's row before its arguments arrive" {
    const alloc = std.testing.allocator;
    const run_args = "{\"run\":\"mcp_fixture_echo\",\"arguments\":{}}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran MCP mcp_fixture_echo\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran MCP mcp_fixture_echo\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Running MCP mcp_fixture_echo\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .outcome = .completed, .arguments_json = @constCast(run_args) },
        .{ .entry_id = 2, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .outcome = .completed, .arguments_json = @constCast(run_args) },
        .{ .entry_id = 3, .tool_name = @constCast("toolbox"), .activity_kind = .mcp },
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("● Using Fixture to echo ×3", std.mem.trim(u8, text, "\n"));
}

test "toolbox lookups and wrapped arguments name what the group did" {
    const alloc = std.testing.allocator;
    const opened = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Opened mcp_fixture_echo\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Failed mcp_fixture_echo: Invalid input\n", .class = .tool_status } },
    };
    const opened_details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("toolbox"), .activity_kind = .read, .outcome = .completed, .arguments_json = @constCast("{\"open\":\"mcp_fixture_echo\"}") },
        .{ .entry_id = 2, .tool_name = @constCast("toolbox"), .activity_kind = .mcp, .outcome = .failed, .arguments_json = @constCast("{\"run\":\"mcp_fixture_echo\"}") },
    };
    var opened_projection = try build(alloc, &opened, &opened_details, 100);
    defer opened_projection.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, opened_projection.entry_actions.items[0].override.bytes, "● Opened a tool\n"));

    const run = "{\"request\":{\"action\":\"run\",\"command\":\"npm run dev\",\"tty\":true}}";
    const stop = "{\"request\":{\"action\":\"stop\",\"session_id\":\"shell-7\"}}";
    const session = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran npm run dev\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Stopped npm run dev\n", .class = .tool_status } },
    };
    const session_details = [_]ToolDetailRecord{
        storyCommandDetail(1, run, 0, null),
        storyCommandDetail(2, stop, 0, null),
    };
    var session_projection = try build(alloc, &session, &session_details, 100);
    defer session_projection.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, session_projection.entry_actions.items[0].override.bytes, "● Ran a command ✓\n"));
}

test "a command that failed before the last one still counts in the header" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran sh fast.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Exited 1 sh failed.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran sh last.sh\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"command\":\"sh fast.sh\"}", 0, null),
        storyCommandDetail(2, "{\"command\":\"sh failed.sh\"}", 1, null),
        storyCommandDetail(3, "{\"command\":\"sh last.sh\"}", 0, null),
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, bytes, "● Ran commands ✓ · 1 failed\n"));

    const last_failed = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"command\":\"sh fast.sh\"}", 0, null),
        storyCommandDetail(2, "{\"command\":\"sh failed.sh\"}", 0, null),
        storyCommandDetail(3, "{\"command\":\"sh last.sh\"}", 1, null),
    };
    var last = try build(alloc, &entries, &last_failed, 120);
    defer last.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, last.entry_actions.items[0].override.bytes, "● Ran commands ✗\n"));

    const both_failed = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"command\":\"sh fast.sh\"}", 0, null),
        storyCommandDetail(2, "{\"command\":\"sh failed.sh\"}", 1, null),
        storyCommandDetail(3, "{\"command\":\"sh last.sh\"}", 1, null),
    };
    var both = try build(alloc, &entries, &both_failed, 120);
    defer both.deinit(alloc);
    errdefer std.debug.print("both failed:\n{s}\n", .{both.entry_actions.items[0].override.bytes});
    try std.testing.expect(std.mem.startsWith(u8, both.entry_actions.items[0].override.bytes, "● Ran commands ✗ · 2 failed\n"));
}

test "a header counts each failed command once while a later command runs or was refused" {
    const alloc = std.testing.allocator;
    const header = struct {
        fn of(projection: *const Projection) []const u8 {
            const bytes = projection.entry_actions.items[0].override.bytes;
            return bytes[0 .. std.mem.findScalar(u8, bytes, '\n') orelse bytes.len];
        }
    };
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 sh a.sh\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Running sh b.sh\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            storyCommandDetail(1, "{\"command\":\"sh a.sh\"}", 1, null),
            storyCommandDetail(2, "{\"command\":\"sh b.sh\"}", 0, null),
        };
        details[1].outcome = null;
        details[1].command_process_presentation = null;
        for ([_]bool{ false, true }) |collapsed| {
            var projection = try buildWithStyleAndStats(alloc, &entries, &details, 120, null, collapsed, .{}, .{}, .compact, null, null);
            defer projection.deinit(alloc);
            errdefer std.debug.print("running, collapsed={}: {s}\n", .{ collapsed, header.of(&projection) });
            try std.testing.expect(std.mem.endsWith(u8, header.of(&projection), " · 1 failed"));
        }
    }
    {
        const refused = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"Choose either profile or shell.\"]}}";
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 sh a.sh\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Failed sh b.sh · 1 invalid field\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "Worked for 2s\n", .class = .turn_summary } },
        };
        var details = [_]ToolDetailRecord{
            storyCommandDetail(1, "{\"command\":\"sh a.sh\"}", 1, null),
            storyCommandDetail(2, "{\"command\":\"sh b.sh\",\"profile\":\"clean\"}", 0, refused),
        };
        details[1].outcome = .failed;
        details[1].command_process_presentation = null;
        details[1].command_display = @constCast("sh b.sh");
        for ([_]bool{ false, true }) |collapsed| {
            var projection = try buildWithStyleAndStats(alloc, &entries, &details, 120, null, collapsed, .{}, .{}, .compact, null, null);
            defer projection.deinit(alloc);
            errdefer std.debug.print("refused, collapsed={}: {s}\n", .{ collapsed, header.of(&projection) });
            try std.testing.expect(std.mem.endsWith(u8, header.of(&projection), if (collapsed) " · 2 failed" else " · 1 failed"));
        }
    }
}

test "a long shell command shows its steps in short form" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { command: []const u8, short: ?[]const u8 }{
        .{ .command = "cd desktop && npm ci --no-audit --no-fund --loglevel=error && npm run build -- --mode production", .short = "npm ci, npm run build" },
        .{ .command = "gh issue list -R vercel-labs/fx --state open --limit 300 --json number,title,labels --jq 'length'; gh label list -R vercel-labs/fx", .short = "gh issue list, gh label list" },
        .{ .command = "cd desktop && git status --short --branch && git log --oneline -5", .short = "git status, git log" },
        .{ .command = "git fetch origin --quiet && git rev-list --left-right --count HEAD...origin/main", .short = "git fetch origin, git rev-list" },
        .{ .command = "FORCE_COLOR=0 CI=1 timeout 300 zig build test --summary all 2>&1 | tail -20", .short = "zig build test" },
        .{ .command = "git -C /Users/example/fx worktree add --detach /Users/example/worktrees/task origin/main", .short = "git worktree add" },
        .{ .command = "cd tests/e2e && FX_SOUND=0 bun test tui-tool-story.test.ts", .short = "bun test" },
        .{ .command = "cd /tmp && sh ./scripts/run-everything.sh --verbose", .short = "sh run-everything.sh" },
        .{ .command = "make; echo \"exit: $?\"", .short = "make, echo" },
        .{ .command = "for i in $(seq 1 96); do printf 'marker %03d\\n' \"$i\"; sleep 0.03; done", .short = "seq, printf, sleep" },
        .{ .command = "echo \"$(date)\" started && npm test -- --run --reporter=dot --bail", .short = "echo, npm test" },
        .{ .command = "cat AGENTS.md && printf 'executed\\n' >> executions.log", .short = "cat, printf" },
        .{ .command = "p() { sed -n \"$2,+20p\" \"$1\"; }; p src/a.zig 675; p src/b.zig 86; p src/c.zig 857", .short = "sed" },
        .{ .command = "function show { cat \"$1\"; }; show src/a.zig; show src/b.zig; rg -n retry src", .short = "cat, rg" },
        .{ .command = "# large lifecycle\nprintf 'LARGE_MARKER\\n' && seq 1 200000 > /dev/null", .short = "printf, seq" },
        .{ .command = "npm test -- --run --reporter=dot --bail # watch the flaky one && retry", .short = "npm test" },
        .{ .command = "sh -c 'printf \"CTRL_O_LIVE_HEAD\\n\"; sleep 1; printf \"CTRL_O_LIVE_TAIL\\n\"'", .short = "printf, sleep, printf" },
        .{ .command = "zsh -lc 'for i in {1..80}; do printf \"%03d\\n\" \"$i\"; done; sleep 2; : > done.txt'", .short = "printf, sleep" },
        .{ .command = "bash -c \"cd desktop && npm ci && npm run build -- --mode production\"", .short = "npm ci, npm run build" },
        .{ .command = "{ make lint; make test; } 2>&1 | tail -40 && echo \"${status:-ok}\"", .short = "make lint, make test, echo" },
        .{ .command = "$(git rev-parse --show-toplevel)/scripts/check.sh --fast && make lint", .short = "check.sh, make lint" },
        .{ .command = "exec python3 '/Users/example/fx/terminal-session-fixture.py' '/Users/example/fx/state.json'", .short = "python3 terminal-session-fixture.py" },
        .{ .command = "cat <<'EOF' > notes.txt\nfirst line && more\nEOF\nsleep 300", .short = "cat, sleep" },
        .{ .command = "printf ok && printf '%s' alpha-beta-gamma-delta-epsilon-zeta-eta-theta >/dev/null", .short = "printf" },
        .{ .command = "make && npm test && cargo build --release && go vet ./... && zig build", .short = "make, npm test, cargo build +2 more" },
        .{ .command = "while true; do curl -s localhost:3000 && break; sleep 1; done", .short = "curl, sleep" },
        .{ .command = "if [ -f package.json ]; then npm test; fi", .short = "npm test" },
        .{ .command = "for f in src/*.zig; do zig fmt --check \"$f\"; done", .short = "zig fmt" },
        .{ .command = "git status --short --branch", .short = null },
        .{ .command = "pwd", .short = null },
        .{ .command = "sh test.sh", .short = null },
        .{ .command = "cd desktop", .short = null },
    };
    for (cases) |case| {
        const short = try shortCommand(arena, case.command);
        if (case.short) |expected| {
            try std.testing.expectEqualStrings(expected, short orelse return error.TestExpectedShortForm);
        } else {
            try std.testing.expect(short == null);
        }
    }
}

test "the short form of a command nested without end still names its program" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const levels = 50_000;
    const repeated = struct {
        fn of(scratch: std.mem.Allocator, text: []const u8, count: usize) ![]const u8 {
            const out = try scratch.alloc(u8, text.len * count);
            for (0..count) |index| @memcpy(out[index * text.len ..][0..text.len], text);
            return out;
        }
    }.of;
    const closes = try repeated(arena, ")", levels);
    const cases = [_]struct { command: []const u8, short: []const u8 }{
        .{ .command = try std.mem.concat(arena, u8, &.{ "echo ", try repeated(arena, "$(", levels), "x" }), .short = "echo" },
        .{ .command = try std.mem.concat(arena, u8, &.{ "echo ", try repeated(arena, "\"$(", levels), "x" }), .short = "echo" },
        .{ .command = try std.mem.concat(arena, u8, &.{ "echo ", try repeated(arena, "$(", levels), "x", closes, "; ls -la" }), .short = "echo, ls" },
        .{ .command = try std.mem.concat(arena, u8, &.{ "diff ", try repeated(arena, "<(", levels), "x", closes, " b; ls -la" }), .short = "diff, ls" },
        .{ .command = try std.mem.concat(arena, u8, &.{ "files=(", try repeated(arena, "$(", levels), "x", closes, ")", "; ls -la" }), .short = "ls" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.short, (try shortCommand(arena, case.command)) orelse return error.TestExpectedShortForm);
    }
}

const budget_test_steps = 20_000;

fn budgetTestCommand(scratch: std.mem.Allocator, head: []const u8, comptime step: []const u8, comptime numbered: bool, tail: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    try out.writer.writeAll(head);
    for (0..budget_test_steps) |index| {
        if (numbered) try out.writer.print(step, .{index}) else try out.writer.writeAll(step);
    }
    try out.writer.writeAll(tail);
    return out.written();
}

fn expectShortWithinBudget(command: []const u8, short: []const u8) !void {
    const budget = try std.testing.allocator.alloc(u8, 64 << 20);
    defer std.testing.allocator.free(budget);
    var fixed = std.heap.FixedBufferAllocator.init(budget);
    const started = std.Io.Timestamp.now(std.testing.io, .awake);
    const got = try shortCommand(fixed.allocator(), command) orelse return error.TestExpectedShortForm;
    const took_ms = @divFloor(std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds - started.nanoseconds, std.time.ns_per_ms);
    try std.testing.expectEqualStrings(short, got);
    errdefer std.debug.print("took {d} ms\n", .{took_ms});
    try std.testing.expect(took_ms < 1000);
}

test "the short form of many steps that set variables from a $( ) stays within a fixed time and memory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try expectShortWithinBudget(try budgetTestCommand(arena_state.allocator(), "", "a=$(b); ", false, "echo done"), "b, echo");
}

test "the short form of many runs of a program through a variable stays within a fixed time and memory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const assignments = try budgetTestCommand(arena, "R=/opt/tools/bin/review; ", "v{d}=1; ", true, "");
    try expectShortWithinBudget(try budgetTestCommand(arena, assignments, "$R status; ", false, ""), "review status");
}

test "the short form of many function definitions stays within a fixed time and memory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try expectShortWithinBudget(try budgetTestCommand(arena_state.allocator(), "", "f{d}() {{ make; }}; ", true, "f1; f2; ls -la"), "make, ls");
}

test "the short form names only the commands a shell command runs" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const loop_and_lists =
        \\w=/Users/example/worktrees/cell-suffix; mb=$(git -C $w merge-base origin/main HEAD); for f in $(git -C $w diff --name-only $mb HEAD -- src); do echo "$f $(git -C $w diff $mb HEAD -- $f | grep -c -E '^\\+test "')"; done; 69c=$(python3 -c "import json;print(len(json.load(open('$w/scripts/pgso/corpus.json')).get('scenarios',[])))" 2>/dev/null); echo "corpus=${69c:-n/a}"
    ;
    const cases = [_]struct { command: []const u8, short: []const u8 }{
        .{ .command = "AI_GATEWAY_API_KEY=x echo hi; rm f", .short = "echo, rm" },
        .{ .command = "N=~/notes/2080; M=1; cat $N/a.txt | wc -l && make lint", .short = "cat, make lint" },
        .{ .command = "N=1; M=2", .short = "command" },
        .{ .command = "env -u AI_GATEWAY_API_KEY -u AI_GATEWAY_TEST_API_KEY HOME=$T bun test tui-resume.test.ts", .short = "bun test" },
        .{ .command = "R=~/bin/review; $R status 2>&1 | tail -8; $R start 1634", .short = "review status, review start" },
        .{ .command = "python3 - <<'EOF'\ns = open(\"/tmp/followup-unit.sh\").read()\nprint(s)\nEOF", .short = "python3" },
        .{ .command = "python3 - <<'EOF' s = open(\"/tmp/followup-unit.sh\").read() print(s) EOF", .short = "python3" },
        .{ .command = "cat > f <<'EOF'\nit's\nEOF", .short = "cat" },
        .{ .command = "N=~/notes/2080; cat > $N/a.sh <<'EOF' set -u # Builds this side's fx the way", .short = "cat" },
        .{ .command = loop_and_lists, .short = "git merge-base, git diff, echo +2 more" },
        .{ .command = "echo \"started $(date)\" && npm test", .short = "echo, npm test" },
        .{ .command = "for m in Debug ReleaseSafe; do echo \"== $m: $(zig build test -Doptimize=$m 2>&1 | grep -E \"passed|' failed\" | head -6)\"; done", .short = "echo" },
        .{ .command = "# don't print anything yet\nmake lint\nmake test", .short = "make lint, make test" },
        .{ .command = "gh pr create --draft --base main \\\n  --title \"Fix rows\" \\\n  --body \"$(cat <<'EOF'\n## Summary\n\nIt's done.\nEOF\n)\"", .short = "gh pr create" },
        .{ .command = "for f in $(ls); do case $f in *.sh) bash run.sh;; *.py) python3 run.py;; esac; done", .short = "ls, bash run.sh, python3 run.py" },
        .{ .command = "files=(LICENSE quickjs.c quickjs.h); cp ${files[@]} dst/ && ls dst", .short = "cp, ls" },
        .{ .command = "diff <(git show HEAD:AGENTS.md) AGENTS.md > /dev/null && echo same", .short = "diff, echo" },
        .{ .command = "for f in .zig-cache/o/*/test(N.om[1,4]); do nm \"$f\" | grep -c ubsan; done", .short = "nm" },
        .{ .command = "out=/tmp/gate-$(cat slug.txt)-$ts-$(cut -c1-12 sha.txt).md; echo \"$out\" > /tmp/report.txt", .short = "cat, cut, echo" },
        .{ .command = "echo 'unclosed && ls -la /a/very/long/path/that/goes/on/and/on/for/a/while", .short = "echo" },
    };
    for (cases) |case| {
        errdefer std.debug.print("command: {s}\n", .{case.command});
        try std.testing.expectEqualStrings(case.short, (try shortCommand(arena, case.command)) orelse return error.TestExpectedShortForm);
    }
}

test "a command row shows the short form and keeps its label" {
    const alloc = std.testing.allocator;
    const command = "cd desktop && npm ci --no-audit --no-fund --loglevel=error && npm run build -- --mode production";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 2 " ++ command ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read src/main.ts\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"command\":\"" ++ command ++ "\"}", 2, null),
        .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed, .arguments_json = @constCast("{\"path\":\"src/main.ts\"}") },
    };
    details[0].command_display = @constCast(command);
    details[0].command_action_label = @constCast("Ran");
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    _ = lines.next();
    const row = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, row, "├ Exited 2 "));
    try std.testing.expect(std.mem.find(u8, row, "--no-audit") == null);
    try std.testing.expect(std.mem.find(u8, row, "npm") != null);
    try std.testing.expect(std.mem.find(u8, row, "build") != null);
}

test "a long command keeps its merge note when its row is clipped" {
    const alloc = std.testing.allocator;
    const command = "cd desktop && npm ci --no-audit --no-fund --loglevel=error && npm run build -- --mode production";
    const args = "{\"command\":\"" ++ command ++ "\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 " ++ command ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran " ++ command ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Read src/main.ts\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        storyCommandDetail(1, args, 1, null),
        storyCommandDetail(2, args, 0, null),
        .{ .entry_id = 3, .tool_name = @constCast("read_file"), .activity_kind = .read, .outcome = .completed, .arguments_json = @constCast("{\"path\":\"src/main.ts\"}") },
    };
    const cols: u16 = 72;
    var projection = try build(alloc, &entries, &details, cols);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    _ = lines.next();
    const merged = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, merged, "├ Ran "));
    try std.testing.expect(std.mem.endsWith(u8, merged, "…\x1b[0m ×2 · passed on the 2nd run"));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(merged) <= cols);
}

test "a command run again after another joins its first row" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran sh build.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran sh lint.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran sh build.sh\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"command\":\"sh build.sh\"}", 0, null),
        storyCommandDetail(2, "{\"command\":\"sh lint.sh\"}", 0, null),
        storyCommandDetail(3, "{\"command\":\"sh build.sh\"}", 0, null),
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Ran commands ✓\n" ++
            "├ Ran \x1b[38;5;252msh\x1b[39m build.sh · 2 calls\n" ++
            "└ Ran \x1b[38;5;252msh\x1b[39m lint.sh",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "a row said again in its group joins the first and counts its calls" {
    const alloc = std.testing.allocator;
    const commands = [_][]const u8{ "grep -n x a.log", "sed -n 1,9p a.log", "grep -n y b.ts", "sed -n 2p c.ts; grep -c z c.ts", "sed -n 3p d.ts; grep -c z d.ts" };
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran grep -n x a.log\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran sed -n 1,9p a.log\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran grep -n y b.ts\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Read b.ts\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "● Ran sed -n 2p c.ts; grep -c z c.ts\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 6, .bytes = "● Exited 1 sed -n 3p d.ts; grep -c z d.ts\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"command\":\"grep -n x a.log\"}", 0, null),
        storyCommandDetail(2, "{\"command\":\"sed -n 1,9p a.log\"}", 0, null),
        storyCommandDetail(3, "{\"command\":\"grep -n y b.ts\"}", 0, null),
        storyReadDetailForTest(4, "b.ts"),
        storyCommandDetail(5, "{\"command\":\"sed -n 2p c.ts; grep -c z c.ts\"}", 0, null),
        storyCommandDetail(6, "{\"command\":\"sed -n 3p d.ts; grep -c z d.ts\"}", 1, null),
    };
    for ([_]usize{ 0, 1, 2, 4, 5 }, commands) |index, command| details[index].command_display = @constCast(command);
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    var rows = std.mem.splitScalar(u8, std.mem.trim(u8, text, "\n"), '\n');
    _ = rows.next();
    try std.testing.expectEqualStrings("├ Ran sed, grep · 4 calls", rows.next().?);
    try std.testing.expectEqualStrings("├ Read b.ts", rows.next().?);
    try std.testing.expect(std.mem.startsWith(u8, rows.next().?, "└ Exited 1 sed, grep"));
    try std.testing.expect(rows.next() == null);

    const report: ToolDetailRecord = .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{}"), .outcome = .completed, .subagent_report = true };
    const report_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● lander completed · Opened the PR.\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● lander completed · Opened the PR.\n", .class = .tool_status } },
    };
    var reports = [_]ToolDetailRecord{ report, report };
    reports[1].entry_id = 2;
    const report_text = try groupTextForTest(alloc, &report_entries, &reports);
    defer alloc.free(report_text);
    try std.testing.expect(std.mem.find(u8, report_text, "messages") == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report_text, "lander finished"));
    const wait_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● waited for lander\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● waited for lander\n", .class = .tool_status } },
    };
    const waits = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"wait\"}"), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"wait\",\"agent\":\"lander\"}"), .outcome = .completed },
    };
    const wait_text = try groupTextForTest(alloc, &wait_entries, &waits);
    defer alloc.free(wait_text);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wait_text, "Waited for lander"));
    try std.testing.expect(std.mem.find(u8, wait_text, "calls") == null);

    const message: ToolDetailRecord = .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"map it\"}"), .outcome = .completed };
    var message_row: StoryRow = .{ .entry = report_entries[0], .entry_id = 1, .detail = &message, .identity = .{ .kind = .subagent, .key = "scout" }, .joined_calls = 1 };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(" · 2 messages", try joinedNote(arena_state.allocator(), &message_row));
    message_row.detail = &report;
    try std.testing.expect(try repeatKey(arena_state.allocator(), &message_row) == null);

    const skill: ToolDetailRecord = .{ .entry_id = 1, .tool_name = @constCast("skill"), .activity_kind = .read, .arguments_json = @constCast("{\"name\":\"land\"}"), .outcome = .completed };
    const skill_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Completed skill\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Completed skill\n", .class = .tool_status } },
    };
    var skills = [_]ToolDetailRecord{ skill, skill };
    skills[1].entry_id = 2;
    skills[1].arguments_json = @constCast("{\"name\":\"ship\"}");
    const skill_text = try groupTextForTest(alloc, &skill_entries, &skills);
    defer alloc.free(skill_text);
    try std.testing.expectEqualStrings("● Completed skill · 2 calls", std.mem.trim(u8, skill_text, "\n"));
}

test "one file read in parts shares a row" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read src/main.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read src/main.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Read src/main.zig\n", .class = .tool_status } },
    };
    var details: [3]ToolDetailRecord = undefined;
    const args = [_][]const u8{
        "{\"path\":\"src/main.zig\",\"start_line\":1,\"line_count\":40}",
        "{\"path\":\"src/main.zig\",\"start_line\":41,\"line_count\":40}",
        "{\"path\":\"src/main.zig\",\"start_line\":81,\"line_count\":40}",
    };
    for (&details, args, 0..) |*detail, arguments_json, index| detail.* = .{
        .entry_id = @intCast(index + 1),
        .tool_name = @constCast("read_file"),
        .activity_kind = .read,
        .arguments_json = @constCast(arguments_json),
        .outcome = .completed,
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings("● Read main.zig · 3 parts", projection.entry_actions.items[0].override.bytes);
}

fn storyReadDetailForTest(entry_id: u32, comptime path: []const u8) ToolDetailRecord {
    return .{
        .entry_id = entry_id,
        .tool_name = @constCast("read_file"),
        .activity_kind = .read,
        .arguments_json = @constCast("{\"path\":\"" ++ path ++ "\"}"),
        .resolved_path = @constCast(path),
        .outcome = .completed,
    };
}

test "a message the user sends mid-turn starts a new group for the calls after it" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read README.md\n", .class = .tool_status } },
        .{ .user_turn = .{ .id = 2, .turn = .{ .text = @constCast("Read it again.") } } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Read README.md\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{ storyReadDetailForTest(1, "README.md"), storyReadDetailForTest(3, "README.md") };
    for (&details) |*detail| detail.presentation_group_id = .{ .turn_id = 7, .anchor_step_id = 11 };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("● Read README.md\n● Read README.md", std.mem.trim(u8, text, "\n"));
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expect(projection.entry_actions.items[1] == .keep);
    try std.testing.expect(projection.entry_actions.items[2] != .hide);
}

test "a resumed subagent report keeps its own line after main's calls" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● sent to reviewer · review the change\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read desktop/src/main.ts\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● reviewer completed · Reviewed.\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● tester completed · 24 tests passed.\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "● Read desktop/src/window.ts\n", .class = .tool_status } },
    };
    const report: ToolDetailRecord = .{
        .entry_id = 3,
        .tool_name = @constCast("subagent"),
        .activity_kind = .subagent,
        .arguments_json = @constCast("{}"),
        .outcome = .completed,
        .subagent_report = true,
    };
    var details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("subagent"),
            .activity_kind = .subagent,
            .arguments_json = @constCast("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"review the change\"}"),
            .outcome = .completed,
        },
        storyReadDetailForTest(2, "desktop/src/main.ts"),
        report,
        report,
        storyReadDetailForTest(5, "desktop/src/window.ts"),
    };
    details[3].entry_id = 4;
    try expectLiveAndResumedRowsForTest(
        alloc,
        &entries,
        &details,
        "● Read files, messaged a subagent\n" ++
            "├ Messaged reviewer\n" ++
            "└ Read main.ts, window.ts\n" ++
            "● Got subagent updates\n" ++
            "├ reviewer finished\n" ++
            "└ tester finished",
    );
}

test "a resumed subagent call main sent with empty arguments stays in its group" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read desktop/src/a.ts\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Failed subagent\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Read desktop/src/b.ts\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        storyReadDetailForTest(1, "desktop/src/a.ts"),
        .{
            .entry_id = 2,
            .tool_name = @constCast("subagent"),
            .activity_kind = .subagent,
            .arguments_json = @constCast("{}"),
            .result = @constCast("action is required"),
            .outcome = .failed,
        },
        storyReadDetailForTest(3, "desktop/src/b.ts"),
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expect(projection.entry_actions.items[0] == .override);
    try std.testing.expect(projection.entry_actions.items[1] == .hide);
    try std.testing.expect(projection.entry_actions.items[2] == .hide);
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "● Read files\n" ++
            "├ Read a.ts, b.ts\n" ++
            "└ Failed subagent · action is required",
        std.mem.trim(u8, text, "\n"),
    );
}

test "every read in a group shares one row, and so does each search tool" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read src/a.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched retry\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Read src/b.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Read src/a.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "● Matched *.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 6, .bytes = "● Searched backoff\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 7, .bytes = "● Read src/c.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 8, .bytes = "● Read src/gone.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 9, .bytes = "● Ran git status\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        storyReadDetailForTest(1, "src/a.zig"),
        storySearchDetail(2, "grep_files", .read, "{\"pattern\":\"retry\",\"path\":\"src\"}"),
        storyReadDetailForTest(3, "src/b.zig"),
        storyReadDetailForTest(4, "src/a.zig"),
        storySearchDetail(5, "glob_files", .list, "{\"pattern\":\"*.zig\"}"),
        storySearchDetail(6, "grep_files", .read, "{\"pattern\":\"backoff\",\"path\":\"src\"}"),
        storyReadDetailForTest(7, "src/c.zig"),
        storyReadDetailForTest(8, "src/gone.zig"),
        storyCommandDetail(9, "{\"command\":\"git status\"}", 0, null),
    };
    details[7].outcome = .failed;
    details[8].command_display = @constCast("git status");

    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    var rows = std.mem.splitScalar(u8, projection.entry_actions.items[0].override.bytes, '\n');
    try std.testing.expectEqualStrings("● Read files, searched, ran a command ✓", rows.next().?);
    try std.testing.expectEqualStrings("├ Read b.zig, a.zig, c.zig", rows.next().?);
    try std.testing.expectEqualStrings("├ Searched retry, backoff", rows.next().?);
    try std.testing.expectEqualStrings("├ Matched *.zig", rows.next().?);
    try std.testing.expect(std.mem.startsWith(u8, rows.next().?, "├ Read gone.zig"));
    var last = rows.next().?;
    if (std.mem.startsWith(u8, last, "│ ")) last = rows.next().?;
    try std.testing.expect(std.mem.startsWith(u8, last, "└ Ran "));
    try std.testing.expect(rows.next() == null);

    var narrow = try build(alloc, &entries, &details, 22);
    defer narrow.deinit(alloc);
    var narrow_rows = std.mem.splitScalar(u8, narrow.entry_actions.items[0].override.bytes, '\n');
    _ = narrow_rows.next();
    try std.testing.expectEqualStrings("├ Read +2, c.zig", narrow_rows.next().?);

    var short = try build(alloc, &entries, &details, 28);
    defer short.deinit(alloc);
    const short_bytes = short.entry_actions.items[0].override.bytes;
    try std.testing.expectEqualStrings("● Read files, searched …", short_bytes[0..std.mem.findScalar(u8, short_bytes, '\n').?]);
}

test "a list row links each file it names" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /Users/example/a.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /Users/example/b.zig\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        storyReadDetailForTest(1, "/Users/example/a.zig"),
        storyReadDetailForTest(2, "/Users/example/b.zig"),
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Read \x1b]8;;file:///Users/example/a.zig\x1b\\a.zig" ++ link_close ++ ", \x1b]8;;file:///Users/example/b.zig\x1b\\b.zig" ++ link_close,
        projection.entry_actions.items[0].override.bytes,
    );
}

test "a call that names no shell command does not count as one" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Completed skill\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran git status\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("skill"), .activity_kind = .command, .arguments_json = @constCast("{\"location\":\"skill:fx-conventions\"}"), .outcome = .completed },
        storyCommandDetail(2, "{\"command\":\"git status\"}", 0, null),
    };
    details[1].command_display = @constCast("git status");
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    try std.testing.expectEqualStrings("● Ran a command, used a tool ✓", bytes[0..std.mem.findScalar(u8, bytes, '\n').?]);
}

test "a header puts edits first, then the most work, and names three kinds" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited src/main.zig +1 / -1\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched alpha\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Searched beta\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Searched gamma\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "● Read src/x.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 6, .bytes = "● Read src/y.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 7, .bytes = "● Ran zig build\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 8, .bytes = "● Fetched https://example.com\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast("{\"path\":\"src/main.zig\"}"), .outcome = .completed },
        storySearchDetail(2, "grep_files", .read, "{\"pattern\":\"alpha\"}"),
        storySearchDetail(3, "grep_files", .read, "{\"pattern\":\"beta\"}"),
        storySearchDetail(4, "grep_files", .read, "{\"pattern\":\"gamma\"}"),
        storyReadDetailForTest(5, "src/x.zig"),
        storyReadDetailForTest(6, "src/y.zig"),
        storyCommandDetail(7, "{\"command\":\"zig build\"}", 0, null),
        .{ .entry_id = 8, .tool_name = @constCast("web_fetch"), .activity_kind = .read, .arguments_json = @constCast("{\"url\":\"https://example.com\"}"), .outcome = .completed },
    };
    details[6].command_display = @constCast("zig build");
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    try std.testing.expectEqualStrings("● Edited a file, searched, read files, and more", bytes[0..std.mem.findScalar(u8, bytes, '\n').?]);
}

test "a read row's lines never overflow, whatever numbers the model sends" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read src/main.zig\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("read_file"),
        .activity_kind = .read,
        .arguments_json = @constCast("{\"path\":\"src/main.zig\",\"start_line\":4611686018427387904,\"line_count\":6917529027641081856}"),
        .outcome = .completed,
    }};
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings("● Read main.zig L4611686018427387904-9223372036854775807", projection.entry_actions.items[0].override.bytes);
}

test "story fields come from a JSON scan that skips values it does not need" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const big = text_utils.repeat("x", 4096);
    const json = "{\"content\":\"" ++ big ++ "\",\"nested\":{\"path\":\"no\"},\"path\":\"src/a.zig\",\"line_count\":12}";
    try std.testing.expectEqualStrings("src/a.zig", jsonField(arena, json, "path").?.string);
    try std.testing.expectEqual(@as(i64, 12), jsonField(arena, json, "line_count").?.integer);
    const wrapped = "{\"request\":{\"action\":\"message\",\"ag\\u0065nt\":\"reviewer\"}}";
    try std.testing.expectEqualStrings("reviewer", jsonField(arena, wrapped, "agent").?.string);
    try std.testing.expect(jsonField(arena, wrapped, "missing") == null);
    try std.testing.expectEqualStrings("inner", jsonField(arena, "{\"agent\":\"top\",\"request\":{\"agent\":\"inner\"}}", "agent").?.string);
    try std.testing.expect(jsonField(arena, "{\"request\":{\"action\":\"wait\"},\"agent\":\"top\"}", "agent") == null);
    try std.testing.expect(jsonField(arena, "{\"agent\":\"top\",\"request\":\"text\"}", "agent") == null);
    try std.testing.expectEqualStrings("top", jsonField(arena, "{\"agent\":\"top\",\"note\":\"a request\"}", "agent").?.string);
    try std.testing.expectEqualStrings("inner", jsonField(arena, "{\"agent\":\"top\",\"request\":\"{\\\"agent\\\":\\\"inner\\\"}\"}", "agent").?.string);
    try std.testing.expect(jsonField(arena, "{\"agent\":\"top\",\"request\":\"[1]\"}", "agent") == null);
    try std.testing.expect(jsonField(arena, "{\"request\":\"{\\\"agent\\\":\"}", "agent") == null);
    try std.testing.expect(jsonField(arena, "{\"request\":7}", "agent") == null);
    try std.testing.expect(jsonField(arena, "[1,2]", "path") == null);
    try std.testing.expect(jsonField(arena, "not json", "path") == null);
    try std.testing.expect(jsonField(arena, "{\"line_count\":1.5}", "line_count").? == .other);
    try std.testing.expectError(error.NotObject, jsonObjectField(arena, "\"text\"", "path"));
}

test "fields read in one scan are the ones each key reads alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const texts = [_][]const u8{
        \\{"query":"zig","include_domains":["github.com"]}
        ,
        \\{ "include_domains" : [ "a.com" , "b.com" ] , "query" : "zig" , "num_results" : 8 }
        ,
        \\{"query":"first","query":"second","include_domains":[],"include_domains":["x.com"]}
        ,
        \\{"qu\u0065ry":"escaped name","include_domains":["git\u0068ub.com"]}
        ,
        \\{"query":"bad \u12","include_domains":["github.com"]}
        ,
        \\{"query":"top","request":{"query":"inner","include_domains":["x.com"]}}
        ,
        \\{"request":{"query":"inner"},"query":"top"}
        ,
        \\{"query":"top","request":"{\"query\":\"text\",\"include_domains\":[\"x.com\"]}"}
        ,
        \\{"query":"top","request":7}
        ,
        \\{"query":"zig","include_domains":["github.com"],}
        ,
        \\{"query":"zig" "include_domains":["github.com"]}
        ,
        \\{"query":"zig","include_domains":["github.com"]
        ,
        \\{"query":7,"include_domains":"github.com","agent":null}
        ,
        \\{"content":"{\"query\":\"no\"}","nested":{"query":"no"},"query":"yes"}
        ,
        \\[1,2]
        ,
        \\not json
        ,
        "",
        \\{"query":[1},"include_domains":["x.com"],"agent":"v"}
        ,
        \\{"query":{"b":1],"agent":"v"}
        ,
        \\{"include_domains":[{"b":1]],"query":"v"}
        ,
    };
    const keys = [_][]const u8{ "query", "include_domains", "agent" };
    for (texts) |text| {
        errdefer std.debug.print("json: {s}\n", .{text});
        var values: [keys.len]?JsonField = undefined;
        jsonFields(arena, text, &keys, &values);
        for (keys, values) |key, value| try std.testing.expectEqualDeep(jsonField(arena, text, key), value);
    }
    var values: [2]?JsonField = undefined;
    jsonFields(arena, texts[1], keys[0..2], &values);
    try std.testing.expectEqualStrings("zig", values[0].?.string);
    try std.testing.expectEqualStrings("[ \"a.com\" , \"b.com\" ]", values[1].?.array);
}

fn nestedArgument(comptime levels: usize) []const u8 {
    @setEvalBranchQuota(10_000);
    var open: []const u8 = "";
    var close: []const u8 = "";
    for (0..levels) |d| {
        if (d % 2 == 0) {
            open = open ++ "[";
            close = "]" ++ close;
        } else {
            open = open ++ "{\"b\":";
            close = "}" ++ close;
        }
    }
    return "{\"a\":" ++ open ++ "1" ++ close ++ ",\"k\":\"v\"}";
}

test "a damaged argument with a closer of the wrong kind gives no field, and valid arguments read as before" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(jsonField(arena, "{\"a\":[1},\"k\":\"v\"}", "k") == null);
    try std.testing.expect(jsonField(arena, "{\"a\":{\"b\":1],\"k\":\"v\"}", "k") == null);
    try std.testing.expect(jsonField(arena, "{\"a\":[{\"b\":1]],\"k\":\"v\"}", "k") == null);
    try std.testing.expect(jsonField(arena, "{\"a\":[[1}],\"k\":\"v\"}", "k") == null);
    try std.testing.expectEqualStrings("v", jsonField(arena, "{\"a\":\"[}{]\\\"\",\"k\":\"v\"}", "k").?.string);
    try std.testing.expectEqualStrings("v", jsonField(arena, "{\"a\":[\"[}{]\\\"\",1],\"k\":\"v\"}", "k").?.string);
    try std.testing.expectEqualStrings("v", jsonField(arena, "{\"a\":[{\"b\":[1,{\"c\":2}]}],\"k\":\"v\"}", "k").?.string);
    const nested64 = comptime nestedArgument(64);
    const nested70 = comptime nestedArgument(70);
    try std.testing.expectEqualStrings("v", jsonField(arena, nested64, "k").?.string);
    try std.testing.expectEqualStrings("v", jsonField(arena, nested70, "k").?.string);
    try std.testing.expectEqualStrings("v", jsonField(arena, "{\"a\":[[1],{\"b\":1}],\"k\":\"v\"}", "k").?.string);
    try std.testing.expect(jsonField(arena, "{\"a\":" ++ text_utils.repeat("[", 64) ++ "}" ++ text_utils.repeat("]", 63) ++ ",\"k\":\"v\"}", "k") == null);
    try std.testing.expectEqualStrings("v", jsonField(arena, "{\"a\":" ++ text_utils.repeat("[", 70) ++ "}" ++ text_utils.repeat("]", 69) ++ ",\"k\":\"v\"}", "k").?.string);
}

test "session input alone gives no command count in the turn recap" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Observed npm run dev\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "  2s", .class = .turn_summary } },
    };
    const details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"action\":\"interact\",\"session_id\":\"shell-7\",\"chars\":\"q\"}", 0, null),
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    for (projection.entry_actions.items) |action| if (action == .override) {
        try std.testing.expect(std.mem.find(u8, action.override.bytes, "Ran 0") == null);
    };
}

test "a subagent that is only closed is not started" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● closed reviewer\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● closed tester\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"close\",\"agent\":\"reviewer\"}"), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"close\",\"agent\":\"tester\"}"), .outcome = .completed },
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Used subagents\n├ Closed reviewer\n└ Closed tester",
        projection.entry_actions.items[0].override.bytes,
    );
}

fn subagentDetailForTest(entry_id: u32, arguments_json: []const u8, outcome: ?types.ToolOutcomeKind) ToolDetailRecord {
    return .{ .entry_id = entry_id, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast(arguments_json), .outcome = outcome };
}

test "a group's header says started only above a row that started a subagent" {
    const alloc = std.testing.allocator;
    const to_ship_gate = "{\"action\":\"message\",\"agent\":\"ship-gate\",\"message\":\"Gate the PR\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran sh build.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● sent to ship-gate · Gate the PR\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● waited for ship-gate\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"command\":\"sh build.sh\"}", 0, "built"),
        subagentDetailForTest(2, to_ship_gate, .completed),
        subagentDetailForTest(3, "{\"action\":\"wait\"}", .completed),
    };
    {
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Messaged a subagent, ran a command ✓\n├ Ran sh build.sh\n├ Messaged ship-gate\n└ Waited for ship-gate", std.mem.trim(u8, text, "\n"));
    }
    details[1].subagent_started = true;
    {
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Started a subagent, ran a command ✓\n├ Ran sh build.sh\n├ Started ship-gate\n└ Waited for ship-gate", std.mem.trim(u8, text, "\n"));
    }
    const waits = [_]TranscriptEntry{ entries[0], entries[2] };
    const wait_details = [_]ToolDetailRecord{ details[0], details[2] };
    const only_waited = try groupTextForTest(alloc, &waits, &wait_details);
    defer alloc.free(only_waited);
    try std.testing.expectEqualStrings("● Waited for a subagent, ran a command ✓\n├ Ran sh build.sh\n└ Waited for ship-gate", std.mem.trim(u8, only_waited, "\n"));
    const named = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● sent to ship-gate · Gate the PR\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● waited for ship-gate\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran sh build.sh\n", .class = .tool_status } },
    };
    const named_details = [_]ToolDetailRecord{
        subagentDetailForTest(1, to_ship_gate, .completed),
        subagentDetailForTest(2, "{\"action\":\"wait\",\"agent\":\"ship-gate\"}", .completed),
        storyCommandDetail(3, "{\"command\":\"sh build.sh\"}", 0, "built"),
    };
    const shared = try groupTextForTest(alloc, &named, &named_details);
    defer alloc.free(shared);
    try std.testing.expectEqualStrings("● Waited for a subagent, ran a command ✓\n├ Waited for ship-gate\n└ Ran sh build.sh", std.mem.trim(u8, shared, "\n"));
}

test "a group's header follows its subagent rows while they run" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Searched for createWindow\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched for createTray\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Managing workhorse\n", .class = .tool_status } },
    };
    const searches = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("grep_files"), .activity_kind = .list, .arguments_json = @constCast("{\"pattern\":\"createWindow\"}"), .outcome = .completed },
        .{ .entry_id = 2, .tool_name = @constCast("grep_files"), .activity_kind = .list, .arguments_json = @constCast("{\"pattern\":\"createTray\"}"), .outcome = .completed },
    };
    const earlier = subagentDetailForTest(0, "{\"action\":\"message\",\"agent\":\"workhorse\",\"message\":\"Block 1\"}", .completed);
    const streaming = subagentDetailForTest(3, "{\"action\":\"message\",\"agent\":\"workhorse\",\"mess", null);
    {
        const details = [_]ToolDetailRecord{ earlier, searches[0], searches[1], streaming };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Searched, messaging a subagent\n├ Searched createWindow, createTray\n└ Messaging workhorse", std.mem.trim(u8, text, "\n"));
    }
    {
        const details = [_]ToolDetailRecord{ searches[0], searches[1], streaming };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Searched, starting a subagent\n├ Searched createWindow, createTray\n└ Starting workhorse", std.mem.trim(u8, text, "\n"));
    }
    {
        const waiting = [_]TranscriptEntry{ entries[0], entries[1], .{ .raw_bytes = .{ .id = 3, .bytes = "● waiting for workhorse\n", .class = .tool_status } } };
        const details = [_]ToolDetailRecord{ searches[0], searches[1], subagentDetailForTest(3, "{\"action\":\"wait\"}", null) };
        const text = try groupTextForTest(alloc, &waiting, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Searched, waiting for a subagent\n├ Searched createWindow, createTray\n└ Waiting for workhorse", std.mem.trim(u8, text, "\n"));
    }
}

fn waitChainEntryForTest(comptime id: u32, comptime phrase: []const u8) TranscriptEntry {
    return .{ .raw_bytes = .{ .id = id, .bytes = "● " ++ phrase ++ "\n", .class = .tool_status } };
}

fn reportDetailForTest(entry_id: u32) ToolDetailRecord {
    var report = subagentDetailForTest(entry_id, "{}", .completed);
    report.subagent_report = true;
    return report;
}

test "waits and the messages they took read as one row that counts the messages" {
    const alloc = std.testing.allocator;
    const wait = "{\"action\":\"wait\"}";
    const entries = [_]TranscriptEntry{
        waitChainEntryForTest(1, "waited for lander"),
        waitChainEntryForTest(2, "from lander · on the model checks"),
        waitChainEntryForTest(3, "waited for lander"),
        waitChainEntryForTest(4, "from lander · fixes pushed"),
        waitChainEntryForTest(5, "waited for lander"),
        waitChainEntryForTest(6, "lander completed · Landed."),
    };
    const details = [_]ToolDetailRecord{
        subagentDetailForTest(1, wait, .completed),
        reportDetailForTest(2),
        subagentDetailForTest(3, wait, .completed),
        reportDetailForTest(4),
        subagentDetailForTest(5, wait, .completed),
        reportDetailForTest(6),
    };
    {
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Waited for lander · 2 messages\n● lander finished", std.mem.trim(u8, text, "\n"));
    }
    {
        var live = details;
        for ([_]usize{ 0, 2, 4 }) |index| live[index].presentation_group_id = .{ .turn_id = 4, .anchor_step_id = 1 };
        const text = try groupTextForTest(alloc, &entries, &live);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Waited for lander · 2 messages\n● lander finished", std.mem.trim(u8, text, "\n"));
    }
    {
        var running = details;
        running[4].outcome = null;
        var waiting = entries;
        waiting[4] = waitChainEntryForTest(5, "waiting for lander");
        const text = try groupTextForTest(alloc, waiting[0..5], running[0..5]);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("● Waiting for lander · 2 messages", std.mem.trim(u8, text, "\n"));
    }
}

test "a message from a subagent the waits did not name keeps its own line after their group" {
    const alloc = std.testing.allocator;
    const wait = "{\"action\":\"wait\"}";
    const entries = [_]TranscriptEntry{
        waitChainEntryForTest(1, "sent to lander · Land block B"),
        waitChainEntryForTest(2, "waited for lander"),
        waitChainEntryForTest(3, "from lander · on the E2E runs"),
        waitChainEntryForTest(4, "waited for lander"),
        waitChainEntryForTest(5, "from scout · a message from another subagent"),
        waitChainEntryForTest(6, "waited for lander"),
    };
    const details = [_]ToolDetailRecord{
        subagentDetailForTest(1, "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"Land block B\"}", .completed),
        subagentDetailForTest(2, wait, .completed),
        reportDetailForTest(3),
        subagentDetailForTest(4, wait, .completed),
        reportDetailForTest(5),
        subagentDetailForTest(6, wait, .completed),
    };
    try expectLiveAndResumedRowsForTest(
        alloc,
        &entries,
        &details,
        "● Messaged a subagent\n" ++
            "├ Messaged lander\n" ++
            "└ Waited for lander · 1 message\n" ++
            "● Message from scout",
    );
}

test "a wait the user stopped reads as stopping the wait, never as cancelling the subagent" {
    const alloc = std.testing.allocator;
    const wait = "{\"action\":\"wait\"}";
    const to_lander = "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"Land block B\"}";
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "waited for lander"),
            waitChainEntryForTest(3, "from lander · On the checks."),
            .{ .raw_bytes = .{ .id = 4, .bytes = "▪ Cancelled lander · What can fx do differently?\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, wait, .completed),
            reportDetailForTest(3),
            subagentDetailForTest(4, wait, .cancelled),
        };
        details[0].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Started a subagent · 1 cancelled\n" ++
                "├ Started lander\n" ++
                "└ Stopped waiting for lander · 1 message\n\n" ++
                "▪ Cancelled · What can fx do differently?",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "▪ Cancelled subagents · What can fx do differently?\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{subagentDetailForTest(1, wait, .cancelled)};
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Stopped waiting for subagents\n\n" ++
                "▪ Cancelled · What can fx do differently?",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "▪ Cancelled lander · What can fx do differently?\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{subagentDetailForTest(1, to_lander, .cancelled)};
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expect(std.mem.find(u8, text, "Stopped waiting") == null);
        try std.testing.expect(std.mem.startsWith(u8, std.mem.trim(u8, text, "\n"), "● Cancelled lander"));
    }
}

test "a message counts only on a wait row that waits for its sender" {
    const alloc = std.testing.allocator;
    const wait = "{\"action\":\"wait\"}";
    const wait_for_scout = "{\"action\":\"wait\",\"agent\":\"scout\"}";
    const to_lander = "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"Land block B\"}";
    const to_scout = "{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"Map the tray\"}";
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "sent to scout · Map the tray"),
            waitChainEntryForTest(3, "waited for lander, scout"),
            waitChainEntryForTest(4, "from lander · On the checks."),
            waitChainEntryForTest(5, "waited for lander, scout"),
            waitChainEntryForTest(6, "from scout · Tray mapped."),
            waitChainEntryForTest(7, "waited for lander, scout"),
            waitChainEntryForTest(8, "lander completed · Landed."),
            waitChainEntryForTest(9, "waited for scout"),
            waitChainEntryForTest(10, "scout completed · Mapped."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, to_scout, .completed),
            subagentDetailForTest(3, wait, .completed),
            reportDetailForTest(4),
            subagentDetailForTest(5, wait, .completed),
            reportDetailForTest(6),
            subagentDetailForTest(7, wait, .completed),
            reportDetailForTest(8),
            subagentDetailForTest(9, wait, .completed),
            reportDetailForTest(10),
        };
        details[0].subagent_started = true;
        details[1].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Started subagents\n" ++
                "├ Started lander\n" ++
                "├ Started scout\n" ++
                "└ Waited for scout · 1 message\n" ++
                "● Message from lander\n" ++
                "● lander finished\n" ++
                "● scout finished",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "sent to scout · Map the tray"),
            waitChainEntryForTest(3, "waited for lander, scout"),
            waitChainEntryForTest(4, "from lander · On the checks."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, to_scout, .completed),
            subagentDetailForTest(3, wait_for_scout, .completed),
            reportDetailForTest(4),
        };
        details[0].subagent_started = true;
        details[1].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Started a subagent\n" ++
                "├ Started lander\n" ++
                "└ Waited for lander, scout\n" ++
                "● Message from lander",
        );
        const more = entries ++ [_]TranscriptEntry{waitChainEntryForTest(5, "waited for lander, scout")};
        const more_details = details ++ [_]ToolDetailRecord{subagentDetailForTest(5, wait, .completed)};
        try expectLiveAndResumedRowsForTest(
            alloc,
            &more,
            &more_details,
            "● Started a subagent\n" ++
                "├ Started lander\n" ++
                "├ Waited for lander, scout\n" ++
                "└ Waited for lander, scout · 1 message",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "waited for subagents"),
            waitChainEntryForTest(2, "from lander · On the checks."),
            waitChainEntryForTest(3, "waited for subagents"),
        };
        const details = [_]ToolDetailRecord{
            subagentDetailForTest(1, wait, .completed),
            reportDetailForTest(2),
            subagentDetailForTest(3, wait, .completed),
        };
        try expectLiveAndResumedRowsForTest(alloc, &entries, &details, "● Waited for subagents · 1 message");
    }
}

fn expectLiveAndResumedRowsForTest(alloc: std.mem.Allocator, entries: []const TranscriptEntry, details: []const ToolDetailRecord, want: []const u8) !void {
    const resumed = try groupTextForTest(alloc, entries, details);
    defer alloc.free(resumed);
    try std.testing.expectEqualStrings(want, std.mem.trim(u8, resumed, "\n"));
    const live_details = try alloc.dupe(ToolDetailRecord, details);
    defer alloc.free(live_details);
    for (live_details) |*detail| {
        if (!detail.subagent_report) detail.presentation_group_id = .{ .turn_id = 1, .anchor_step_id = 1 };
    }
    const live = try groupTextForTest(alloc, entries, live_details);
    defer alloc.free(live);
    try std.testing.expectEqualStrings(want, std.mem.trim(u8, live, "\n"));
}

test "resumed waits keep the group they have live, with the messages and reports that came between them" {
    const alloc = std.testing.allocator;
    const wait = "{\"action\":\"wait\"}";
    const wait_for_lander = "{\"action\":\"wait\",\"agent\":\"lander\"}";
    const to_lander = "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"Land block B\"}";
    const to_scout = "{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"Map the tray\"}";
    const check = "{\"command\":\"sh check.sh status\"}";
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "Ran sh check.sh status"),
            waitChainEntryForTest(2, "Ran sh check.sh status"),
            waitChainEntryForTest(3, "sent to lander · Land block B"),
            waitChainEntryForTest(4, "waited for lander"),
            waitChainEntryForTest(5, "from lander · On the model checks."),
            waitChainEntryForTest(6, "waited for lander"),
            waitChainEntryForTest(7, "from lander · Fixes pushed."),
            waitChainEntryForTest(8, "waited for lander"),
            waitChainEntryForTest(9, "lander completed · Landed."),
        };
        var details = [_]ToolDetailRecord{
            storyCommandDetail(1, check, 0, "ok"),
            storyCommandDetail(2, check, 0, "ok"),
            subagentDetailForTest(3, to_lander, .completed),
            subagentDetailForTest(4, wait, .completed),
            reportDetailForTest(5),
            subagentDetailForTest(6, wait_for_lander, .completed),
            reportDetailForTest(7),
            subagentDetailForTest(8, wait, .completed),
            reportDetailForTest(9),
        };
        details[2].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Ran commands, waited for a subagent ✓\n" ++
                "├ Ran sh check.sh status ×2\n" ++
                "├ Waited for lander\n" ++
                "└ Waited for lander · 2 messages\n" ++
                "● lander finished",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "waited for lander"),
            waitChainEntryForTest(3, "from lander · On the model checks."),
            waitChainEntryForTest(4, "waited for lander"),
            waitChainEntryForTest(5, "from lander · Fixes pushed."),
            waitChainEntryForTest(6, "lander completed · Landed."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, wait_for_lander, .completed),
            reportDetailForTest(3),
            subagentDetailForTest(4, wait, .completed),
            reportDetailForTest(5),
            reportDetailForTest(6),
        };
        details[0].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Waited for a subagent\n" ++
                "├ Waited for lander\n" ++
                "└ Waited for lander · 2 messages\n" ++
                "● lander finished",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "sent to scout · Map the tray"),
            waitChainEntryForTest(3, "waited for lander, scout"),
            waitChainEntryForTest(4, "from scout · Half mapped."),
            waitChainEntryForTest(5, "from lander · On the model checks."),
            waitChainEntryForTest(6, "waited for lander, scout"),
            waitChainEntryForTest(7, "scout completed · Mapped."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, to_scout, .completed),
            subagentDetailForTest(3, wait, .completed),
            reportDetailForTest(4),
            reportDetailForTest(5),
            subagentDetailForTest(6, wait, .completed),
            reportDetailForTest(7),
        };
        details[0].subagent_started = true;
        details[1].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Started subagents\n" ++
                "├ Started lander\n" ++
                "├ Started scout\n" ++
                "└ Waited for lander, scout · 2 messages\n" ++
                "● scout finished",
        );
    }
    for ([_]bool{ false, true }) |with_message| {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "sent to scout · Map the tray"),
            waitChainEntryForTest(3, "waited for lander, scout"),
            waitChainEntryForTest(4, "scout completed · Mapped."),
            if (with_message) waitChainEntryForTest(5, "from lander · On the model checks.") else waitChainEntryForTest(5, "waited for lander"),
            if (with_message) waitChainEntryForTest(6, "waited for lander") else waitChainEntryForTest(6, "from lander · On the model checks."),
            waitChainEntryForTest(7, "waited for lander"),
            waitChainEntryForTest(8, "lander completed · Landed."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, to_scout, .completed),
            subagentDetailForTest(3, wait, .completed),
            reportDetailForTest(4),
            if (with_message) reportDetailForTest(5) else subagentDetailForTest(5, wait, .completed),
            if (with_message) subagentDetailForTest(6, wait, .completed) else reportDetailForTest(6),
            subagentDetailForTest(7, wait, .completed),
            reportDetailForTest(8),
        };
        details[0].subagent_started = true;
        details[1].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Started subagents\n" ++
                "├ Started lander\n" ++
                "├ Started scout\n" ++
                "└ Waited for lander · 1 message\n" ++
                "● scout finished\n" ++
                "● lander finished",
        );
    }
}

test "the row of a group's last wait counts every message the group's waits took" {
    const alloc = std.testing.allocator;
    const wait = "{\"action\":\"wait\"}";
    const wait_for_lander = "{\"action\":\"wait\",\"agent\":\"lander\"}";
    const to_lander = "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"Land block B\"}";
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "waited for lander"),
            waitChainEntryForTest(3, "from lander · On the model checks."),
            waitChainEntryForTest(4, "waited for lander"),
            waitChainEntryForTest(5, "from lander · Fixes pushed."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, wait, .completed),
            reportDetailForTest(3),
            subagentDetailForTest(4, wait_for_lander, .completed),
            reportDetailForTest(5),
        };
        details[0].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Waited for a subagent\n" ++
                "├ Waited for lander · 2 messages\n" ++
                "└ Waited for lander",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "waited for lander"),
            waitChainEntryForTest(3, "from lander · On the model checks."),
            waitChainEntryForTest(4, "Read desktop/src/main.ts"),
            waitChainEntryForTest(5, "from lander · Fixes pushed."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, wait, .completed),
            reportDetailForTest(3),
            storyReadDetailForTest(4, "desktop/src/main.ts"),
            reportDetailForTest(5),
        };
        details[0].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Started a subagent, read a file\n" ++
                "├ Started lander\n" ++
                "├ Waited for lander · 1 message\n" ++
                "└ Read main.ts\n" ++
                "● Message from lander",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "waited for lander"),
            waitChainEntryForTest(3, "from lander · On the model checks."),
            waitChainEntryForTest(4, "waited for lander"),
            waitChainEntryForTest(5, "from lander · Fixes pushed."),
            waitChainEntryForTest(6, "sent to lander · Merge it"),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, wait, .completed),
            reportDetailForTest(3),
            subagentDetailForTest(4, wait_for_lander, .completed),
            reportDetailForTest(5),
            subagentDetailForTest(6, "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"Merge it\"}", .completed),
        };
        details[0].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Messaged a subagent\n" ++
                "├ Messaged lander\n" ++
                "└ Waited for lander · 2 messages",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "waited for lander"),
            waitChainEntryForTest(3, "from lander · On the model checks."),
            waitChainEntryForTest(4, "sent to scout · Map the tray"),
            waitChainEntryForTest(5, "waited for lander, scout"),
            waitChainEntryForTest(6, "from scout · Half mapped."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            subagentDetailForTest(2, wait_for_lander, .completed),
            reportDetailForTest(3),
            subagentDetailForTest(4, "{\"action\":\"message\",\"agent\":\"scout\",\"message\":\"Map the tray\"}", .completed),
            subagentDetailForTest(5, wait, .completed),
            reportDetailForTest(6),
        };
        details[0].subagent_started = true;
        details[3].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Started a subagent\n" ++
                "├ Waited for lander\n" ++
                "├ Started scout\n" ++
                "└ Waited for lander, scout · 2 messages",
        );
    }
    {
        const entries = [_]TranscriptEntry{
            waitChainEntryForTest(1, "sent to lander · Land block B"),
            waitChainEntryForTest(2, "Read desktop/src/main.ts"),
            waitChainEntryForTest(3, "from lander · Starting now."),
            waitChainEntryForTest(4, "waited for lander"),
            waitChainEntryForTest(5, "from lander · On the model checks."),
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, to_lander, .completed),
            storyReadDetailForTest(2, "desktop/src/main.ts"),
            reportDetailForTest(3),
            subagentDetailForTest(4, wait, .completed),
            reportDetailForTest(5),
        };
        details[0].subagent_started = true;
        try expectLiveAndResumedRowsForTest(
            alloc,
            &entries,
            &details,
            "● Started a subagent, read a file\n" ++
                "├ Started lander\n" ++
                "├ Read main.ts\n" ++
                "└ Waited for lander · 1 message\n" ++
                "● Message from lander",
        );
    }
}

test "messages keep their own lines when no row of the group reads as a wait" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        waitChainEntryForTest(1, "sent to lander · Land block B"),
        waitChainEntryForTest(2, "waited for lander"),
        waitChainEntryForTest(3, "from lander · Fixes pushed."),
        waitChainEntryForTest(4, "sent to lander · Merge it"),
    };
    var details = [_]ToolDetailRecord{
        subagentDetailForTest(1, "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"Land block B\"}", .completed),
        subagentDetailForTest(2, "{\"action\":\"wait\",\"agent\":\"lander\"}", .completed),
        reportDetailForTest(3),
        subagentDetailForTest(4, "{\"action\":\"message\",\"agent\":\"lander\",\"message\":\"Merge it\"}", .completed),
    };
    details[0].subagent_started = true;
    try expectLiveAndResumedRowsForTest(alloc, &entries, &details, "● Messaged lander\n● Message from lander");
}

test "a wait with no presentation group is alone in its run only when no call follows it, past any report" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        waitChainEntryForTest(1, "waited for lander"),
        waitChainEntryForTest(2, "from lander · On the model checks."),
        waitChainEntryForTest(3, "Read desktop/src/main.ts"),
    };
    const details = [_]ToolDetailRecord{
        subagentDetailForTest(1, "{\"action\":\"wait\"}", .completed),
        reportDetailForTest(2),
        storyReadDetailForTest(3, "desktop/src/main.ts"),
    };
    var detail_indices: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer detail_indices.deinit(alloc);
    for (details, 0..) |detail, index| try detail_indices.put(alloc, detail.entry_id, index);
    const no_groups = [_]?usize{ null, null, null };
    try std.testing.expect(!callIsAloneInGroup(&entries, &details, &detail_indices, &no_groups, &.{}, 0));
    try std.testing.expect(callIsAloneInGroup(entries[0..2], details[0..2], &detail_indices, no_groups[0..2], &.{}, 0));
}

test "the result mark shows only beside the commands it is for" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited src/main.zig +1 / -1\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Exited 2 zig build\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast("{\"path\":\"src/main.zig\"}"), .outcome = .completed },
        storyCommandDetail(2, "{\"command\":\"zig build\"}", 2, null),
    };
    details[1].command_display = @constCast("zig build");
    var wide = try build(alloc, &entries, &details, 120);
    defer wide.deinit(alloc);
    const wide_bytes = wide.entry_actions.items[0].override.bytes;
    try std.testing.expectEqualStrings("● Edited a file, ran a command ✗", wide_bytes[0..std.mem.findScalar(u8, wide_bytes, '\n').?]);
    var narrow = try build(alloc, &entries, &details, 30);
    defer narrow.deinit(alloc);
    const narrow_bytes = narrow.entry_actions.items[0].override.bytes;
    try std.testing.expectEqualStrings("● Edited a file … · 1 failed", narrow_bytes[0..std.mem.findScalar(u8, narrow_bytes, '\n').?]);
}

test "a list row says what its calls did, and links only files that open safely" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /Users/example/run.command\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /Users/example/bin/fx\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Reading /Users/example/a.zig\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        storyReadDetailForTest(1, "/Users/example/run.command"),
        storyReadDetailForTest(2, "/Users/example/bin/fx"),
        storyReadDetailForTest(3, "/Users/example/a.zig"),
    };
    details[2].outcome = null;
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Read run.command, fx, a.zig",
        projection.entry_actions.items[0].override.bytes,
    );
}

test "repeated bare subagent waits share one row of their own" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● sent to reviewer · review the change\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● sent to tester · run the tests\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● waited for reviewer, tester\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● checked reviewer, tester\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 5, .bytes = "● waited for tester\n", .class = .tool_status } },
    };
    const args = [_][]const u8{
        "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"review the change\"}",
        "{\"action\":\"message\",\"agent\":\"tester\",\"message\":\"run the tests\"}",
        "{\"action\":\"wait\"}",
        "{\"action\":\"status\"}",
        "{\"action\":\"wait\"}",
    };
    var details: [5]ToolDetailRecord = undefined;
    for (&details, args, 0..) |*detail, arguments_json, index| detail.* = .{
        .entry_id = @intCast(index + 1),
        .tool_name = @constCast("subagent"),
        .activity_kind = .subagent,
        .arguments_json = @constCast(arguments_json),
        .outcome = .completed,
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "● Messaged subagents\n" ++
            "├ Messaged reviewer\n" ++
            "├ Messaged tester\n" ++
            "├ Waited for tester\n" ++
            "└ Checked reviewer, tester",
        projection.entry_actions.items[0].override.bytes,
    );

    const lone_entries = [_]TranscriptEntry{ entries[2], entries[4] };
    const lone_details = [_]ToolDetailRecord{ details[2], details[4] };
    var waits = try build(alloc, &lone_entries, &lone_details, 120);
    defer waits.deinit(alloc);
    try std.testing.expectEqualStrings("● Waited for tester", waits.entry_actions.items[0].override.bytes);
}

fn agentColorThemeForTest() shared_theme.Theme {
    var theme = shared_theme.fx_dark;
    theme.agent_1_style = "\x1b[38;2;255;0;0m";
    theme.agent_2_style = "\x1b[1;38;2;0;255;0m";
    theme.agent_3_style = "\x1b[38;2;0;0;255;48;2;9;9;9m";
    return theme;
}

fn withoutSgrForTest(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        if (std.mem.startsWith(u8, text[index..], "\x1b[")) {
            if (std.mem.findScalarPos(u8, text, index, 'm')) |end| {
                index = end + 1;
                continue;
            }
        }
        try out.append(alloc, text[index]);
        index += 1;
    }
    return out.toOwnedSlice(alloc);
}

const AgentColorFixture = struct {
    entries: [7]TranscriptEntry,
    details: [7]ToolDetailRecord,

    fn init() AgentColorFixture {
        const statuses = [_][]const u8{
            "● sent to reviewer · review the change\n",
            "● sent to tester · run the tests\n",
            "● waited for reviewer, tester\n",
            "● checked reviewer, tester\n",
            "● waited for subagents\n",
            "● tester failed · the token expired\n",
            "● reviewer busy; message not sent · again\n",
        };
        const args = [_][]const u8{
            "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"review the change\"}",
            "{\"action\":\"message\",\"agent\":\"tester\",\"message\":\"run the tests\"}",
            "{\"action\":\"wait\"}",
            "{\"action\":\"status\"}",
            "{\"action\":\"wait\"}",
            "{}",
            "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"again\"}",
        };
        var fixture: AgentColorFixture = undefined;
        for (&fixture.entries, &fixture.details, statuses, args, 0..) |*entry, *detail, status, arguments_json, index| {
            entry.* = .{ .raw_bytes = .{ .id = @intCast(index + 1), .bytes = status, .class = .tool_status } };
            detail.* = .{
                .entry_id = @intCast(index + 1),
                .tool_name = @constCast("subagent"),
                .activity_kind = .subagent,
                .arguments_json = @constCast(arguments_json),
                .outcome = if (index >= 5) .failed else .completed,
            };
        }
        return fixture;
    }
};

test "subagent rows name each agent in its theme color and give the row its style back after it" {
    const alloc = std.testing.allocator;
    const style: SummaryStyle = .{ .text_style = "\x1b[2m", .reset_style = "\x1b[0m", .failure_style = "\x1b[31m" };
    const fixture = AgentColorFixture.init();
    var builtin = try buildStyled(alloc, &fixture.entries, &fixture.details, 120, style, .{});
    defer builtin.deinit(alloc);

    const theme = agentColorThemeForTest();
    shared_theme.activate(theme);
    defer shared_theme.activate(shared_theme.fx_dark);
    var colored = try buildStyled(alloc, &fixture.entries, &fixture.details, 120, style, .{});
    defer colored.deinit(alloc);
    const bytes = colored.entry_actions.items[0].override.bytes;
    errdefer std.debug.print("group:\n{s}\n", .{bytes});

    const reviewer = shared_theme.agentStyle(theme, "reviewer");
    const tester = shared_theme.agentStyle(theme, "tester");
    try std.testing.expect(reviewer.len > 0 and tester.len > 0);
    const name = struct {
        fn of(scratch: std.mem.Allocator, open: []const u8, agent: []const u8, restyle: []const u8) ![]const u8 {
            return std.mem.concat(scratch, u8, &.{ open, agent, shared_theme.closingFor(open), restyle });
        }
    }.of;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const expected = [_][]const u8{
        try std.mem.concat(arena, u8, &.{ "Messaged ", try name(arena, tester, "tester", style.text_style) }),
        try std.mem.concat(arena, u8, &.{ "Checked ", try name(arena, reviewer, "reviewer", style.text_style), ", ", try name(arena, tester, "tester", style.text_style) }),
        try std.mem.concat(arena, u8, &.{ "\x1b[31m", try name(arena, tester, "tester", style.failure_style), " failed" }),
        try std.mem.concat(arena, u8, &.{ "\x1b[31mCouldn't message ", try name(arena, reviewer, "reviewer", style.failure_style), " (busy)" }),
    };
    for (expected) |want| {
        std.testing.expect(std.mem.find(u8, bytes, want) != null) catch |err| {
            std.debug.print("missing: {f}\n", .{std.zig.fmtString(want)});
            return err;
        };
    }
    try std.testing.expect(std.mem.find(u8, bytes, "Waited for subagents") != null);

    const plain = try withoutSgrForTest(alloc, bytes);
    defer alloc.free(plain);
    const builtin_plain = try withoutSgrForTest(alloc, builtin.entry_actions.items[0].override.bytes);
    defer alloc.free(builtin_plain);
    try std.testing.expectEqualStrings(builtin_plain, plain);
}

test "a narrow subagent row clips a colored name without changing its width or leaving the color on" {
    const alloc = std.testing.allocator;
    const style: SummaryStyle = .{ .text_style = "\x1b[2m", .reset_style = "\x1b[0m", .failure_style = "\x1b[31m" };
    const fixture = AgentColorFixture.init();
    for ([_]u16{ 12, 18, 24, 40 }) |cols| {
        var builtin = try buildStyled(alloc, &fixture.entries, &fixture.details, cols, style, .{});
        defer builtin.deinit(alloc);
        shared_theme.activate(agentColorThemeForTest());
        const colored = buildStyled(alloc, &fixture.entries, &fixture.details, cols, style, .{});
        shared_theme.activate(shared_theme.fx_dark);
        var projection = try colored;
        defer projection.deinit(alloc);
        var builtin_lines = std.mem.splitScalar(u8, builtin.entry_actions.items[0].override.bytes, '\n');
        var lines = std.mem.splitScalar(u8, projection.entry_actions.items[0].override.bytes, '\n');
        while (lines.next()) |line| {
            const builtin_line = builtin_lines.next().?;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            try std.testing.expectEqual(display_width.visibleWidthIgnoringAnsi(builtin_line), display_width.visibleWidthIgnoringAnsi(line));
            if (std.mem.find(u8, line, "\x1b[") != null) try std.testing.expect(std.mem.endsWith(u8, line, "\x1b[0m"));
        }
        try std.testing.expect(builtin_lines.next() == null);
    }
}

test "a builtin theme leaves subagent rows byte for byte as they were" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("", shared_theme.agentStyle(shared_theme.current(), "reviewer"));
    const fixture = AgentColorFixture.init();
    for (fixture.entries, fixture.details) |entry, record| {
        const phrase = std.mem.trim(u8, entry.raw_bytes.bytes[4..], "\n");
        const parts = (try subagentRowPhraseParts(arena, phrase, &record, false)).?;
        try std.testing.expectEqualStrings(try parts.plain(arena), try parts.styled(arena, "\x1b[2m"));
        try std.testing.expectEqualStrings((try subagentRowPhrase(arena, phrase, &record, false)).?, try parts.styled(arena, "\x1b[2m"));
    }
}

test "subagent row parts find the agent names wherever the row puts them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { phrase: []const u8, args: ?[]const u8, names: []const u8 };
    const message = "{\"action\":\"message\",\"agent\":\"pr-lister\",\"message\":\"List open PRs\"}";
    const cases = [_]Case{
        .{ .phrase = "sent to pr-lister · List open PRs", .args = message, .names = "pr-lister" },
        .{ .phrase = "pr-lister working · List open PRs", .args = message, .names = "pr-lister" },
        .{ .phrase = "pr-lister still running", .args = message, .names = "pr-lister" },
        .{ .phrase = "pr-lister feedback not applied", .args = message, .names = "pr-lister" },
        .{ .phrase = "Denied pr-lister", .args = message, .names = "pr-lister" },
        .{ .phrase = "waiting for pr-lister, tester", .args = "{\"action\":\"wait\"}", .names = "pr-lister, tester" },
        .{ .phrase = "waited for subagents", .args = "{\"action\":\"wait\",\"agent\":\"tester\"}", .names = "" },
        .{ .phrase = "checked subagents", .args = "{\"action\":\"status\"}", .names = "" },
        .{ .phrase = "closed subagents", .args = "{\"action\":\"close\",\"agent\":\"subagents\"}", .names = "subagents" },
        .{ .phrase = "couldn't wait for pr-lister", .args = "{\"action\":\"wait\"}", .names = "pr-lister" },
        .{ .phrase = "couldn't stop pr-lister", .args = "{\"action\":\"stop\",\"agent\":\"pr-lister\"}", .names = "pr-lister" },
        .{ .phrase = "stopping pr-lister", .args = "{\"action\":\"stop\",\"agent\":\"pr-lister\"}", .names = "pr-lister" },
        .{ .phrase = "pr-lister completed · done", .args = "{}", .names = "pr-lister" },
        .{ .phrase = "pr-lister failed · the token expired", .args = "{}", .names = "pr-lister" },
        .{ .phrase = "from pr-lister · need the repo name", .args = "{}", .names = "pr-lister" },
        .{ .phrase = "report from a subagent · done", .args = null, .names = "a subagent" },
    };
    for (cases) |case| {
        const record: ToolDetailRecord = .{
            .entry_id = 1,
            .tool_name = @constCast("subagent"),
            .activity_kind = .subagent,
            .arguments_json = if (case.args) |args| @constCast(args) else null,
        };
        const parts = (try subagentRowPhraseParts(arena, case.phrase, &record, false)).?;
        std.testing.expectEqualStrings(case.names, parts.names) catch |err| {
            std.debug.print("phrase: {s}\n", .{case.phrase});
            return err;
        };
    }
    const theme = agentColorThemeForTest();
    try std.testing.expectEqualStrings("", agentNameStyle(theme, "buil..."));
    try std.testing.expectEqualStrings("", agentNameStyle(theme, "a subagent"));
    try std.testing.expect(agentNameStyle(theme, "builder").len > 0);
}

test "saved arguments that are not usable leave rows unmerged" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read one.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read one.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran make\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Ran make\n", .class = .tool_status } },
    };
    const args = [_][]const u8{ "{\"path\":", "{\"path\":7}", "[]", "{\"command\":\"\"}" };
    const tools = [_][]const u8{ "read_file", "read_file", "shell", "shell" };
    const kinds = [_]types.ToolActivityKind{ .read, .read, .command, .command };
    var details: [4]ToolDetailRecord = undefined;
    for (&details, args, tools, kinds, 0..) |*detail, arguments_json, tool, kind, index| detail.* = .{
        .entry_id = @intCast(index + 1),
        .tool_name = @constCast(tool),
        .activity_kind = kind,
        .arguments_json = @constCast(arguments_json),
        .outcome = .completed,
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    const bytes = projection.entry_actions.items[0].override.bytes;
    try std.testing.expect(std.mem.startsWith(u8, bytes, "● Ran commands, read files ✓\n"));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, bytes, "\n"));
}

test "a failure reason is one line of plain text within the width" {
    const alloc = std.testing.allocator;
    const cols: u16 = 64;
    const hostile = "\x1b[31mstarting\x1b[0m\r\tstep\nerror: " ++ text_utils.repeat("x", 500) ++ " \xff\xfe end\n";
    const escaped = "\\x1b[31mstarting\\x1b[0m\\x0aerror: boom \\xff end";
    for ([_][]const u8{ hostile, escaped }) |result| {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 3 sh hostile.sh\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"command\":\"sh hostile.sh\"}", 3, result)};
        var projection = try build(alloc, &entries, &details, cols);
        defer projection.deinit(alloc);
        const reason = projection.entry_actions.items[0].override.bytes;
        try std.testing.expect(std.mem.findScalar(u8, reason, '\n') == null);
        try std.testing.expect(std.mem.find(u8, reason, " · xxx") != null or std.mem.find(u8, reason, " · boom") != null);
        try std.testing.expect(std.mem.find(u8, reason, "error:") == null);
        try std.testing.expect(std.mem.find(u8, reason, "exit 3 ·") == null);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(reason) <= cols);
        try std.testing.expect(std.mem.find(u8, reason, "starting") == null);
        var index: usize = 0;
        while (index < reason.len) : (index += 1) {
            if (skipSgrSequence(reason, &index)) {
                index -= 1;
                continue;
            }
            try std.testing.expect(reason[index] >= 0x20 and reason[index] != 0x7f);
        }
    }
}

test "the turn summary leads with a recap of what the turn changed and ran" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited main.zig +2 / -1\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Exited 2 sh build.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran sh build.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "  3s (↑1 ↓2)", .class = .turn_summary } },
    };
    const details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("edit_file"),
            .activity_kind = .edit,
            .arguments_json = @constCast("{\"path\":\"main.zig\"}"),
            .outcome = .completed,
        },
        storyCommandDetail(2, "{\"command\":\"sh build.sh\"}", 2, null),
        storyCommandDetail(3, "{\"command\":\"sh build.sh\"}", 0, null),
    };
    var projection = try build(alloc, &entries, &details, 120);
    defer projection.deinit(alloc);
    try std.testing.expectEqualStrings(
        "  1 file changed +2 -1 · ran 2 commands · 3s (↑1 ↓2)",
        projection.entry_actions.items[3].override.bytes,
    );

    var narrow = try build(alloc, &entries, &details, 30);
    defer narrow.deinit(alloc);
    try std.testing.expect(narrow.entry_actions.items[3] == .keep);

    const reads = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read a.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "  1s", .class = .turn_summary } },
    };
    const read_details = [_]ToolDetailRecord{.{
        .entry_id = 1,
        .tool_name = @constCast("read_file"),
        .activity_kind = .read,
        .arguments_json = @constCast("{\"path\":\"a.zig\"}"),
        .outcome = .completed,
    }};
    var read_projection = try build(alloc, &reads, &read_details, 120);
    defer read_projection.deinit(alloc);
    try std.testing.expectEqualStrings("  Explored 1 file · 1s", read_projection.entry_actions.items[1].override.bytes);
    var quiet = try build(alloc, reads[1..], &.{}, 120);
    defer quiet.deinit(alloc);
    try std.testing.expect(quiet.entry_actions.items[0] == .keep);

    const delegated = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● sent to helper · Check one-off cleanup\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read a.zig\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "  1s", .class = .turn_summary } },
    };
    const delegated_details = [_]ToolDetailRecord{
        .{
            .entry_id = 1,
            .tool_name = @constCast("subagent"),
            .activity_kind = .subagent,
            .arguments_json = @constCast("{\"action\":\"message\",\"agent\":\"helper\",\"message\":\"Check one-off cleanup\"}"),
            .outcome = .completed,
        },
        .{
            .entry_id = 2,
            .tool_name = @constCast("read_file"),
            .activity_kind = .read,
            .arguments_json = @constCast("{\"path\":\"a.zig\"}"),
            .outcome = .completed,
        },
    };
    var delegated_projection = try build(alloc, &delegated, &delegated_details, 120);
    defer delegated_projection.deinit(alloc);
    try std.testing.expect(delegated_projection.entry_actions.items[2] == .keep);
}

const StoryFuzzBytes = struct {
    bytes: []const u8,
    index: usize = 0,

    fn byte(self: *StoryFuzzBytes) u8 {
        if (self.index >= self.bytes.len) return 0;
        defer self.index += 1;
        return self.bytes[self.index];
    }

    fn chunk(self: *StoryFuzzBytes, max: usize) []const u8 {
        const wanted = self.byte() % (max + 1);
        const len = @min(wanted, self.bytes.len -| self.index);
        defer self.index += len;
        return self.bytes[self.index..][0..len];
    }

    fn int(self: *StoryFuzzBytes) i64 {
        var bits: u64 = 0;
        for (0..8) |_| bits = (bits << 8) | self.byte();
        return @bitCast(bits);
    }
};

fn checkStoryRows(input: []const u8) !void {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fuzz: StoryFuzzBytes = .{ .bytes = input };

    const statuses = [_][]const u8{
        "● Ran sh test.sh\n",
        "● Exited 1 sh test.sh\n",
        "● Read desktop/src/main.ts\n",
        "● Edited main.zig +2 / -1\n",
        "● Failed main.zig: old_string not found\n",
        "● sent to reviewer · review\n",
        "▪ Cancelled sleep 30 · What can fx do differently?",
        "⊘ Denied by auto agent rm -rf build\n",
        "● Searched createWindow(\n",
    };
    const Tool = struct { name: []const u8, kind: types.ToolActivityKind, key: []const u8 };
    const tools = [_]Tool{
        .{ .name = "shell", .kind = .command, .key = "command" },
        .{ .name = "read_file", .kind = .read, .key = "path" },
        .{ .name = "grep_files", .kind = .read, .key = "pattern" },
        .{ .name = "glob_files", .kind = .list, .key = "pattern" },
        .{ .name = "edit_file", .kind = .edit, .key = "path" },
        .{ .name = "write_file", .kind = .write, .key = "path" },
        .{ .name = "subagent", .kind = .subagent, .key = "agent" },
        .{ .name = "web_search", .kind = .read, .key = "query" },
    };
    const outcomes = [_]?types.ToolOutcomeKind{ null, .completed, .failed, .denied, .cancelled, .deferred };

    const max_calls = 12;
    var entries: [max_calls + 1]TranscriptEntry = undefined;
    var details: [max_calls]ToolDetailRecord = undefined;
    const count = 1 + fuzz.byte() % max_calls;
    for (0..count) |index| {
        const entry_id: u32 = @intCast(index + 1);
        const tool = tools[fuzz.byte() % tools.len];
        entries[index] = .{ .raw_bytes = .{
            .id = entry_id,
            .bytes = statuses[fuzz.byte() % statuses.len],
            .class = .tool_status,
        } };
        const arg_kind = fuzz.byte() % 6;
        const arguments_json: ?[]u8 = switch (arg_kind) {
            0 => null,
            4 => blk: {
                var out: std.Io.Writer.Allocating = .init(arena);
                try out.writer.writeAll("{\"path\":");
                const path = try arena.print("/w/{s}", .{fuzz.chunk(24)});
                text_utils.writeJsonCompact(path, &out.writer) catch try out.writer.writeAll("\"\"");
                try out.writer.print(",\"start_line\":{d},\"line_count\":{d}}}", .{ fuzz.int(), fuzz.int() });
                break :blk out.written();
            },
            1 => try arena.dupe(u8, fuzz.chunk(64)),
            2 => blk: {
                var out: std.Io.Writer.Allocating = .init(arena);
                try out.writer.print("{{\"action\":\"run\",\"{s}\":", .{tool.key});
                text_utils.writeJsonCompact(fuzz.chunk(48), &out.writer) catch try out.writer.writeAll("\"\"");
                try out.writer.writeByte('}');
                break :blk out.written();
            },
            3 => blk: {
                var out: std.Io.Writer.Allocating = .init(arena);
                const wrap_request = fuzz.byte() % 4 == 0;
                if (wrap_request) try out.writer.writeAll("{\"request\":");
                try out.writer.writeAll("{\"action\":\"close\",");
                if (fuzz.byte() % 5 == 0) try out.writer.writeAll("\"agent\":\"alpha\",");
                try out.writer.writeAll("\"agents\":[");
                const agent_count = fuzz.byte() % 5;
                for (0..agent_count) |agent_idx| {
                    if (agent_idx > 0) try out.writer.writeByte(',');
                    switch (fuzz.byte() % 4) {
                        0 => text_utils.writeJsonCompact(fuzz.chunk(16), &out.writer) catch try out.writer.writeAll("\"\""),
                        1 => try out.writer.writeAll("null"),
                        2 => try out.writer.print("{d}", .{fuzz.byte()}),
                        else => try out.writer.writeAll("\"alpha\""),
                    }
                }
                try out.writer.writeAll("]}");
                if (wrap_request) try out.writer.writeByte('}');
                break :blk out.written();
            },
            else => try arena.dupe(u8, "{}"),
        };
        const result = fuzz.chunk(160);
        details[index] = .{
            .entry_id = entry_id,
            .tool_name = @constCast(if (arg_kind == 3) "subagent" else tool.name),
            .activity_kind = if (arg_kind == 3) .subagent else tool.kind,
            .arguments_json = arguments_json,
            .result = if (result.len == 0) null else try arena.dupe(u8, result),
            .outcome = outcomes[fuzz.byte() % outcomes.len],
            .command_process_presentation = switch (fuzz.byte() % 5) {
                0 => null,
                1 => .{ .exit_code = 0 },
                2 => .{ .exit_code = fuzz.byte() },
                3 => .timed_out,
                else => .{ .signal = 9 },
            },
        };
    }
    entries[count] = .{ .raw_bytes = .{ .id = @intCast(count + 1), .bytes = "  2s (↑1 ↓2)", .class = .turn_summary } };
    const cols: u16 = 1 + @as(u16, fuzz.byte()) % 160;

    const pieces = [_][]const u8{
        "cd desktop",    "&&",            "git status",     "--short",    "|",        "head -5",
        "'quoted && x'", "npm run build", ";",              "FOO=1",      "sudo",     "<<EOF",
        "EOF",           "\n",            "2>&1",           "timeout 30", "./run.sh", "echo done",
        "gh issue list", "-R",            "vercel-labs/fx", "\"",         "\\",       "git -C x fetch",
    };
    for (0..count) |index| {
        if (details[index].activity_kind != .command or fuzz.byte() % 2 != 1) continue;
        var raw: std.Io.Writer.Allocating = .init(arena);
        const piece_count = 1 + fuzz.byte() % 12;
        for (0..piece_count) |piece| {
            if (piece > 0) try raw.writer.writeByte(' ');
            if (fuzz.byte() % 4 == 0) try raw.writer.writeAll(fuzz.chunk(12)) else try raw.writer.writeAll(pieces[fuzz.byte() % pieces.len]);
        }
        const display = try arena.print("{f}", .{text_utils.terminalSafe(raw.written())});
        details[index].command_display = display;
        entries[index] = .{ .raw_bytes = .{
            .id = @intCast(index + 1),
            .bytes = try arena.print("● Ran {s}\n", .{display}),
            .class = .tool_status,
        } };
    }

    const url_pieces = [_][]const u8{
        "https://", "http://",     "user:pw@", "agentclientprotocol.com", ":8443", "/", "//", "protocol",
        "v1",       "prompt-turn", "?q=1",     "#top",                    "...",
        "…",
        "[::1]",    "%2F",
    };
    const fetch_verbs = [_][]const u8{ "Fetching", "Fetched", "Failed", "Denied", "Cancelled" };
    for (0..count) |index| {
        if (fuzz.byte() % 4 != 3) continue;
        var url: std.Io.Writer.Allocating = .init(arena);
        const piece_count = 1 + fuzz.byte() % 8;
        for (0..piece_count) |_| {
            if (fuzz.byte() % 4 == 0) try url.writer.writeAll(fuzz.chunk(12)) else try url.writer.writeAll(url_pieces[fuzz.byte() % url_pieces.len]);
        }
        var arguments: std.Io.Writer.Allocating = .init(arena);
        try arguments.writer.writeAll("{\"url\":");
        text_utils.writeJsonCompact(url.written(), &arguments.writer) catch try arguments.writer.writeAll("\"\"");
        try arguments.writer.writeByte('}');
        details[index].tool_name = @constCast("web_fetch");
        details[index].activity_kind = .read;
        details[index].arguments_json = if (fuzz.byte() % 3 == 0) null else arguments.written();
        const shown = try arena.print("{f}", .{text_utils.terminalSafe(url.written())});
        entries[index] = .{ .raw_bytes = .{
            .id = @intCast(index + 1),
            .bytes = try arena.print("● {s} {s} | {s} | 120 bytes | HTTP 200 | 9ms | fetched\n", .{ fetch_verbs[fuzz.byte() % fetch_verbs.len], shown, shown }),
            .class = .tool_status,
        } };
    }

    var projection = try build(alloc, entries[0 .. count + 1], details[0..count], cols);
    defer projection.deinit(alloc);
    for (projection.entry_actions.items) |action| {
        if (action != .override) continue;
        var lines = std.mem.splitScalar(u8, action.override.bytes, '\n');
        while (lines.next()) |line| {
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
            var plain: std.Io.Writer.Allocating = .init(arena);
            var index: usize = 0;
            var link_open = false;
            while (index < line.len) {
                if (skipSgrSequence(line, &index)) continue;
                switch (skipFileLink(line, &index)) {
                    .none => {},
                    .open => {
                        try std.testing.expect(!link_open);
                        link_open = true;
                        continue;
                    },
                    .close => {
                        link_open = false;
                        continue;
                    },
                }
                try plain.writer.writeByte(line[index]);
                index += 1;
            }
            try std.testing.expect(!link_open);
            try std.testing.expect(text_utils.isTerminalSafe(plain.written()));
        }
    }
}

fn skipFileLink(text: []const u8, index: *usize) enum { none, open, close } {
    const rest = text[index.*..];
    if (std.mem.startsWith(u8, rest, link_close)) {
        index.* += link_close.len;
        return .close;
    }
    const open = "\x1b]8;;file://";
    if (!std.mem.startsWith(u8, rest, open)) return .none;
    const end = std.mem.find(u8, rest, "\x1b\\") orelse return .none;
    for (rest[open.len..end]) |byte| {
        const url_byte = std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '-' or byte == '.' or byte == '_' or byte == '~' or byte == '%';
        if (!url_byte) return .none;
    }
    index.* += end + 2;
    return .open;
}

fn fuzzStoryRows(_: void, smith: *std.testing.Smith) !void {
    var buffer: [2048]u8 = undefined;
    const len = smith.slice(&buffer);
    try checkStoryRows(buffer[0..len]);
}

test "story rows fit the width and stay plain text for fuzzed arguments and output" {
    try std.testing.fuzz({}, fuzzStoryRows, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x02\x00\x01\x02\x0ash test.sh\x00\x01\x02\x01",
            "\x05\x01\x02\x01\x10{\"path\":\"a.zig\"}\x00\x01\x01\x63",
        }) ++ @import("fuzz_corpus").tool_story_rows.*),
    });
}

test "every saved input of the tool_story_rows fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").tool_story_rows);
}

test "a session's input joins the run that started it, though the run's record keeps no session id" {
    const alloc = std.testing.allocator;
    const run_args = "{\"action\":\"run\",\"command\":\"sh loop.sh\"}";
    const interact_args = "{\"action\":\"interact\",\"session_id\":\"shell-245\"}";
    const read_args = "{\"channel_id\":\"C1\",\"message_ts\":\"1.1\"}";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran printf ok\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Still running sh loop.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Ran MCP mcp_slack_read_thread\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Exited 1 sh loop.sh\n", .class = .tool_status } },
    };
    var run = storyCommandDetail(2, run_args, 0, "1.1 108\n");
    run.command_process_presentation = null;
    run.command_display = @constCast("sh loop.sh");
    var interact = storyCommandDetail(4, interact_args, 1, "raise JSONDecodeError\n");
    interact.outcome = .failed;
    interact.command_display = @constCast("sh loop.sh");
    const details = [_]ToolDetailRecord{
        storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"printf ok\"}", 0, null),
        run,
        .{ .entry_id = 3, .tool_name = @constCast("mcp_slack_read_thread"), .activity_kind = .mcp, .outcome = .completed, .arguments_json = @constCast(read_args) },
        interact,
    };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, "Still running") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "sh loop.sh"));
    try std.testing.expect(std.mem.find(u8, text, "Exited 1 sh loop.sh · 2 calls") != null);

    var other = interact;
    other.command_display = @constCast("npm run dev");
    const other_text = try groupTextForTest(alloc, &entries, &.{ details[0], details[1], details[2], other });
    defer alloc.free(other_text);
    errdefer std.debug.print("other:\n{s}\n", .{other_text});
    try std.testing.expect(std.mem.find(u8, other_text, "Still running sh loop.sh") != null);
}

test "calls of one MCP tool share a row that counts them" {
    const alloc = std.testing.allocator;
    var entries: [5]TranscriptEntry = undefined;
    var details: [5]ToolDetailRecord = undefined;
    for (0..4) |index| {
        const id: u32 = @intCast(index + 1);
        entries[index] = .{ .raw_bytes = .{ .id = id, .bytes = "● Ran MCP mcp_slack_read_thread\n", .class = .tool_status } };
        details[index] = .{ .entry_id = id, .tool_name = @constCast("mcp_slack_read_thread"), .activity_kind = .mcp, .outcome = .completed, .arguments_json = @constCast("{\"message_ts\":\"1\"}"), .result = @constCast("{\"server\":\"slack\",\"tool\":\"mcp_slack_read_thread\",\"result\":{}}") };
    }
    entries[4] = .{ .raw_bytes = .{ .id = 5, .bytes = "● Failed mcp_slack_read_thread: rate limited\n", .class = .tool_status } };
    details[4] = .{ .entry_id = 5, .tool_name = @constCast("mcp_slack_read_thread"), .activity_kind = .mcp, .outcome = .failed, .arguments_json = @constCast("{\"message_ts\":\"2\"}") };
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, "Used Slack to read thread ×4") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "Used Slack"));
    try std.testing.expect(std.mem.find(u8, text, "Couldn't use an MCP tool") != null);
}

test "a run that returns while its command goes on stays on the row it joined, and so do its session's calls" {
    const alloc = std.testing.allocator;
    var first = storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"printf a\"}", 0, null);
    first.command_display = @constCast("printf a");
    var run = storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"sh loop.sh\"}", 0, "1 108\n");
    run.command_process_presentation = null;
    run.command_display = @constCast("sh loop.sh");
    var observe = storyCommandDetail(3, "{\"action\":\"interact\",\"session_id\":\"shell-9\"}", 0, null);
    observe.command_process_presentation = null;
    observe.command_display = @constCast("sh loop.sh");
    var stop = storyCommandDetail(4, "{\"action\":\"stop\",\"session_id\":\"shell-9\"}", 0, null);
    stop.command_display = @constCast("sh loop.sh");
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran printf a\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Still running sh loop.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Observed sh loop.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Stopped sh loop.sh\n", .class = .tool_status } },
    };
    const details = [_]ToolDetailRecord{ first, run, observe, stop };
    const wants = [_][]const u8{ "● Still running printf, sh", "● Waiting for printf, sh", "● Stopped printf, sh" };
    for (wants, 2..) |want, count| {
        const text = try groupTextForTest(alloc, entries[0..count], details[0..count]);
        defer alloc.free(text);
        errdefer std.debug.print("{d} calls:\n{s}\n", .{ count, text });
        const trimmed = std.mem.trim(u8, text, "\n");
        try std.testing.expect(std.mem.findScalar(u8, trimmed, '\n') == null);
        try std.testing.expect(std.mem.startsWith(u8, trimmed, want));
    }
}

test "a running search or edit without the argument its row needs waits in its tool's row" {
    const alloc = std.testing.allocator;
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Searching retry\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Searching\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("grep_files"), .activity_kind = .list, .arguments_json = @constCast("{\"pattern\":\"retry\"}") },
            .{ .entry_id = 2, .tool_name = @constCast("grep_files"), .activity_kind = .list, .arguments_json = @constCast("{\"pat") },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("search:\n{s}\n", .{text});
        try std.testing.expectEqualStrings("● Searching retry", std.mem.trim(u8, text, "\n"));
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Searching\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Searching\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("grep_files"), .activity_kind = .list, .arguments_json = @constCast("{}") },
            .{ .entry_id = 2, .tool_name = @constCast("grep_files"), .activity_kind = .list },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("searches:\n{s}\n", .{text});
        try std.testing.expectEqualStrings("● Searching", std.mem.trim(u8, text, "\n"));
    }
    {
        const edit_args = "{\"path\":\"/w/a.zig\",\"old_string\":\"a\",\"new_string\":\"b\"}";
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Edited /w/a.zig +1 / -1\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /w/b.zig\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Editing\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("edit_file"), .activity_kind = .edit, .arguments_json = @constCast(edit_args), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/b.zig\"}"), .outcome = .completed },
            .{ .entry_id = 3, .tool_name = @constCast("edit_file"), .activity_kind = .edit },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("edit:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "├ Edited a.zig +1/-1") != null);
        try std.testing.expect(std.mem.find(u8, text, "└ Read b.zig") != null);
        try std.testing.expect(std.mem.find(u8, text, "├ Editing") == null);
        try std.testing.expect(std.mem.find(u8, text, "└ Editing") == null);

        var named = entries;
        named[2].raw_bytes.bytes = "● Editing /w/c.zig\n";
        const named_text = try groupTextForTest(alloc, &named, &details);
        defer alloc.free(named_text);
        errdefer std.debug.print("named edit:\n{s}\n", .{named_text});
        try std.testing.expect(std.mem.find(u8, named_text, "└ Editing c.zig") != null);
        named[2].raw_bytes.bytes = "● Editing /w/a.zig\n";
        const same_text = try groupTextForTest(alloc, &named, &details);
        defer alloc.free(same_text);
        errdefer std.debug.print("same file:\n{s}\n", .{same_text});
        try std.testing.expect(std.mem.find(u8, same_text, "├ Editing") == null);
        try std.testing.expect(std.mem.find(u8, same_text, "└ Editing") == null);
    }
}

test "a running call that names nothing yet shows no row until it does" {
    const alloc = std.testing.allocator;
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Reading\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .streaming = true },
        };
        var projection = try build(alloc, &entries, &details, 120);
        defer projection.deinit(alloc);
        errdefer switch (projection.entry_actions.items[0]) {
            .override => |override| std.debug.print("lone read override: {s}\n", .{override.bytes}),
            else => |action| std.debug.print("lone read action: {s}\n", .{@tagName(action)}),
        };
        try std.testing.expect(projection.entry_actions.items[0] == .hide);
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Reading a.md\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .streaming = true },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("named:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Reading a.md") != null);
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Writing\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("write_file"), .activity_kind = .write },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("started:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Writing") != null);
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /w/a.zig\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Searching\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Running\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/a.zig\"}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("grep_files"), .activity_kind = .read, .streaming = true },
            .{ .entry_id = 3, .tool_name = @constCast("shell"), .activity_kind = .command, .streaming = true },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("after a read:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Searching") == null);
        try std.testing.expect(std.mem.find(u8, text, "Running") == null);
        try std.testing.expect(std.mem.find(u8, text, "earch") == null);
        try std.testing.expect(std.mem.find(u8, text, "command") == null);
        try std.testing.expect(std.mem.find(u8, text, "Read a.zig") != null);
        try std.testing.expect(std.mem.findScalar(u8, std.mem.trim(u8, text, "\n"), '\n') == null);
    }
}

test "reads of more of earlier outputs share one row that names each source by its short name" {
    const alloc = std.testing.allocator;
    const range = "{\"request\":{\"handle\":\"result-aaaa.txt\",\"start_byte\":4096,\"byte_count\":4096}}";
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read more output from /Users/example/work/bash-tool-mvp/.fx/skills/fx-cli-shape/SKILL.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read more output from /Users/example/work/bash-tool-mvp/.fx/skills/fx-cli-shape/references/rules.md\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast(range), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast(range), .outcome = .completed },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("files:\n{s}\n", .{text});
        try std.testing.expectEqualStrings("● Read more output from SKILL.md, rules.md", std.mem.trim(u8, text, "\n"));
    }
    {
        const cut = "● Read more output from /private/var/folders/xy/T/workspace/notes/command-line-shape-...\n";
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /private/var/folders/xy/T/workspace/notes/command-line-shape-reference-material/skills/fx-cli-shape/SKILL.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /private/var/folders/xy/T/workspace/notes/command-line-shape-reference-material/skills/fx-cli-shape/references/rules.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = cut, .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 4, .bytes = cut, .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/private/var/folders/xy/T/workspace/notes/command-line-shape-reference-material/skills/fx-cli-shape/SKILL.md\"}"), .outcome = .completed, .result_handle = @constCast("result-1111.txt") },
            .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/private/var/folders/xy/T/workspace/notes/command-line-shape-reference-material/skills/fx-cli-shape/references/rules.md\"}"), .outcome = .completed, .result_handle = @constCast("result-2222.txt") },
            .{ .entry_id = 3, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"request\":{\"handle\":\"result-1111.txt\",\"start_byte\":4096,\"byte_count\":1024}}"), .outcome = .completed },
            .{ .entry_id = 4, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"request\":{\"handle\":\"result-2222\",\"start_byte\":4096,\"byte_count\":1024}}"), .outcome = .completed },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("cut labels:\n{s}\n", .{text});
        try std.testing.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, text, "\n"), "● Read files, read more output\n"));
        try std.testing.expect(std.mem.find(u8, text, "└ Read more output from SKILL.md, rules.md") != null);
        try std.testing.expect(std.mem.find(u8, text, "command-line-shape") == null);
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran zig build test\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read more output from cd /Users/example/work && zig build test 2>&1 | tail -40\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            storyCommandDetail(1, "{\"command\":\"zig build test\"}", 0, null),
            .{ .entry_id = 2, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"fx-command-replay-0123abcd.bin\",\"start_byte\":9}"), .outcome = .completed },
        };
        details[0].command_display = @constCast("zig build test");
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("command:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "read more output") != null);
        try std.testing.expect(std.mem.find(u8, text, "earched") == null);
        try std.testing.expect(std.mem.find(u8, text, "└ Read more output from zig") != null);
        try std.testing.expect(std.mem.find(u8, text, "2>&1") == null);
        try std.testing.expect(std.mem.find(u8, text, "/Users/example") == null);
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /w/a.zig\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched zig build test output for \"FAIL\"\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/a.zig\"}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"fx-command-replay-0123abcd.bin\",\"query\":\"FAIL\"}"), .outcome = .completed },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("query:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "searched") != null);
        try std.testing.expect(std.mem.find(u8, text, "more output") == null);
    }
}

test "reads of more output keep searches, failures, and folders apart" {
    const alloc = std.testing.allocator;
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /w/a.zig\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Searched earlier conversation for \"retry budget\"\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/a.zig\"}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"search\":[\"retry budget\"]}"), .outcome = .completed },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("history search:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "● Read a file, searched\n") != null);
        try std.testing.expect(std.mem.find(u8, text, "more output") == null);
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read /w/one/SKILL.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /w/two/SKILL.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Fetched https://docs.example.com/guide/page\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 4, .bytes = "● Read more output from /w/one/SKILL.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 5, .bytes = "● Read more output from /w/two/SKILL.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 6, .bytes = "● Reading more output from https://docs.example.com/guide/page\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/one/SKILL.md\"}"), .outcome = .completed, .result_handle = @constCast("result-1111.txt") },
            .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/two/SKILL.md\"}"), .outcome = .completed, .result_handle = @constCast("result-2222.txt") },
            .{ .entry_id = 3, .tool_name = @constCast("web_fetch"), .activity_kind = .read, .arguments_json = @constCast("{\"url\":\"https://docs.example.com/guide/page\"}"), .outcome = .completed, .result_handle = @constCast("result-3333.txt") },
            .{ .entry_id = 4, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"  result-1111.txt \",\"start_byte\":10}"), .outcome = .completed },
            .{ .entry_id = 5, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"result-2222.txt\",\"start_byte\":10}"), .outcome = .completed },
            .{ .entry_id = 6, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"result-3333.txt\",\"start_byte\":10}") },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("folders:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Reading more output from SKILL.md, SKILL.md, docs.example.com") != null);
        try std.testing.expect(std.mem.find(u8, text, "/w/") == null);
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● Read more output from /w/a.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Failed more output\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"result-1111.txt\",\"start_byte\":10}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("read_tool_result"), .activity_kind = .read, .arguments_json = @constCast("{\"handle\":\"result-9999.txt\",\"start_byte\":10}"), .outcome = .failed, .result = @constCast("{\"error\":\"read_tool_result failed for handle result-9999.txt: ResultHandleNotFound.\"}") },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("failed:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "├ Read more output from a.md\n") != null);
        try std.testing.expect(std.mem.find(u8, text, "└ Couldn't read more output") != null);
    }
}

test "a subagent call whose arguments are still coming waits in the latest subagent row" {
    const alloc = std.testing.allocator;
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● checked reviewer\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Managing\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"status\"}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"act") },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("after status:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Managing") == null);
        try std.testing.expect(std.mem.findScalar(u8, std.mem.trim(u8, text, "\n"), '\n') == null);
    }
    for ([_]bool{ true, false }) |streaming| {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● checked subagents\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Managing\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"status\"}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"status\"}"), .streaming = streaming },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("arguments ended (streaming {}):\n{s}\n", .{ streaming, text });
        try std.testing.expect(std.mem.find(u8, text, "Managing") == null);
        try std.testing.expect(std.mem.find(u8, text, "● Checking subagents") != null);
    }
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● sent to reviewer · review the change\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /w/a.zig\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Managing\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"review the change\"}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/a.zig\"}"), .outcome = .completed },
            .{ .entry_id = 3, .tool_name = @constCast("subagent"), .activity_kind = .subagent },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("after message:\n{s}\n", .{text});
        try std.testing.expect(std.mem.find(u8, text, "Managing") == null);
        try std.testing.expect(std.mem.find(u8, text, "└ Read a.zig") != null);
    }
    for ([_][]const u8{ "● Managing\n", "● Managing reviewer\n" }) |status| {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● reviewer busy; message not sent\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /w/a.zig\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = status, .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"review the change\"}"), .outcome = .failed },
            .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/a.zig\"}"), .outcome = .completed },
            .{ .entry_id = 3, .tool_name = @constCast("subagent"), .activity_kind = .subagent },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("retry, {s}:\n{s}\n", .{ std.mem.trim(u8, status, "● \n"), text });
        try std.testing.expect(std.mem.find(u8, text, "└ Read a.zig") != null);
        try std.testing.expect(std.mem.find(u8, text, "└ Managing") == null);
    }
    for ([_][]const u8{ "reviewer", "tester" }) |agent| for ([_]bool{ true, false }) |with_arguments| {
        const status = try std.mem.concat(alloc, u8, &.{ "● Managing ", agent, "\n" });
        defer alloc.free(status);
        const partial: ?[]u8 = if (with_arguments) try std.mem.concat(alloc, u8, &.{ "{\"action\":\"message\",\"agent\":\"", agent, "\",\"message\":\"look at" }) else null;
        defer if (partial) |value| alloc.free(value);
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● sent to reviewer · review the change\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read /w/a.zig\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = status, .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            .{ .entry_id = 1, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = @constCast("{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"review the change\"}"), .outcome = .completed },
            .{ .entry_id = 2, .tool_name = @constCast("read_file"), .activity_kind = .read, .arguments_json = @constCast("{\"path\":\"/w/a.zig\"}"), .outcome = .completed },
            .{ .entry_id = 3, .tool_name = @constCast("subagent"), .activity_kind = .subagent, .arguments_json = partial },
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        errdefer std.debug.print("message to {s} (arguments {}):\n{s}\n", .{ agent, with_arguments, text });
        if (std.mem.eql(u8, agent, "reviewer")) {
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "reviewer"));
            try std.testing.expect(std.mem.find(u8, text, "├ Messaging reviewer") != null);
            try std.testing.expect(std.mem.find(u8, text, "└ Read a.zig") != null);
        } else {
            try std.testing.expect(std.mem.find(u8, text, "└ Starting tester") != null);
        }
    };
}

test "a command that ran after one still running keeps its own row and no check mark" {
    const alloc = std.testing.allocator;
    var background = storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"sleep 25\"}", 0, "");
    background.command_process_presentation = null;
    background.command_display = @constCast("sleep 25");
    var quick = storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"printf QUICK_OK\"}", 0, "QUICK_OK");
    quick.command_display = @constCast("printf QUICK_OK");
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Still running sleep 25\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Ran printf QUICK_OK\n", .class = .tool_status } },
    };
    const text = try groupTextForTest(alloc, &entries, &.{ background, quick });
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, "├ Still running sleep") != null);
    try std.testing.expect(std.mem.find(u8, text, "└ Ran printf") != null);
    try std.testing.expect(std.mem.find(u8, text, "✓") == null);
}

test "a row of commands shows its newest steps and counts the older ones first" {
    const alloc = std.testing.allocator;
    const commands = [_][]const u8{ "echo a", "cat notes.md", "git status", "sed -n 1p notes.md", "python3 run.py" };
    var entries: [commands.len]TranscriptEntry = undefined;
    var details: [commands.len]ToolDetailRecord = undefined;
    var json_bufs: [commands.len][64]u8 = undefined;
    var status_bufs: [commands.len][64]u8 = undefined;
    for (commands, 0..) |command, index| {
        const running = index == commands.len - 1;
        const status = try std.mem.print(&status_bufs[index], "● {s} {s}\n", .{ if (running) "Running" else "Ran", command });
        entries[index] = .{ .raw_bytes = .{ .id = @intCast(index + 1), .bytes = status, .class = .tool_status } };
        const json = try std.mem.print(&json_bufs[index], "{{\"command\":\"{s}\"}}", .{command});
        details[index] = storyCommandDetail(@intCast(index + 1), json, 0, null);
        details[index].command_display = @constCast(command);
        if (running) {
            details[index].outcome = null;
            details[index].command_process_presentation = null;
        }
    }
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("● Running +2, git status, sed, python3 run.py · 5 calls", std.mem.trim(u8, text, "\n"));

    var narrow = try build(alloc, &entries, &details, 30);
    defer narrow.deinit(alloc);
    var painted: std.ArrayList(u8) = .empty;
    defer painted.deinit(alloc);
    for (narrow.entry_actions.items) |action| switch (action) {
        .override => |override| {
            try painted.appendSlice(alloc, override.bytes);
            try painted.append(alloc, '\n');
        },
        else => {},
    };
    errdefer std.debug.print("narrow group:\n{s}\n", .{painted.items});
    const narrow_text = try visibleLinesForTest(alloc, painted.items, 30);
    defer alloc.free(narrow_text);
    try std.testing.expectEqualStrings("● Running +4, pytho… · 5 calls", std.mem.trim(u8, narrow_text, "\n"));
}

test "a session's input finds its run after a quick command joined the run's row" {
    const alloc = std.testing.allocator;
    var first = storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"printf a\"}", 0, null);
    first.command_display = @constCast("printf a");
    var run = storyCommandDetail(2, "{\"action\":\"run\",\"command\":\"sh loop.sh\"}", 0, "1 108\n");
    run.command_process_presentation = null;
    run.command_display = @constCast("sh loop.sh");
    var quick = storyCommandDetail(3, "{\"action\":\"run\",\"command\":\"printf b\"}", 0, null);
    quick.command_display = @constCast("printf b");
    quick.outcome = null;
    quick.command_process_presentation = null;
    var observe = storyCommandDetail(4, "{\"action\":\"interact\",\"session_id\":\"shell-9\"}", 0, null);
    observe.command_process_presentation = null;
    observe.command_display = @constCast("sh loop.sh");
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Ran printf a\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Still running sh loop.sh\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Running printf b\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 4, .bytes = "● Observed sh loop.sh\n", .class = .tool_status } },
    };
    const text = try groupTextForTest(alloc, &entries, &.{ first, run, quick, observe });
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    const trimmed = std.mem.trim(u8, text, "\n");
    try std.testing.expect(std.mem.findScalar(u8, trimmed, '\n') == null);
    try std.testing.expect(std.mem.startsWith(u8, trimmed, "● Waiting for printf, sh"));
}

test "a command with a here-document shows its steps, whatever the document says" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opened_pr =
        \\cd "$(cat /tmp/work/dir)"; b=fix-notes; cat > /tmp/work/body.md <<'EOF'
        \\## Summary
        \\
        \\- That row now says why, as core's status counts it: `Couldn't run ls, printf · 2 invalid fields`.
        \\EOF
        \\url=$(gh pr create --draft --head "$b" --title "Say why" --body-file /tmp/work/body.md 2>&1 | tail -1); echo "$url"; n=$(echo "$url" | grep -o '[0-9]*$'); echo $n > /tmp/work/pr; gh pr view $n --json isDraft -q '"draft=\(.isDraft)"'; gh pr view $n --json body -q .body | grep -c Summary || true
    ;
    try std.testing.expectEqualStrings("cat, gh pr create, echo +1 more", (try shortCommand(a, opened_pr)).?);
    try std.testing.expectEqualStrings("cat, wc", (try shortCommand(a, "cat > notes.md <<'EOF'\nThe model's notes\nEOF\nwc -l notes.md")).?);
    try std.testing.expectEqualStrings("cat, wc", (try shortCommand(a, "cat <<A <<-\"B\" > x\na's\nA\n\tb's\n\tB\nwc -l x")).?);
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo $((1 << 2))\nls -la")).?);
    try std.testing.expectEqualStrings("grep, wc", (try shortCommand(a, "grep x <<< \"it's\" && wc -l y")).?);
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo \"a << b\" # c << d\nls -la")).?);
    try std.testing.expectEqualStrings("wc, ls", (try shortCommand(a, "wc -c <<< \"it's\"\nls >/dev/null")).?);
    try std.testing.expectEqualStrings("cat, echo, ls", (try shortCommand(a, "cat <<EOF > f.txt; echo EOF\nbody it's\nEOF\nls >/dev/null")).?);
    try std.testing.expectEqualStrings("cat, sleep", (try shortCommand(a, "cat <<'EOF' launch marker line EOF sleep 300")).?);
    try std.testing.expectEqualStrings("cat", (try shortCommand(a, "cat <<EOF\rX\nEOF\nls -la")).?);
}

test "a line continuation joins the bytes around it in a short command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo a\\\n#b; ls -la")).?);
    try std.testing.expect(try shortCommand(a, "echo a\\\\\n#b; ls -la") == null);
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo $\\\n((1 << 2))\nls -la")).?);
    try std.testing.expectEqualStrings("id, ls, wc", (try shortCommand(a, "x=\"$\\\n(id; ls)\"; wc -l x")).?);
    const deep = "$($($($($($($($($($($($($($($($($(";
    const closed = ")))))))))))))))))";
    for ([_][2][]const u8{
        .{ "x=$\\\n(id; ls); wc -l x", "x=$(id; ls); wc -l x" },
        .{ "echo " ++ deep ++ "\"$\\\n(echo \")\")\"" ++ closed ++ "; wc -l x", "echo " ++ deep ++ "\"$(echo \")\")\"" ++ closed ++ "; wc -l x" },
    }) |pair| {
        const joined = try shortCommand(a, pair[0]);
        const plain = try shortCommand(a, pair[1]);
        try std.testing.expectEqualStrings(plain orelse "(none)", joined orelse "(none)");
    }
}

test "a backslash that ends a comment or a here-document line joins no lines in a short command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try shortCommand(a, "echo hi # comment\\\n# second; ls -la") == null);
    try std.testing.expectEqualStrings("cat", (try shortCommand(a, "cat <<'EOF\\'\nhi\nEOF\\\n# comment; ls -la")).?);
}

test "an escaped backslash before a newline in arithmetic is no line continuation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo $(( $(printf \"\\\\\n\" | wc -c) ))\nls -la")).?);
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo $((1 <<\\\n 2))\nls -la")).?);
}

test "arithmetic in double quotes keeps the quotes around it in the short command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo \"$(( $(printf \"\\\\\n\" | wc -c) ))\"\nls -la")).?);
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo \"$(( $(printf \"; rm x\") ))\"\nls -la")).?);
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo \"$(( 2 \\) ))\"\nls -la")).?);
}

test "a line continuation between the bytes of an operator changes no short command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { joined: []const u8, split: []const u8 };
    for ([_]Case{
        .{ .joined = "cat <(ls a) b\nwc -l b", .split = "cat <\\\n(ls a) b\nwc -l b" },
        .{ .joined = "tee >(wc -l) < a\nls -la", .split = "tee >\\\n\\\n(wc -l) < a\nls -la" },
        .{ .joined = "grep x <<< \"it's\" && wc -l y", .split = "grep x <\\\n<\\\n< \"it's\" && wc -l y" },
        .{ .joined = "cat <<'EOF'\nThe model's notes\nEOF\nwc -l notes.md", .split = "cat <\\\n<'EOF'\nThe model's notes\nEOF\nwc -l notes.md" },
        .{ .joined = "cat <<-EOF\n\tThe model's notes\n\tEOF\nwc -l notes.md", .split = "cat <<\\\n-EOF\n\tThe model's notes\n\tEOF\nwc -l notes.md" },
        .{ .joined = "cat << EOF\nThe model's notes\nEOF\nwc -l notes.md", .split = "cat << \\\nEOF\nThe model's notes\nEOF\nwc -l notes.md" },
        .{ .joined = "cat <<EOF\nThe model's notes\nEOF\nwc -l notes.md", .split = "cat <<E\\\nOF\nThe model's notes\nEOF\nwc -l notes.md" },
        .{ .joined = "files=(a b); ls -la; wc -l y", .split = "files=\\\n(a b); ls -la; wc -l y" },
        .{ .joined = "files=(a # it's\n b); ls -la; wc -l y", .split = "files\\\n=(a # it's\n b); ls -la; wc -l y" },
        .{ .joined = "files+=(a # it's\n b); ls -la; wc -l y", .split = "files+\\\n=(a # it's\n b); ls -la; wc -l y" },
        .{ .joined = "files+=(a # it's\n b); ls -la; wc -l y", .split = "files\\\n+=(a # it's\n b); ls -la; wc -l y" },
        .{ .joined = "files=(a # it's\n b); ls -la; wc -l y", .split = "fi\\\nles=(a # it's\n b); ls -la; wc -l y" },
        .{ .joined = "ls *(N)\nwc -l y", .split = "ls *\\\n(N)\nwc -l y" },
        .{ .joined = "ls *(N)\nwc -l y", .split = "ls *(\\\nN)\nwc -l y" },
    }) |case| {
        const joined = (try shortCommand(a, case.joined)) orelse "(own text)";
        const split = (try shortCommand(a, case.split)) orelse "(own text)";
        std.testing.expectEqualStrings(joined, split) catch |err| {
            std.debug.print("split: {s}\n", .{case.split});
            return err;
        };
    }
    try std.testing.expectEqualStrings("cat, wc", (try shortCommand(a, "cat <\\\n<'EOF'\nThe model's notes\nEOF\nwc -l notes.md")).?);
    try std.testing.expectEqualStrings("grep, wc", (try shortCommand(a, "grep x <\\\n<\\\n< \"it's\" && wc -l y")).?);
    try std.testing.expectEqualStrings("ls, wc", (try shortCommand(a, "files+\\\n=(a # it's\n b); ls -la; wc -l y")).?);
    try std.testing.expectEqualStrings("ls, wc", (try shortCommand(a, "# a\\\n(ls)\nwc -l y")).?);
    try std.testing.expectEqualStrings("echo, ls, wc", (try shortCommand(a, "echo a\\\\\n(ls)\nwc -l y")).?);
}

test "a double-quoted here-document delimiter reads its escapes and line continuations as the shell does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "cat <<\"E\\\nOF\"\nThe model's notes\nEOF\nwc -l notes.md",
        "cat <<\"E\\\"F\"\nThe model's notes\nE\"F\nwc -l notes.md",
        "cat <<\"E\\\\F\"\nThe model's notes\nE\\F\nwc -l notes.md",
        "cat <<\"E\\xF\"\nThe model's notes\nE\\xF\nwc -l notes.md",
        "cat <<\"E\\$F\"\nThe model's notes\nE$F\nwc -l notes.md",
        "cat <<\"E\\`F\"\nThe model's notes\nE`F\nwc -l notes.md",
    }) |command| {
        std.testing.expectEqualStrings("cat, wc", (try shortCommand(a, command)).?) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a quoted parenthesis in arithmetic opens or closes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo \"$(( $(printf \")))\" | wc -c) ))\"\nls -la",
        "echo $(( $(printf \"(\" | wc -c) ))\nls -la",
        "echo $(( $(printf ')' | wc -c) ))\nls -la",
        "echo $(( $(printf '\\' | wc -c) ))\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)).?) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a comment in a $( ) inside arithmetic runs to its newline, and its quotes open nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(( 1 + $(echo 2 # don't\n) ))\nls -la",
        "echo $(( 1 + $( # don't\necho 2\n) ))\nls -la",
        "echo $(( 16#ff + 1 ))\nls -la",
        "echo $(( 1 + $(echo 2#1) ))\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)).?) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a # right after a part that closes in a word is part of the word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(( 1 + $(printf %s $(echo 1)#2 | wc -c) ))\nls -la",
        "echo $(( 1 + $(printf %s \"$(echo 1)\"#2 | wc -c) ))\nls -la",
        "echo $(( 1 + $(printf %s $(( 1 + $(echo 2) ))#2 | wc -c) ))\nls -la",
        "echo $(( 1 + $(printf %s 'a'#2 | wc -c) ))\nls -la",
        "echo $(( $( (echo 2)# don't\n) ))\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)).?) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a # right after a process substitution in arithmetic is part of the word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(( 1 + $(printf %s <(echo 1)#2 | wc -c) ))\nls -la",
        "echo $(( 1 + $(printf %s >(cat >/dev/null)#2 | wc -c) ))\nls -la",
        "echo $(( 1 + $(printf %s <(echo 1)\\\n#2 | wc -c) ))\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)).?) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a # right after a glob qualifier or pattern is part of the word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo test(N)#2; ls -la",
        "echo @(a|b)#2; ls -la",
        "echo $(( 1 + $(printf %s test(N)#2 | wc -c) ))\nls -la",
        "echo $(( 1 + $(printf %s @(a|b)#2 | wc -c) ))\nls -la",
        "echo $(( 1 + $(printf %s @(a|@(b|c))#2 | wc -c) ))\nls -la",
        "shopt -s extglob\necho @(a|b)#2; ls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)).?) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "echo $(( $(f() { echo 2; }; f) ))\nls -la")).?);
}

test "an array's or a function's ( opens no pattern, so its words keep the comment rule" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(( $(a=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la",
        "echo $(( $(a+=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la",
        "echo $(( $(a=( 1 # ) don't\n 2 ); echo ${#a[@]}) ))\nls -la",
        "echo $(( $(a=\\\n(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la",
        "echo $(( $(a\\\n=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la",
        "echo $(( $(a+\\\n=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la",
        "echo $(( $(a\\\n+=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la",
        "echo $(( $(a=(1 2)# don't\necho ${#a[@]}) ))\nls -la",
        "echo $(( $(f( )# don't\n{ echo 2; }; f) ))\nls -la",
        "echo $(f( )# don't\n{ echo 2; }; f)\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "an array after a here-string's - keeps its comment rule, so the step after it shows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(( $(<<<- a=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la",
        "<<<- a=(1 # don't\n); echo hi; ls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a redirection's target name=( ) is a pattern, also after a blank, so a # after its ) starts no comment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo hi > a=(x)#2; ls -la",
        "echo hi >| a=(x)#2; ls -la",
        "echo $(( $(echo hi > a=(x)#2; echo 1) ))\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a name after a quoted blank or with a digit first opens no array, so its ( is a glob qualifier" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo x\\ a=(#qN); ls -la",
        "echo 1a=(#qN); ls -la",
        "echo x\\;a=(#qN); ls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a \\ at the end of a comment or a here-document line joins no array's name or (" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { command: []const u8, steps: []const u8 };
    for ([_]Case{
        .{ .command = "# a=\\\n(echo subshell_ok)\nls -la", .steps = "echo, ls" },
        .{ .command = "cat <<'a=\\'\nhi\na=\\\n(echo subshell_ok)\nls -la", .steps = "cat, echo, ls" },
        .{ .command = "#\\\na=(\n 1 # don't\n 2\n); echo ${#a[@]}\nls -la", .steps = "echo, ls" },
        .{ .command = "# path/to/dir\\\na=(\n 1 # don't\n 2\n); echo ${#a[@]}\nls -la", .steps = "echo, ls" },
        .{ .command = "echo $(( $(\n#\\\na=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la", .steps = "echo, ls" },
        .{ .command = "cat <<'x-y\\'\nhi\nx-y\\\na=(\n 1 # don't\n 2\n); echo ${#a[@]}\nls -la", .steps = "cat, echo, ls" },
        .{ .command = "# c\na\\\n=(\n 1 # don't\n 2\n); echo ${#a[@]}\nls -la", .steps = "echo, ls" },
    }) |case| {
        std.testing.expectEqualStrings(case.steps, (try shortCommand(a, case.command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{case.command});
            return err;
        };
    }
}

test "a comment's last \\ joins no line, and a ksh pattern of blanks or of nothing is a pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(( $( # x\\\n(echo 1 # don't\n) ) ))\nls -la",
        "echo $(( $( # x\\\n\\\n(echo 1 # don't\n) ) ))\nls -la",
        "shopt -s extglob\necho @( )#2; ls -la",
        "shopt -s extglob\necho *( )#2; ls -la",
        "shopt -s extglob\necho +( )#2; ls -la",
        "shopt -s extglob\necho !( )#2; ls -la",
        "shopt -s extglob\necho ?( )#2; ls -la",
        "shopt -s extglob\necho @(\t)#2; ls -la",
        "shopt -s extglob\necho @()#2; ls -la",
        "shopt -s extglob\necho ${x#@( )#2}; ls -la",
        "shopt -s extglob\necho $(( $(printf %s @( )#2 | wc -c) ))\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a \\ before a ksh pattern's operator makes its ( a function's (), so the # after its ) starts a comment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(f\\@()# don't\n{ echo 2; }; f@)\nls -la",
        "echo $(f\\@( )# don't\n{ echo 2; }; f@)\nls -la",
        "echo $(f\\*\\\n( )# don't\n{ echo 2; }; f\\*)\nls -la",
        "echo $(( $(f\\@( )# don't\n{ echo 2; }; f@) ))\nls -la",
        "echo $(f\\?()# don't\n{ echo 2; }; f\\?)\nls -la",
        "echo $(f\\+( )# don't\n{ echo 2; }; f+)\nls -la",
        "echo $(f\\!()# don't\n{ echo 2; }; f!)\nls -la",
        "shopt -s extglob\necho f\\\\@( )#2; ls -la",
        "shopt -s extglob\necho f\\\\?( )#2 f\\\\+()#2 f\\\\!( )#2; ls -la",
        "shopt -s extglob\necho $(( $(printf %s f\\\\@( )#2 | wc -c) ))\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a # in a glob qualifier or pattern starts no comment outside arithmetic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "shopt -s extglob\necho @(#a|b)#2; ls -la",
        "shopt -s extglob\necho @(a|#b)#2; ls -la",
        "shopt -s extglob\necho +(#a)x; ls -la",
        "echo test(#qN); ls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a blank or an operator that a \\ quotes is part of the word before a # or a (" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo x\\ #notacomment; ls -la",
        "echo x\\;#notacomment; ls -la",
        "echo x\\ (#qN); ls -la",
        "echo x\\;(#qN); ls -la",
        "echo $(( $(printf %s x\\ (#qN) | wc -c) ))\nls -la",
        "echo $(( $(printf %s x\\;(#qN) | wc -c) ))\nls -la",
        "echo x\\\\ # don't\nls -la",
        "echo a # x\\\n# don't\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a glob qualifier after a $( ) or another qualifier hides no step after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(echo /tmp)(N)#2; ls -la",
        "echo /tmp(N)(.)#2; ls -la",
        "echo $(( $(printf %s /tmp(N)(.)#2 | wc -c) ))\nls -la",
        "echo $(( $(printf %s $(echo /tmp)(N)#2 | wc -c) ))\nls -la",
        "echo $(( $(printf %s /tmp\\ (N)#2 | wc -c) ))\nls -la",
        "(echo # don't\n)\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a # right after a part that closes in a word is part of the word outside arithmetic too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo $(echo 1)#2; ls -la",
        "echo $(( 1 + 1 ))#2; ls -la",
        "echo $(printf %s $(echo 1)#2 | wc -c)\nls -la",
        "echo <(echo 1)#2; ls -la",
        "echo >(cat >/dev/null)#2; ls -la",
        "echo $(echo 1)\\\n#2; ls -la",
        "echo $(echo 1) #2; rm -rf x\nls -la",
        "echo <(echo 1) #2; rm -rf x\nls -la",
        "(echo 2)#2; rm -rf x\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)).?) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "quotes of a $( ) in double quotes inside arithmetic are their own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "echo \"$(( $(echo \"$(printf \")))\" | wc -c)\") ))\"\nls -la",
        "echo $(( $(echo \"$(printf \")\")\" | wc -c) ))\nls -la",
        "echo $(( $(echo \"$(( 1 + $(printf \")\" | wc -c) ))\") ))\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, command)).?) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a here-document closes only on a line that is its delimiter, carriage return and all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("cat, ls", (try shortCommand(a, "cat <<EOF\r\nhello\r\nEOF\r\nls -la")).?);
    try std.testing.expectEqualStrings("cat, ls", (try shortCommand(a, "cat <<-EOF\r\n\thello\r\n\tEOF\r\nls -la")).?);
    try std.testing.expectEqualStrings("cat, ls", (try shortCommand(a, "cat <<'EOF\r'\nhello\nEOF\r\nls -la")).?);
    try std.testing.expectEqualStrings("cat", (try shortCommand(a, "cat <<EOF\nhello\nEOF\r\nls -la")).?);
}

test "a carriage return stays inside the shell word a short command reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try shortCommand(a, "{\recho a; }\nls -la") == null);
    try std.testing.expectEqualStrings("echo, ls", (try shortCommand(a, "{ echo a; }\nls -la")).?);
    try std.testing.expectEqualStrings(unnamed_command, unnamedCommandName("CI=1\rpython3"));
    try std.testing.expectEqualStrings("python3", unnamedCommandName("CI=1 python3"));
}

test "a failed command's reason is the error it reports, not code it printed" {
    const printed_code =
        \\const terminal_action_field_error_code = "invalid_action_fields";
        \\    const error_value = switch (root.get("error") orelse return null) {
        \\        error.OutOfMemory => error.OutOfMemory,
        \\....
        \\sed: 1: ",12p
        \\": invalid command code ,
    ;
    try std.testing.expectEqualStrings("sed: 1: \",12p", verdictLine(printed_code, &.{ "sed", "echo" }).?);
    try std.testing.expectEqualStrings("src/main.c:3: error: bad type", verdictLine("cc -c main.c\nsrc/main.c:3: error: bad type\nmake: *** [build] Error 2", &.{"make"}).?);
    try std.testing.expectEqualStrings("FAIL  quits on click", verdictLine("running 4 tests\n FAIL  quits on click\nError: Test timed out.", &.{"sh"}).?);
    try std.testing.expectEqualStrings("json.decoder.JSONDecodeError: Expecting value", verdictLine("Traceback (most recent call last):\n  File \"x.py\", line 1\njson.decoder.JSONDecodeError: Expecting value", &.{"python3"}).?);
    try std.testing.expectEqualStrings("/bin/sh: line 1: nope: command not found", verdictLine("checking\n/bin/sh: line 1: nope: command not found", &.{"nope"}).?);
    try std.testing.expectEqualStrings("2 tests failed", verdictLine("ran 5 tests\n2 tests failed\ndone in 3s", &.{"sh"}).?);
    try std.testing.expectEqualStrings("done", verdictLine("error_code = 1\nErrorSet.read\ndone", &.{}).?);

    const alloc = std.testing.allocator;
    const display = "sed -n 28,45p f; echo ....; sed -n \"$n,$((n+12))p\" p";
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 1 " ++ display ++ "\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "  2s", .class = .turn_summary } },
    };
    var details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"sed -n 28,45p f; echo ....; sed -n \\\"$n,$((n+12))p\\\" p\"}", 1, printed_code)};
    details[0].command_display = @constCast(display);
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, "· 1: \",12p") != null);
    try std.testing.expect(std.mem.find(u8, text, "error_code") == null);
}

test "a failed command's reason is its message alone, whole when the row has room" {
    try std.testing.expectEqualStrings("No such file or directory", commandMessage("ls: missing-file: No such file or directory"));
    try std.testing.expectEqualStrings("expected type", commandMessage("src/main.zig:3:5: error: expected type"));
    try std.testing.expectEqualStrings("bad value", commandMessage("ValueError: bad value"));
    try std.testing.expectEqualStrings("Expecting value", commandMessage("json.decoder.JSONDecodeError: Expecting value"));
    try std.testing.expectEqualStrings("mismatched types", commandMessage("error[E0308]: mismatched types"));
    try std.testing.expectEqualStrings("Expected 1 arguments, but got 3.", commandMessage("src/main.ts:14:15 - error TS2554: Expected 1 arguments, but got 3."));
    try std.testing.expectEqualStrings("could not compile `app`", commandMessage("error: could not compile `app`"));
    try std.testing.expectEqualStrings("1 = 1", commandMessage("terminal_error: 1 = 1"));
    try std.testing.expectEqualStrings("undefined: foo", commandMessage("./main.go:5:2: undefined: foo"));
    try std.testing.expectEqualStrings("KeyError: 'missing_key'", commandMessage("KeyError: 'missing_key'"));
    try std.testing.expectEqualStrings("文件不存在: 找不到", commandMessage("error: 文件不存在: 找不到"));
    try std.testing.expectEqualStrings("connection error: timeout", commandMessage("RuntimeError: connection error: timeout"));
    try std.testing.expectEqualStrings("x; error: y", commandMessage("warning: x; error: y"));
    try std.testing.expectEqualStrings("Test timed out.", commandMessage("Error: Test timed out."));
    try std.testing.expectEqualStrings("not a git repository (or any of the parent directories): .git", commandMessage("fatal: not a git repository (or any of the parent directories): .git"));
    try std.testing.expectEqualStrings("cannot access 'missing-file': No such file or directory", commandMessage("ls: cannot access 'missing-file': No such file or directory"));
    try std.testing.expectEqualStrings("FAIL  quits on click", commandMessage("FAIL  quits on click"));
    try std.testing.expectEqualStrings("2 tests failed", commandMessage("2 tests failed"));
    try std.testing.expectEqualStrings("error:", commandMessage("error:"));

    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Exited 128 git status\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "  2s", .class = .turn_summary } },
    };
    const details = [_]ToolDetailRecord{storyCommandDetail(1, "{\"action\":\"run\",\"command\":\"git status\"}", 128, "fatal: not a git repository (or any of the parent directories): .git")};
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("group:\n{s}\n", .{text});
    try std.testing.expect(std.mem.find(u8, text, "· not a git repository (or any of the parent directories): .git") != null);
    try std.testing.expect(std.mem.find(u8, text, "fatal:") == null);
}

test "starting a subagent after a batch close shows Starting instead of Messaging" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read notes.md\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Managing a\n", .class = .tool_status } },
    };
    const earlier_start = subagentDetailForTest(0, "{\"action\":\"message\",\"agent\":\"a\",\"message\":\"First\"}", .completed);
    const batch_close = subagentDetailForTest(1, "{\"action\":\"close\",\"agents\":[\"a\",\"b\"]}", .completed);
    const read = storyReadDetailForTest(1, "notes.md");
    const streaming = subagentDetailForTest(2, "{\"action\":\"message\",\"agent\":\"a\",\"mess", null);
    const details = [_]ToolDetailRecord{ earlier_start, batch_close, read, streaming };
    var ordered_entries = entries;
    ordered_entries[0].raw_bytes.id = 2;
    ordered_entries[1].raw_bytes.id = 3;
    var ordered_details = details;
    ordered_details[2].entry_id = 2;
    ordered_details[3].entry_id = 3;

    const text = try groupTextForTest(alloc, &ordered_entries, &ordered_details);
    defer alloc.free(text);
    errdefer std.debug.print("after batch close:\n{s}\n", .{text});
    try std.testing.expectEqualStrings(
        "● Starting a subagent, read a file\n├ Read notes.md\n└ Starting a",
        std.mem.trim(u8, text, "\n"),
    );

    var conflict_details = ordered_details;
    conflict_details[1].arguments_json = @constCast("{\"action\":\"close\",\"agent\":\"a\",\"agents\":[\"a\",\"b\"]}");
    const conflict_text = try groupTextForTest(alloc, &ordered_entries, &conflict_details);
    defer alloc.free(conflict_text);
    errdefer std.debug.print("conflict:\n{s}\n", .{conflict_text});
    try std.testing.expectEqualStrings(
        "● Messaging a subagent, read a file\n├ Read notes.md\n└ Messaging a",
        std.mem.trim(u8, conflict_text, "\n"),
    );
}

test "a turn with only a batch close tallies every agent name like single closes" {
    const alloc = std.testing.allocator;
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const batch_entry: TranscriptEntry = .{ .raw_bytes = .{ .id = 1, .bytes = "● closed a, b\n", .class = .tool_status } };
    const batch_detail = subagentDetailForTest(1, "{\"action\":\"close\",\"agents\":[\"a\",\"b\"]}", .completed);
    var batch_tally: StoryTally = .{};
    try batch_tally.observe(scratch, batch_entry, &batch_detail);

    const single_a_entry: TranscriptEntry = .{ .raw_bytes = .{ .id = 1, .bytes = "● closed a\n", .class = .tool_status } };
    const single_b_entry: TranscriptEntry = .{ .raw_bytes = .{ .id = 2, .bytes = "● closed b\n", .class = .tool_status } };
    const single_a_detail = subagentDetailForTest(1, "{\"action\":\"close\",\"agent\":\"a\"}", .completed);
    const single_b_detail = subagentDetailForTest(2, "{\"action\":\"close\",\"agent\":\"b\"}", .completed);
    var single_tally: StoryTally = .{};
    try single_tally.observe(scratch, single_a_entry, &single_a_detail);
    try single_tally.observe(scratch, single_b_entry, &single_b_detail);

    try std.testing.expectEqual(single_tally.subagent_names.items.len, batch_tally.subagent_names.items.len);
    for (single_tally.subagent_names.items, batch_tally.subagent_names.items) |want_name, got_name| {
        try std.testing.expectEqualStrings(want_name, got_name);
    }
    const header = (try formatStoryHeader(scratch, batch_tally, .{}, .{}, true)).?;
    try std.testing.expectEqualStrings("● Used subagents", header.lead);

    const group_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● Read notes.md\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● closed a, b\n", .class = .tool_status } },
    };
    const group_details = [_]ToolDetailRecord{
        storyReadDetailForTest(1, "notes.md"),
        subagentDetailForTest(2, "{\"action\":\"close\",\"agents\":[\"a\",\"b\"]}", .completed),
    };
    const group_text = try groupTextForTest(alloc, &group_entries, &group_details);
    defer alloc.free(group_text);
    errdefer std.debug.print("batch close group:\n{s}\n", .{group_text});
    try std.testing.expectEqualStrings(
        "● Used subagents, read a file\n├ Read notes.md\n└ Closed a, b",
        std.mem.trim(u8, group_text, "\n"),
    );
}

test "single-agent and multi-agent batch close rows fold consistently and collapse retries" {
    const alloc = std.testing.allocator;
    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● sent to a · Ping\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● closing a\n", .class = .tool_status } },
        };
        var details = [_]ToolDetailRecord{
            subagentDetailForTest(1, "{\"action\":\"message\",\"agent\":\"a\",\"message\":\"Ping\"}", .completed),
            subagentDetailForTest(2, "{\"action\":\"close\",\"agents\":[\"a\"]}", null),
        };
        details[0].subagent_started = true;
        const running_text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(running_text);
        try std.testing.expectEqualStrings("● Closing a", std.mem.trim(u8, running_text, "\n"));

        details[1].outcome = .completed;
        var done_entries = entries;
        done_entries[1].raw_bytes.bytes = "● closed a\n";
        const done_text = try groupTextForTest(alloc, &done_entries, &details);
        defer alloc.free(done_text);
        try std.testing.expectEqualStrings("● Closed a", std.mem.trim(u8, done_text, "\n"));
    }

    {
        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 1, .bytes = "● couldn't close a, b · busy\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 2, .bytes = "● closed a, b\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            subagentDetailForTest(1, "{\"action\":\"close\",\"agents\":[\"a\",\"b\"]}", .failed),
            subagentDetailForTest(2, "{\"action\":\"close\",\"agents\":[\"a\",\"b\"]}", .completed),
        };
        const retry_text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(retry_text);
        try std.testing.expectEqualStrings("● Closed a, b · 2nd try", std.mem.trim(u8, retry_text, "\n"));
    }
}

test "B1879 U1: failed conflicting close with agent and agents does not mark later message as 2nd try" {
    const alloc = std.testing.allocator;
    const entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● couldn't close alpha · busy\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● sent to alpha · Ping\n", .class = .tool_status } },
    };
    var details = [_]ToolDetailRecord{
        subagentDetailForTest(1, "{\"action\":\"close\",\"agent\":\"alpha\",\"agents\":[\"alpha\",\"beta\"]}", .failed),
        subagentDetailForTest(2, "{\"action\":\"message\",\"agent\":\"alpha\",\"message\":\"Ping\"}", .completed),
    };
    details[1].subagent_started = true;
    const text = try groupTextForTest(alloc, &entries, &details);
    defer alloc.free(text);
    errdefer std.debug.print("conflict close + message:\n{s}\n", .{text});

    try std.testing.expect(std.mem.find(u8, text, "2nd try") == null);
    try std.testing.expect(std.mem.find(u8, text, "Started alpha") != null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const scratch = arena_state.allocator();
    const none_detail = subagentDetailForTest(1, "{\"action\":\"status\",\"path\":\"/tmp/x\"}", .failed);
    try std.testing.expect(subagentTarget(scratch, &none_detail) == .none);
    try std.testing.expect((try retryKey(scratch, &none_detail)) == null);
    const none_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 1, .bytes = "● couldn't check subagents\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 2, .bytes = "● sent to alpha · Ping\n", .class = .tool_status } },
    };
    var none_details = [_]ToolDetailRecord{
        none_detail,
        subagentDetailForTest(2, "{\"action\":\"message\",\"agent\":\"alpha\",\"message\":\"Ping\"}", .completed),
    };
    none_details[1].subagent_started = true;
    const none_text = try groupTextForTest(alloc, &none_entries, &none_details);
    defer alloc.free(none_text);
    try std.testing.expect(std.mem.find(u8, none_text, "2nd try") == null);
    try std.testing.expect(std.mem.find(u8, none_text, "Started alpha") != null);
}

test "B1879 U2: subagentTarget and story rows handle empty, invalid, null, duplicate, request-wrapped, and deep agents" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const scratch = arena_state.allocator();

    const deep_open: [140]u8 = @splat('[');
    const deep_close: [140]u8 = @splat(']');
    const deep_json = try std.mem.concat(scratch, u8, &.{ "{\"action\":\"close\",\"agents\":", &deep_open, "1", &deep_close, "}" });
    const unknown_cases = [_][]const u8{
        "{\"action\":\"close\",\"agents\":[]}",
        "{\"action\":\"close\",\"agents\":[\"\"]}",
        "{\"action\":\"close\",\"agents\":[1]}",
        "{\"action\":\"close\",\"agents\":[\"alpha\",123,null]}",
        "{\"action\":\"close\",\"agents\":\"alpha\"}",
        deep_json,
    };
    for (unknown_cases) |args| {
        const rec = subagentDetailForTest(1, args, .completed);
        try std.testing.expect(subagentTarget(scratch, &rec) == .unknown);

        const entries = [_]TranscriptEntry{
            .{ .raw_bytes = .{ .id = 2, .bytes = "● Read notes.md\n", .class = .tool_status } },
            .{ .raw_bytes = .{ .id = 3, .bytes = "● Managing alpha\n", .class = .tool_status } },
        };
        const details = [_]ToolDetailRecord{
            subagentDetailForTest(0, "{\"action\":\"message\",\"agent\":\"alpha\",\"message\":\"First\"}", .completed),
            rec,
            storyReadDetailForTest(2, "notes.md"),
            subagentDetailForTest(3, "{\"action\":\"message\",\"agent\":\"alpha\",\"mess", null),
        };
        const text = try groupTextForTest(alloc, &entries, &details);
        defer alloc.free(text);
        try std.testing.expect(std.mem.find(u8, text, "Messaging alpha") != null);
    }

    const null_only = subagentDetailForTest(1, "{\"action\":\"close\",\"agents\":null}", .completed);
    try std.testing.expect(subagentTarget(scratch, &null_only) == .none);
    const null_with_agent = subagentDetailForTest(1, "{\"action\":\"close\",\"agents\":null,\"agent\":\"alpha\"}", .completed);
    switch (subagentTarget(scratch, &null_with_agent)) {
        .named => |name| try std.testing.expectEqualStrings("alpha", name),
        else => return error.TestExpectedEqual,
    }

    const dup_entry: TranscriptEntry = .{ .raw_bytes = .{ .id = 1, .bytes = "● closed alpha\n", .class = .tool_status } };
    const dup_detail = subagentDetailForTest(1, "{\"action\":\"close\",\"agents\":[\"alpha\",\"alpha\"]}", .completed);
    var dup_tally: StoryTally = .{};
    try dup_tally.observe(scratch, dup_entry, &dup_detail);
    const dup_header = (try formatStoryHeader(scratch, dup_tally, .{}, .{}, true)).?;
    try std.testing.expectEqualStrings("● Used a subagent", dup_header.lead);

    const unwrapped_entries = [_]TranscriptEntry{
        .{ .raw_bytes = .{ .id = 2, .bytes = "● Read notes.md\n", .class = .tool_status } },
        .{ .raw_bytes = .{ .id = 3, .bytes = "● Managing alpha\n", .class = .tool_status } },
    };
    const wrapped_cases = [_][]const u8{
        "{\"request\":{\"action\":\"close\",\"agents\":[\"alpha\",\"beta\"]}}",
        "{\"request\":\"{\\\"action\\\":\\\"close\\\",\\\"agents\\\":[\\\"alpha\\\",\\\"beta\\\"]}\"}",
    };
    const base_details = [_]ToolDetailRecord{
        subagentDetailForTest(0, "{\"action\":\"message\",\"agent\":\"alpha\",\"message\":\"First\"}", .completed),
        subagentDetailForTest(1, "{\"action\":\"close\",\"agents\":[\"alpha\",\"beta\"]}", .completed),
        storyReadDetailForTest(2, "notes.md"),
        subagentDetailForTest(3, "{\"action\":\"message\",\"agent\":\"alpha\",\"mess", null),
    };
    const base_text = try groupTextForTest(alloc, &unwrapped_entries, &base_details);
    defer alloc.free(base_text);
    for (wrapped_cases) |wrapped_args| {
        var wrapped_details = base_details;
        wrapped_details[1].arguments_json = @constCast(wrapped_args);
        const wrapped_text = try groupTextForTest(alloc, &unwrapped_entries, &wrapped_details);
        defer alloc.free(wrapped_text);
        try std.testing.expectEqualStrings(base_text, wrapped_text);
    }
}

test "B1879 U3: checkStoryRows structured batch close agents arm produces bounded plain rows" {
    const wrapped_conflicting = [_]u8{
        0,
        6,
        5,
        3,
        0,
        0,
        3,
        0,
        5,
        'a',
        'l',
        'p',
        'h',
        'a',
        1,
        2,
        7,
        0,
        1,
        0,
        120,
    };
    try checkStoryRows(&wrapped_conflicting);

    const unwrapped_plain = [_]u8{
        0,
        6,
        5,
        3,
        1,
        1,
        2,
        0,
        4,
        'b',
        'e',
        't',
        'a',
        3,
        0,
        1,
        0,
        120,
    };
    try checkStoryRows(&unwrapped_plain);
}
