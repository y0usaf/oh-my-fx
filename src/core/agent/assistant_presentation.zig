const std = @import("std");
const Allocator = std.mem.Allocator;

const text_utils = @import("../shared/text_utils.zig");
const shared_theme = @import("../shared/theme.zig");
const ansi = @import("presentation/ansi.zig");
const tu = @import("presentation/text_util.zig");
const bp = @import("presentation/block_parse.zig");
const payload = @import("presentation/payload.zig");
const inline_render = @import("presentation/inline_render.zig");
pub const builds_previews = inline_render.builds_previews;
pub const bareUrlEnd = inline_render.bareUrlEnd;
const block_render = @import("presentation/block_render.zig");

var link_id_counter: u32 = 1;

pub const setInlineCodeTheme = ansi.setInlineCodeTheme;
pub const applyTheme = ansi.applyTheme;
pub const writeHorizontalRule = ansi.writeHorizontalRule;

pub const TableColumnAlign = payload.TableColumnAlign;
pub const TableRow = payload.TableRow;
pub const TablePayload = payload.TablePayload;
pub const CodeBlockPayload = payload.CodeBlockPayload;
pub const TableCompletion = payload.TableCompletion;
pub const CodeBlockCompletion = payload.CodeBlockCompletion;
pub const ThematicRuleCompletion = payload.ThematicRuleCompletion;
pub const MarkdownCompletions = payload.MarkdownCompletions;

pub const Event = union(enum) {
    text: []u8,
    table: TablePayload,
    code_block: CodeBlockPayload,
    thematic_rule,
    attempt_start,
    operational_text_shown,
    attempt_restart: []u8,
    assistant_tail: []Event,

    pub fn clone(self: Event, alloc: Allocator) Allocator.Error!Event {
        return switch (self) {
            .text => |text| .{ .text = try alloc.dupe(u8, text) },
            .table => |table| .{ .table = try table.clone(alloc) },
            .code_block => |block| .{ .code_block = try block.clone(alloc) },
            .thematic_rule => .thematic_rule,
            .attempt_start => .attempt_start,
            .operational_text_shown => .operational_text_shown,
            .attempt_restart => |text| .{ .attempt_restart = try alloc.dupe(u8, text) },
            .assistant_tail => |events| .{ .assistant_tail = try cloneEventSlice(alloc, events) },
        };
    }

    pub fn requiresTextDrain(self: Event) bool {
        return switch (self) {
            .text, .attempt_restart, .assistant_tail => false,
            .table, .code_block, .thematic_rule, .attempt_start, .operational_text_shown => true,
        };
    }

    pub fn retainedByteCount(self: Event) usize {
        return switch (self) {
            .text => |text| text.len,
            .table => |table| blk: {
                var total: usize = table.alignments.len;
                for (table.rows) |row| {
                    total +|= row.cells.len * @sizeOf([]u8);
                    for (row.cells) |cell| total +|= cell.len;
                }
                break :blk total;
            },
            .code_block => |block| block.language.len +| block.code.len,
            .thematic_rule, .attempt_start, .operational_text_shown => 1,
            .attempt_restart => |text| text.len,
            .assistant_tail => |events| blk: {
                var total: usize = 0;
                for (events) |event| total +|= event.retainedByteCount();
                break :blk total;
            },
        };
    }

    pub fn deinit(self: *Event, alloc: Allocator) void {
        switch (self.*) {
            .text => |text| alloc.free(text),
            .table => |*table| table.deinit(alloc),
            .code_block => |*block| block.deinit(alloc),
            .thematic_rule, .attempt_start, .operational_text_shown => {},
            .attempt_restart => |text| alloc.free(text),
            .assistant_tail => |events| freeEventSlice(alloc, events),
        }
        self.* = undefined;
    }
};

fn cloneEventSlice(alloc: Allocator, source: []const Event) Allocator.Error![]Event {
    const out = try alloc.alloc(Event, source.len);
    var cloned: usize = 0;
    errdefer {
        for (out[0..cloned]) |*event| event.deinit(alloc);
        alloc.free(out);
    }
    while (cloned < source.len) : (cloned += 1) {
        out[cloned] = try source[cloned].clone(alloc);
    }
    return out;
}

pub fn freeEventSlice(alloc: Allocator, events: []Event) void {
    for (events) |*event| event.deinit(alloc);
    alloc.free(events);
}

pub const renderCodeBlockPayload = block_render.renderCodeBlockPayload;
pub const renderTablePayload = block_render.renderTablePayload;
pub const writeTableHeaderCell = block_render.writeTableHeaderCell;

pub fn parseTablePayload(alloc: Allocator, buf: []const u8) !payload.TablePayload {
    return block_render.parseTablePayload(alloc, buf, &link_id_counter);
}

const isPipeLine = bp.isPipeLine;
const max_link_url_bytes = ansi.max_link_url_bytes;
const horizontal_rule_width = ansi.horizontal_rule_width;
const dim_open = ansi.dim_open;
const dim_close = ansi.dim_close;
const table_horiz = ansi.table_horiz;

