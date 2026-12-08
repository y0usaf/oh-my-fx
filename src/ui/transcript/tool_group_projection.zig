const std = @import("std");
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