const Footnote = struct {
    label: []u8,
    number: ?usize = null,
    body: std.ArrayList(u8) = .empty,
    has_definition: bool = false,

    fn deinit(self: *Footnote, alloc: Allocator) void {
        alloc.free(self.label);
        self.body.deinit(alloc);
    }
};

const ActiveFootnote = struct {
    index: usize,
    append_body: bool,
};

const OpenOrderedItem = struct {
    content_column: usize,
    shift: usize,
};

pub const MarkdownProcessor = struct {
    line_buf: std.ArrayList(u8) = .empty,
    safe_line: std.ArrayList(u8) = .empty,
    pending_top_level_line: std.ArrayList(u8) = .empty,
    pipe_buf: std.ArrayList(u8) = .empty,
    code_buf: std.ArrayList(u8) = .empty,
    code_language: std.ArrayList(u8) = .empty,
    in_code_block: bool = false,
    code_fence: ?bp.CodeFence = null,
    in_pipe_block: bool = false,
    pipe_last_line_has_lf: bool = false,
    active_blockquote: ?bp.BlockquotePrefix = null,
    active_definition: bool = false,
    footnotes: std.ArrayList(Footnote) = .empty,
    active_footnote: ?ActiveFootnote = null,
    open_line_mode: inline_render.Mode = .committed,
    open_body_note: ?usize = null,
    open_pipe_row: ?usize = null,
    open_end_fired: bool = false,
    link_ids: *u32 = &link_id_counter,
    next_footnote_number: usize = 0,
    previous_line_was_blank: bool = true,
    open_ordered_items: std.ArrayList(OpenOrderedItem) = .empty,

    pub fn openTailByteCount(self: *const MarkdownProcessor) usize {
        var total = self.line_buf.items.len +
            self.pending_top_level_line.items.len +
            self.pipe_buf.items.len +
            self.code_buf.items.len;
        for (self.footnotes.items) |note| total += note.body.items.len;
        return total;
    }

    pub fn deinit(self: *MarkdownProcessor, alloc: Allocator) void {
        self.line_buf.deinit(alloc);
        self.safe_line.deinit(alloc);
        self.pending_top_level_line.deinit(alloc);
        self.pipe_buf.deinit(alloc);
        self.code_buf.deinit(alloc);
        self.code_language.deinit(alloc);
        self.deinitFootnotes(alloc);
        self.open_ordered_items.deinit(alloc);
    }

    pub fn reset(self: *MarkdownProcessor, alloc: Allocator) void {
        self.line_buf.clearAndFree(alloc);
        self.safe_line.clearAndFree(alloc);
        self.pending_top_level_line.clearAndFree(alloc);
        self.pipe_buf.clearAndFree(alloc);
        self.code_buf.clearAndFree(alloc);
        self.code_language.clearAndFree(alloc);
        self.deinitFootnotes(alloc);
        self.open_ordered_items.clearAndFree(alloc);
        self.in_code_block = false;
        self.code_fence = null;
        self.in_pipe_block = false;
        self.pipe_last_line_has_lf = false;
        self.active_blockquote = null;
        self.active_definition = false;
        self.active_footnote = null;
        self.next_footnote_number = 0;
        self.previous_line_was_blank = true;
    }

    fn cloneForPreview(self: *const MarkdownProcessor, alloc: Allocator, link_ids: *u32) !MarkdownProcessor {
        var copy = MarkdownProcessor{
            .link_ids = link_ids,
            .in_code_block = self.in_code_block,
            .code_fence = self.code_fence,
            .in_pipe_block = self.in_pipe_block,
            .pipe_last_line_has_lf = self.pipe_last_line_has_lf,
            .active_blockquote = self.active_blockquote,
            .active_definition = self.active_definition,
            .active_footnote = self.active_footnote,
            .next_footnote_number = self.next_footnote_number,
            .previous_line_was_blank = self.previous_line_was_blank,
        };
        errdefer copy.deinit(alloc);
        try copy.line_buf.appendSlice(alloc, self.line_buf.items);
        try copy.pending_top_level_line.appendSlice(alloc, self.pending_top_level_line.items);
        try copy.pipe_buf.appendSlice(alloc, self.pipe_buf.items);
        try copy.code_buf.appendSlice(alloc, self.code_buf.items);
        try copy.code_language.appendSlice(alloc, self.code_language.items);
        try copy.open_ordered_items.appendSlice(alloc, self.open_ordered_items.items);
        for (self.footnotes.items) |note| {
            const label = try alloc.dupe(u8, note.label);
            copy.footnotes.append(alloc, .{
                .label = label,
                .number = note.number,
                .has_definition = note.has_definition,
            }) catch |err| {
                alloc.free(label);
                return err;
            };
            const body = &copy.footnotes.items[copy.footnotes.items.len - 1].body;
            try body.appendSlice(alloc, note.body.items);
        }
        return copy;
    }

    pub fn renderProvisional(
        self: *const MarkdownProcessor,
        alloc: Allocator,
        tail: *std.ArrayList(Event),
    ) !ProvisionalResult {
        const first = tail.items.len;
        errdefer deinitEventsFrom(alloc, tail, first);
        var preview_link_id = self.link_ids.*;
        var preview = try self.cloneForPreview(alloc, &preview_link_id);
        defer preview.deinit(alloc);
        preview.open_line_mode = .{ .open_end = &preview.open_end_fired };
        var result = ProvisionalResult{};
        var collector = EventCollector{ .alloc = alloc, .events = tail };
        const completions = collector.completions();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);
        if (!preview.in_code_block) {
            const held_bytes = preview.line_buf.items.len;
            const held_pipe_rows = preview.in_pipe_block;
            if (held_pipe_rows) {
                try completeOpenTableHeader(alloc, &preview, &result);
            }
            dropIncompleteUtf8(&preview.line_buf);
            if (held_pipe_rows) hideBlockMarkersOnlyLine(&preview, &result);
            const table_row = try opensTableRowSafe(alloc, &preview);
            if (preview.in_pipe_block and !table_row) try preview.finalizePipeBlock(alloc, &out, completions.table);
            if (!table_row) {
                preview.line_buf.shrinkRetainingCapacity(try inline_render.decidedOpenLength(alloc, preview.line_buf.items));
                preview.open_line_mode = .committed;
            }
            if (preview.line_buf.items.len != held_bytes) result.open_end_applied = true;
            hideBlockMarkersOnlyLine(&preview, &result);
            if (!held_pipe_rows and table_row) try completeOpenTableHeader(alloc, &preview, &result);
        }
        try preview.flushWithCompletions(alloc, &out, completions);
        try collector.appendPendingText(&out);
        result.open_end_applied = result.open_end_applied or preview.open_end_fired;
        return result;
    }

    fn pipeBlockTakes(self: *const MarkdownProcessor, line: []const u8) bool {
        return bp.isPipeLine(line) and self.pipeBlockHasRoom(line.len);
    }

    fn pipeBlockHasRoom(self: *const MarkdownProcessor, line_bytes: usize) bool {
        return self.pipe_buf.items.len < ansi.max_pipe_buffer_bytes and
            line_bytes < ansi.max_pipe_buffer_bytes - self.pipe_buf.items.len;
    }

    fn continuesFootnote(self: *const MarkdownProcessor, line: []const u8) bool {
        return self.active_footnote != null and bp.footnoteContinuationBody(line) != null;
    }

    fn inlineMode(self: *const MarkdownProcessor, line_has_lf: bool) inline_render.Mode {
        return if (line_has_lf) .committed else self.open_line_mode;
    }

    fn markOpenBodyLine(self: *MarkdownProcessor, line_has_lf: bool) void {
        const active = self.active_footnote orelse return;
        if (!line_has_lf and active.append_body) self.open_body_note = active.index;
    }

    fn openRows(self: *const MarkdownProcessor) block_render.OpenRows {
        if (!self.open_line_mode.isOpenEnd()) return .{};
        if (self.open_pipe_row) |first| return .{ .first = first, .mode = self.open_line_mode };
        if (self.pipe_last_line_has_lf) return .{};
        const lines = std.mem.count(u8, self.pipe_buf.items, "\n");
        return .{ .first = lines -| 1, .mode = self.open_line_mode };
    }

    pub fn push(self: *MarkdownProcessor, alloc: Allocator, input: []const u8, out: *std.ArrayList(u8)) !void {
        try self.pushWithCompletions(alloc, input, out, .{});
    }

    pub fn pushWithTableCompletion(
        self: *MarkdownProcessor,
        alloc: Allocator,
        input: []const u8,
        out: *std.ArrayList(u8),
        completion: ?*const payload.TableCompletion,
    ) !void {
        try self.pushWithCompletions(alloc, input, out, .{ .table = completion });
    }

    pub fn pushWithCompletions(
        self: *MarkdownProcessor,
        alloc: Allocator,
        input: []const u8,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        for (input) |byte| {
            if (byte == '\n') {
                const line_end = self.line_buf.items.len - @intFromBool(
                    self.line_buf.items.len > 0 and self.line_buf.items[self.line_buf.items.len - 1] == '\r',
                );
                try self.handleModelLine(alloc, self.line_buf.items[0..line_end], true, out, completions);
                self.line_buf.clearRetainingCapacity();
            } else {
                try self.line_buf.append(alloc, byte);
            }
        }
    }

    pub fn flush(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        try self.flushWithCompletions(alloc, out, .{});
    }

    pub fn flushWithTableCompletion(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completion: ?*const payload.TableCompletion,
    ) !void {
        try self.flushWithCompletions(alloc, out, .{ .table = completion });
    }

    pub fn flushWithCompletions(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        defer self.active_blockquote = null;
        defer self.active_definition = false;
        defer self.active_footnote = null;
        defer self.open_ordered_items.clearRetainingCapacity();
        const had_partial_line = self.line_buf.items.len > 0;
        const len_before = out.items.len;
        if (self.line_buf.items.len > 0) {
            try self.handleModelLine(alloc, self.line_buf.items, false, out, completions);
            self.line_buf.clearRetainingCapacity();
        }
        try self.flushPendingTopLevelLine(alloc, out);
        if (had_partial_line and out.items.len > len_before and out.items[out.items.len - 1] == '\n') {
            out.items.len -= 1;
        }
        if (self.in_pipe_block) try self.finalizePipeBlock(alloc, out, completions.table);
        if (self.in_code_block) {
            try self.finalizeCodeBlock(alloc, out, completions.code);
            self.in_code_block = false;
            self.code_fence = null;
        }
        try self.flushFootnotes(alloc, out);
    }

    fn handleModelLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        self.safe_line.clearRetainingCapacity();
        try text_utils.appendTerminalSafeText(alloc, &self.safe_line, line);
        try self.handleLine(alloc, self.safe_line.items, line_has_lf, out, completions);
    }

    fn handleLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completions: payload.MarkdownCompletions,
    ) !void {
        const fs = self.footnoteSink();
        defer self.previous_line_was_blank = tu.isBlankMarkdownLine(line);

        if (self.in_code_block) {
            self.active_definition = false;
            if (self.code_fence) |fence| {
                if (bp.closesCodeFence(line, fence)) {
                    try self.finalizeCodeBlock(alloc, out, completions.code);
                    self.in_code_block = false;
                    self.code_fence = null;
                    return;
                }
            } else if (!tu.isBlankMarkdownLine(line) and !bp.hasIndentedCodePrefix(line)) {
                try self.finalizeCodeBlock(alloc, out, completions.code);
                self.in_code_block = false;
                try self.handleLine(alloc, line, line_has_lf, out, completions);
                return;
            }
            const code_line = if (self.code_fence) |fence|
                bp.stripFenceIndent(line, fence.indent)
            else if (!tu.isBlankMarkdownLine(line))
                bp.deindentCodeLine(line)
            else
                line;
            try self.appendCodeLine(alloc, code_line, line_has_lf, out, completions.code);
            return;
        }

        if (self.in_pipe_block) {
            self.active_definition = false;
            if (self.pipeBlockTakes(line)) {
                try self.pipe_buf.appendSlice(alloc, line);
                try self.pipe_buf.append(alloc, '\n');
                self.pipe_last_line_has_lf = line_has_lf;
                return;
            }
            try self.finalizePipeBlock(alloc, out, completions.table);
        }

        if (self.active_footnote) |active| {
            if (bp.footnoteContinuationBody(line)) |body| {
                if (active.append_body) {
                    var note = &self.footnotes.items[active.index];
                    try note.body.append(alloc, '\n');
                    try note.body.appendSlice(alloc, body);
                    self.markOpenBodyLine(line_has_lf);
                }
                return;
            }
            self.active_footnote = null;
        }

        if (bp.parseFootnoteDefinition(line)) |definition| {
            self.active_definition = false;
            try self.flushPendingTopLevelLine(alloc, out);
            try self.beginFootnoteDefinition(alloc, definition);
            self.markOpenBodyLine(line_has_lf);
            return;
        }

        if (completions.thematic_rule != null and self.pending_top_level_line.items.len > 0) {
            if (bp.parseSetextUnderline(line)) |level| {
                self.active_definition = false;
                try block_render.writeHeading(alloc, level, tu.withoutTerminalHardBreakMarker(self.pending_top_level_line.items, true), out, &fs, self.link_ids, .committed);
                try out.append(alloc, '\n');
                self.pending_top_level_line.clearRetainingCapacity();
                return;
            }
            if (bp.definitionMarkerBody(line)) |body| {
                try self.flushPendingTopLevelLine(alloc, out);
                try block_render.writeDefinitionLine(alloc, body, line_has_lf, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
                self.active_definition = true;
                return;
            }
            self.active_definition = false;
            try self.flushPendingTopLevelLine(alloc, out);
        }

        if (self.active_blockquote) |blockquote| {
            self.active_definition = false;
            if (bp.isLazyBlockquoteContinuation(line)) {
                try block_render.writeBlockquoteLine(alloc, blockquote, line, line_has_lf, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
                try out.append(alloc, '\n');
                return;
            }
            self.active_blockquote = null;
        }

        const indented_list_item = bp.hasIndentedCodePrefix(line) and
            (bp.parseUnorderedList(line) != null or bp.parseOrderedList(line) != null);
        const plus_in_code_position = indented_list_item and self.previous_line_was_blank and tu.leftTrim(line)[0] == '+';
        if (indented_list_item and !plus_in_code_position) {
            self.active_definition = false;
            try self.processLine(alloc, line, line_has_lf, out);
            try out.append(alloc, '\n');
            return;
        }

        if (self.previous_line_was_blank and bp.hasIndentedCodePrefix(line)) {
            self.active_definition = false;
            self.in_code_block = true;
            self.code_fence = null;
            self.code_language.clearRetainingCapacity();
            try self.appendCodeLine(alloc, bp.deindentCodeLine(line), line_has_lf, out, completions.code);
            return;
        }

        if (!self.in_code_block and bp.isPipeLine(line)) {
            self.active_definition = false;
            self.in_pipe_block = true;
            try self.pipe_buf.appendSlice(alloc, line);
            try self.pipe_buf.append(alloc, '\n');
            self.pipe_last_line_has_lf = line_has_lf;
            return;
        }

        if (bp.parseCodeFence(line)) |fence| {
            self.active_definition = false;
            self.in_code_block = true;
            self.code_fence = fence;
            self.code_language.clearRetainingCapacity();
            try self.code_language.appendSlice(alloc, bp.codeFenceLanguage(line));
            return;
        }

        if (self.active_definition) {
            if (bp.definitionMarkerBody(line)) |body| {
                try block_render.writeDefinitionLine(alloc, body, line_has_lf, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
                return;
            }
        }
        self.active_definition = false;

        if (line_has_lf and completions.thematic_rule != null and bp.isSetextCandidate(line)) {
            try self.pending_top_level_line.appendSlice(alloc, line);
            return;
        }

        if (bp.isHorizontalRule(line)) {
            if (completions.thematic_rule) |completion| {
                try completion.deliver(completion.ctx, out);
                return;
            }
        }

        try self.processLine(alloc, line, line_has_lf, out);
        try out.append(alloc, '\n');
    }

    fn appendCodeLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
        completion: ?*const payload.CodeBlockCompletion,
    ) !void {
        if (completion != null) {
            try self.code_buf.appendSlice(alloc, line);
            try self.code_buf.append(alloc, '\n');
            return;
        }
        try self.processLine(alloc, line, line_has_lf, out);
        try out.append(alloc, '\n');
    }

    fn flushPendingTopLevelLine(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.pending_top_level_line.items.len == 0) return;
        try self.processLine(alloc, self.pending_top_level_line.items, true, out);
        try out.append(alloc, '\n');
        self.pending_top_level_line.clearRetainingCapacity();
    }

    fn processLine(
        self: *MarkdownProcessor,
        alloc: Allocator,
        line: []const u8,
        line_has_lf: bool,
        out: *std.ArrayList(u8),
    ) !void {
        const fs = self.footnoteSink();
        if (self.in_code_block) {
            try ansi.writeMarked(alloc, out, shared_theme.current().rule_open, ansi.vertical_rule_prefix, .dim);
            try out.appendSlice(alloc, line);
            return;
        }

        const shift = self.orderedItemShift(line);

        if (bp.isHorizontalRule(line)) {
            try ansi.writeHorizontalRule(alloc, out);
            return;
        }

        if (bp.parseHeader(tu.withoutTerminalHardBreakMarker(line, line_has_lf))) |header| {
            try block_render.writeHeading(alloc, header.level, header.content, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
            return;
        }

        if (bp.parseBlockquote(line)) |parsed| {
            const blockquote = bp.BlockquotePrefix{
                .indent = shift + parsed.indent.len,
                .depth = parsed.depth,
            };
            self.active_blockquote = if (bp.isBlockquoteParagraph(parsed.content)) blockquote else null;
            try block_render.writeBlockquoteLine(alloc, blockquote, parsed.content, line_has_lf, out, &fs, self.link_ids, self.inlineMode(line_has_lf));
            return;
        }

        try out.appendNTimes(alloc, ' ', shift);
        if (try block_render.writeListLine(alloc, line, line_has_lf, .right_aligned, out, &fs, self.link_ids, self.inlineMode(line_has_lf))) {
            if (bp.parseOrderedList(line)) |item| {
                try self.open_ordered_items.append(alloc, .{
                    .content_column = item.indent.len + item.marker.len + 1,
                    .shift = shift + block_render.orderedMarkerPad(item.marker),
                });
            }
            return;
        }

        try inline_render.writeInline(alloc, tu.withoutTerminalHardBreakMarker(line, line_has_lf), out, false, &fs, self.link_ids, self.inlineMode(line_has_lf));
    }

    fn orderedItemShift(self: *MarkdownProcessor, line: []const u8) usize {
        if (tu.isBlankMarkdownLine(line)) return 0;
        const indent = line.len - tu.leftTrim(line).len;
        while (self.open_ordered_items.last()) |item| {
            if (indent >= item.content_column) return item.shift;
            _ = self.open_ordered_items.pop();
        }
        return 0;
    }

    fn finalizePipeBlock(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completion: ?*const payload.TableCompletion,
    ) !void {
        const fs = self.footnoteSink();
        defer {
            self.pipe_buf.clearRetainingCapacity();
            self.in_pipe_block = false;
            self.pipe_last_line_has_lf = false;
        }

        if (bp.isValidTable(self.pipe_buf.items)) {
            if (completion) |sink| {
                var table = try block_render.parseTablePayloadWithFootnotes(alloc, self.pipe_buf.items, &fs, self.link_ids, self.openRows());
                var delivered = false;
                errdefer if (!delivered) table.deinit(alloc);
                try sink.deliver(sink.ctx, table, out);
                delivered = true;
                return;
            }
            try block_render.renderTable(alloc, self.pipe_buf.items, out, &fs, self.link_ids, self.openRows());
            return;
        }

        var start: usize = 0;
        while (start < self.pipe_buf.items.len) {
            const end = std.mem.findScalarPos(u8, self.pipe_buf.items, start, '\n') orelse self.pipe_buf.items.len;
            const line_has_lf = if (end + 1 == self.pipe_buf.items.len) self.pipe_last_line_has_lf else true;
            try self.processLine(alloc, self.pipe_buf.items[start..end], line_has_lf, out);
            if (line_has_lf) try out.append(alloc, '\n');
            start = end + 1;
        }
    }

    fn finalizeCodeBlock(
        self: *MarkdownProcessor,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        completion: ?*const payload.CodeBlockCompletion,
    ) !void {
        defer {
            self.code_buf.clearRetainingCapacity();
            self.code_language.clearRetainingCapacity();
        }

        const sink = completion orelse return;
        var language: ?[]u8 = try alloc.dupe(u8, self.code_language.items);
        errdefer if (language) |owned| alloc.free(owned);
        const code = try alloc.dupe(u8, self.code_buf.items);
        var block = payload.CodeBlockPayload{
            .language = language.?,
            .code = code,
        };
        language = null;
        var delivered = false;
        errdefer if (!delivered) block.deinit(alloc);
        try sink.deliver(sink.ctx, block, out);
        delivered = true;
    }

    fn deinitFootnotes(self: *MarkdownProcessor, alloc: Allocator) void {
        for (self.footnotes.items) |*note| note.deinit(alloc);
        self.footnotes.clearAndFree(alloc);
    }

    fn findOrAppendFootnote(self: *MarkdownProcessor, alloc: Allocator, label: []const u8) !usize {
        for (self.footnotes.items, 0..) |note, index| {
            if (std.mem.eql(u8, note.label, label)) return index;
        }

        const owned_label = try alloc.dupe(u8, label);
        errdefer alloc.free(owned_label);
        try self.footnotes.append(alloc, .{ .label = owned_label });
        return self.footnotes.items.len - 1;
    }

    fn footnoteSink(self: *MarkdownProcessor) payload.FootnoteSink {
        return .{ .ctx = self, .register = registerFootnoteThunk };
    }

    fn registerFootnoteReference(self: *MarkdownProcessor, alloc: Allocator, label: []const u8) !usize {
        const index = try self.findOrAppendFootnote(alloc, label);
        if (self.footnotes.items[index].number == null) {
            self.next_footnote_number += 1;
            self.footnotes.items[index].number = self.next_footnote_number;
        }
        return self.footnotes.items[index].number.?;
    }

    fn beginFootnoteDefinition(
        self: *MarkdownProcessor,
        alloc: Allocator,
        definition: bp.ParsedFootnoteDefinition,
    ) !void {
        const index = try self.findOrAppendFootnote(alloc, definition.label);
        const note = &self.footnotes.items[index];
        if (note.has_definition) {
            self.active_footnote = .{ .index = index, .append_body = false };
            return;
        }
        try note.body.appendSlice(alloc, definition.body);
        note.has_definition = true;
        self.active_footnote = .{ .index = index, .append_body = true };
    }

    fn flushFootnotes(self: *MarkdownProcessor, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        const fs = self.footnoteSink();
        defer self.deinitFootnotes(alloc);
        defer self.next_footnote_number = 0;

        var has_note = false;
        for (self.footnotes.items) |note| {
            if (note.number != null and note.has_definition) {
                has_note = true;
                break;
            }
        }
        if (!has_note) return;

        while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') {
            out.items.len -= 1;
        }
        if (out.items.len > 0) {
            try out.appendSlice(alloc, "\n\n");
        } else {
            try out.append(alloc, '\n');
        }

        var number: usize = 1;
        while (number <= self.next_footnote_number) : (number += 1) {
            for (self.footnotes.items, 0..) |*note, index| {
                if (note.number != number or !note.has_definition) continue;
                try block_render.writeFootnoteDefinitionMarker(alloc, out, number);
                const last_line_mode = if (self.open_body_note == index) self.open_line_mode else .committed;
                try block_render.writeFootnoteBody(alloc, note.body.items, out, &fs, number, self.link_ids, last_line_mode);
                break;
            }
        }
    }
};

const pipe_byte: u8 = '|';
const delimiter_row_lead = "|";
const delimiter_cell = " --- |";
const max_utf8_sequence_bytes = 4;

const block_marker_bytes = "-=*#>|`_+~";

fn opensWithBlockMarkersOnly(text: []const u8) bool {
    var rest = std.mem.trim(u8, text, " \t");
    while (rest.len > 0) {
        const marker_len = leadingBlockMarkerLength(rest);
        if (marker_len == 0) return false;
        rest = std.mem.trimStart(u8, rest[marker_len..], " \t");
    }
    return true;
}

fn leadingBlockMarkerLength(text: []const u8) usize {
    if (std.mem.findScalar(u8, block_marker_bytes, text[0]) != null or text[0] == ':') return 1;
    if (std.mem.startsWith(u8, text, bp.literal_bullet)) return bp.literal_bullet.len;
    const digits = digitPrefixLength(text);
    if (digits > 0 and digits < text.len and (text[digits] == '.' or text[digits] == ')')) {
        if (digits + 1 == text.len or text[digits + 1] == ' ' or text[digits + 1] == '\t') return digits + 1;
    }
    if (std.mem.startsWith(u8, text, "[^")) {
        const close = std.mem.findScalarPos(u8, text, 2, ']') orelse return 0;
        if (close > 2 and close + 1 < text.len and text[close + 1] == ':') return close + 2;
    }
    return 0;
}

fn hideBlockMarkersOnlyLine(preview: *MarkdownProcessor, result: *ProvisionalResult) void {
    if (preview.line_buf.items.len == 0 or !opensWithBlockMarkersOnly(preview.line_buf.items)) return;
    preview.line_buf.clearRetainingCapacity();
    result.open_end_applied = true;
}

fn digitPrefixLength(text: []const u8) usize {
    var length: usize = 0;
    while (length < text.len and std.ascii.isDigit(text[length])) length += 1;
    return length;
}

pub const ProvisionalResult = struct {
    open_end_applied: bool = false,
    table_header_completed: bool = false,
};

pub fn deinitEventsFrom(alloc: Allocator, events: *std.ArrayList(Event), first: usize) void {
    for (events.items[first..]) |*event| event.deinit(alloc);
    events.shrinkRetainingCapacity(first);
}

pub fn deinitEvents(alloc: Allocator, events: *std.ArrayList(Event)) void {
    deinitEventsFrom(alloc, events, 0);
    events.deinit(alloc);
}

const EventCollector = struct {
    alloc: Allocator,
    events: *std.ArrayList(Event),
    table_sink: TableCompletion = undefined,
    code_sink: CodeBlockCompletion = undefined,
    rule_sink: ThematicRuleCompletion = undefined,

    fn completions(self: *EventCollector) MarkdownCompletions {
        self.table_sink = .{ .ctx = self, .deliver = deliverTable };
        self.code_sink = .{ .ctx = self, .deliver = deliverCode };
        self.rule_sink = .{ .ctx = self, .deliver = deliverRule };
        return .{ .table = &self.table_sink, .code = &self.code_sink, .thematic_rule = &self.rule_sink };
    }

    fn appendPendingText(self: *EventCollector, out: *std.ArrayList(u8)) !void {
        if (out.items.len == 0) return;
        const text = try self.alloc.dupe(u8, out.items);
        errdefer self.alloc.free(text);
        try self.events.append(self.alloc, .{ .text = text });
        out.clearRetainingCapacity();
    }

    fn deliverTable(raw: *anyopaque, table: TablePayload, out: *std.ArrayList(u8)) anyerror!void {
        const self: *EventCollector = @ptrCast(@alignCast(raw));
        try self.appendPendingText(out);
        try self.events.append(self.alloc, .{ .table = table });
    }

    fn deliverCode(raw: *anyopaque, block: CodeBlockPayload, out: *std.ArrayList(u8)) anyerror!void {
        const self: *EventCollector = @ptrCast(@alignCast(raw));
        try self.appendPendingText(out);
        try self.events.append(self.alloc, .{ .code_block = block });
    }

    fn deliverRule(raw: *anyopaque, out: *std.ArrayList(u8)) anyerror!void {
        const self: *EventCollector = @ptrCast(@alignCast(raw));
        try self.appendPendingText(out);
        try self.events.append(self.alloc, .thematic_rule);
    }
};

fn completeOpenTableHeader(alloc: Allocator, preview: *MarkdownProcessor, result: *ProvisionalResult) !void {
    if (preview.in_pipe_block) {
        if (!isSingleHeaderLine(preview.pipe_buf.items)) return;
        const header = std.mem.trimEnd(u8, preview.pipe_buf.items, "\n");
        if (!startsWithPipe(header) or bp.isSeparatorLine(header)) return;
        const open = preview.line_buf.items;
        if (!acceptsDelimiterNext(open)) return;
        const missing_dash: usize = @intFromBool(std.mem.findScalar(u8, open, '-') == null);
        const missing_pipe: usize = @intFromBool(std.mem.findScalar(u8, open, pipe_byte) == null);
        const delimiter_bytes = open.len + missing_dash + missing_pipe;
        if (!preview.pipeBlockHasRoom(delimiter_bytes)) return;
        try appendDelimiterRow(alloc, &preview.pipe_buf, tableColumnCount(header));
        preview.pipe_last_line_has_lf = true;
        result.table_header_completed = true;
        if (preview.line_buf.items.len > 0) {
            preview.line_buf.clearRetainingCapacity();
            result.open_end_applied = true;
        }
        return;
    }
    if (!startsWithPipe(preview.line_buf.items)) return;
    preview.safe_line.clearRetainingCapacity();
    try text_utils.appendTerminalSafeText(alloc, &preview.safe_line, preview.line_buf.items);
    const open = preview.safe_line.items;
    std.debug.assert(startsWithPipe(open));
    if (bp.isSeparatorLine(open)) return;
    const columns = tableColumnCount(open);
    try preview.pipe_buf.appendSlice(alloc, open);
    try preview.pipe_buf.append(alloc, '\n');
    preview.open_pipe_row = std.mem.count(u8, preview.pipe_buf.items, "\n") - 1;
    preview.line_buf.clearRetainingCapacity();
    preview.in_pipe_block = true;
    try appendDelimiterRow(alloc, &preview.pipe_buf, columns);
    preview.pipe_last_line_has_lf = true;
    result.table_header_completed = true;
}

fn wouldFormTable(alloc: Allocator, preview: *const MarkdownProcessor, columns: usize) !bool {
    var copy_link_id = preview.link_ids.*;
    var copy = try preview.cloneForPreview(alloc, &copy_link_id);
    defer copy.deinit(alloc);
    var found: std.ArrayList(Event) = .empty;
    defer deinitEvents(alloc, &found);
    var collector = EventCollector{ .alloc = alloc, .events = &found };
    const completions = collector.completions();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var delimiter: std.ArrayList(u8) = .empty;
    defer delimiter.deinit(alloc);
    try delimiter.append(alloc, '\n');
    try delimiter.append(alloc, pipe_byte);
    for (0..columns) |_| try delimiter.appendSlice(alloc, "---|");
    try delimiter.append(alloc, '\n');
    try copy.pushWithCompletions(alloc, delimiter.items, &out, completions);
    try copy.flushWithCompletions(alloc, &out, completions);
    for (found.items) |event| {
        if (event == .table) return true;
    }
    return false;
}

fn isSingleHeaderLine(pipe_buf: []const u8) bool {
    return pipe_buf.len > 0 and std.mem.findScalar(u8, pipe_buf, '\n') == pipe_buf.len - 1;
}

fn opensTableRow(p: *const MarkdownProcessor, line: []const u8) bool {
    if (!p.in_pipe_block) {
        if (p.continuesFootnote(line)) return false;
        if (p.previous_line_was_blank and bp.hasIndentedCodePrefix(line)) return false;
        return startsWithPipe(line);
    }
    if (!p.pipeBlockTakes(line)) return false;
    if (bp.isValidTable(p.pipe_buf.items)) return true;
    return isSingleHeaderLine(p.pipe_buf.items) and hasOnlyDelimiterBytes(line);
}

fn opensTableRowSafe(alloc: Allocator, p: *const MarkdownProcessor) !bool {
    if (!p.in_pipe_block and !startsWithPipe(p.line_buf.items)) return false;
    var safe: std.ArrayList(u8) = .empty;
    defer safe.deinit(alloc);
    try text_utils.appendTerminalSafeText(alloc, &safe, p.line_buf.items);
    if (!opensTableRow(p, safe.items)) return false;
    if (p.in_pipe_block or bp.isSeparatorLine(safe.items)) return true;
    return wouldFormTable(alloc, p, tableColumnCount(safe.items));
}

fn startsWithPipe(row: []const u8) bool {
    const trimmed = tu.leftTrim(row);
    return trimmed.len > 0 and trimmed[0] == pipe_byte;
}

fn acceptsDelimiterNext(open: []const u8) bool {
    return hasOnlyDelimiterBytes(open);
}

fn hasOnlyDelimiterBytes(line: []const u8) bool {
    for (line) |byte| switch (byte) {
        pipe_byte, ':', '-', ' ', '\t' => {},
        else => return false,
    };
    return true;
}

fn tableColumnCount(row: []const u8) usize {
    var body = std.mem.trim(u8, row, " \t");
    if (body.len > 0 and body[0] == pipe_byte) body = body[1..];
    if (body.len > 0 and body[body.len - 1] == pipe_byte and !tu.isEscapedPunctuationAt(body, body.len - 1)) {
        body = body[0 .. body.len - 1];
    }
    var pipes: usize = 0;
    for (body, 0..) |byte, index| {
        if (byte == pipe_byte and !tu.isEscapedPunctuationAt(body, index)) pipes += 1;
    }
    return pipes + 1;
}

fn appendDelimiterRow(alloc: Allocator, buf: *std.ArrayList(u8), columns: usize) !void {
    try buf.appendSlice(alloc, delimiter_row_lead);
    for (0..columns) |_| try buf.appendSlice(alloc, delimiter_cell);
    try buf.append(alloc, '\n');
}

fn dropIncompleteUtf8(held: *std.ArrayList(u8)) void {
    held.shrinkRetainingCapacity(withoutIncompleteUtf8(held.items).len);
}

fn withoutIncompleteUtf8(text: []const u8) []const u8 {
    var index = text.len;
    var scanned: usize = 0;
    while (index > 0 and scanned < max_utf8_sequence_bytes) : (scanned += 1) {
        index -= 1;
        if (isUtf8Continuation(text[index])) continue;
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch return text;
        return if (text.len - index < length) text[0..index] else text;
    }
    return text;
}

fn isUtf8Continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn registerFootnoteThunk(ctx: *anyopaque, alloc: Allocator, label: []const u8) anyerror!usize {
    const self: *MarkdownProcessor = @ptrCast(@alignCast(ctx));
    return self.registerFootnoteReference(alloc, label);
}

const PreviewPlan = struct {
    source: std.ArrayList(u8) = .empty,
    splits: std.ArrayList(usize) = .empty,
    cut: usize = 0,

    fn deinit(plan: *PreviewPlan, alloc: Allocator) void {
        plan.source.deinit(alloc);
        plan.splits.deinit(alloc);
    }
};
