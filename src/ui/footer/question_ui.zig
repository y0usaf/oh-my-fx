const std = @import("std");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const types = @import("../../core/shared/types.zig");
const ui_render = @import("../render.zig");
const render_engine = @import("../render_engine.zig");
const question_freeform_layout = @import("question_freeform_layout.zig");

const markdown_document = render_engine.markdown_document;
const question_resolution = render_engine.question_resolution;
const markdownStyles = question_resolution.markdownStyles;
const WrappedTextLine = question_resolution.WrappedTextLine;
const nextWrappedTextLine = question_resolution.nextWrappedTextLine;

const Allocator = std.mem.Allocator;

const panel_chrome_rows: u16 = 5;

const min_panel_rows: u16 = 5;

pub fn questionPanelRowBudget(terminal_rows: u16, banner_rows: u16) u16 {
    return @max(terminal_rows -| panel_chrome_rows -| banner_rows, min_panel_rows);
}

pub fn questionPanelRowsForLayout(
    alloc: Allocator,
    projection: question_prompt.Projection,
    cols: u16,
    max_rows: u16,
) !u16 {
    const entry = projection.current_entry orelse return 1;
    const question = try composeQuestionRows(alloc, entry, cols);
    defer alloc.free(question);
    var options = try OptionRows.init(alloc, entry, cols);
    defer options.deinit(alloc);
    return @min(questionPanelRowCount(rowCount(question), options.total), @max(max_rows, 1));
}

fn questionPanelRowCount(question_rows: usize, option_rows: usize) u16 {
    return @intCast(@min(2 +| question_rows +| option_rows, std.math.maxInt(u16)));
}

const OptionRows = struct {
    text: []u8,
    starts: []usize,
    total: usize,

    fn init(alloc: Allocator, entry: question_prompt.EntryProjection, row_budget: usize) !OptionRows {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const starts = try alloc.alloc(usize, entry.options.len);
        errdefer alloc.free(starts);

        var counted: usize = 0;
        var total: usize = 0;
        for (entry.options, starts, 0..) |opt, *start, index| {
            start.* = total;
            try writeQuestionPanelOptionLine(alloc, &out.writer, entry, opt, index, row_budget);
            total += std.mem.countScalar(u8, out.written()[counted..], '\n');
            counted = out.written().len;
        }
        return .{ .text = try out.toOwnedSlice(), .starts = starts, .total = total };
    }

    fn deinit(self: *OptionRows, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.starts);
    }
};

pub fn nextPanelLine(text: []const u8, start: *usize) []const u8 {
    if (start.* >= text.len) return "";
    var line_end = start.*;
    while (line_end < text.len and text[line_end] != '\n') : (line_end += 1) {}
    const line = text[start.*..line_end];
    start.* = if (line_end < text.len) line_end + 1 else text.len;
    return line;
}

pub fn composeQuestionPanelText(
    alloc: Allocator,
    projection: question_prompt.Projection,
    cols: u16,
    max_rows: u16,
) ![]u8 {
    const row_budget: usize = cols;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    const entry = projection.current_entry orelse {
        try out.writer.writeByte('\n');
        return out.toOwnedSlice();
    };

    const question = try composeQuestionRows(alloc, entry, cols);
    defer alloc.free(question);
    const question_rows = rowCount(question);
    var options = try OptionRows.init(alloc, entry, row_budget);
    defer options.deinit(alloc);

    if (questionPanelRowCount(question_rows, options.total) > max_rows) {
        try writeWindowedQuestionPanel(alloc, &out.writer, entry, question, options, row_budget, max_rows);
        return out.toOwnedSlice();
    }

    try writeQuestionRows(&out.writer, question, question_rows, row_budget);
    try out.writer.writeByte('\n');
    try out.writer.writeAll(options.text);
    try out.writer.writeByte('\n');

    return out.toOwnedSlice();
}

fn rowCount(rows: []const u8) usize {
    return std.mem.countScalar(u8, rows, '\n') + 1;
}

fn composeQuestionRows(
    alloc: Allocator,
    entry: question_prompt.EntryProjection,
    cols: u16,
) ![]u8 {
    if (entry.question_markdown) {
        const rendered = try markdown_document.renderRows(alloc, entry.question, cols, markdownStyles());
        if (rendered.len > 0 and std.mem.findScalar(u8, entry.question, '\n') != null) return rendered;
        defer alloc.free(rendered);
        if (rendered.len > 0) return composeHeadingRows(alloc, rendered);
    }
    return composePlainQuestionRows(alloc, entry.question, cols);
}

fn composePlainQuestionRows(alloc: Allocator, question: []const u8, cols: u16) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const content_width = questionTextWidth(cols);
    var start: usize = 0;
    var first = true;
    while (first or start < question.len) {
        const line = if (question.len == 0)
            WrappedTextLine{ .content_end = 0, .next_start = 0 }
        else
            nextWrappedTextLine(question, start, content_width);
        if (!first) try out.writer.writeByte('\n');
        try out.writer.writeAll("  ");
        try out.writer.writeAll(ui_render.bold_style);
        try out.writer.writeAll(question[start..line.content_end]);
        try out.writer.writeAll(ui_render.reset_style);
        if (question.len == 0) break;
        first = false;
        start = line.next_start;
    }
    return out.toOwnedSlice();
}

fn composeHeadingRows(alloc: Allocator, rendered: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var rows = std.mem.splitScalar(u8, rendered, '\n');
    var first = true;
    while (rows.next()) |row| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        try writeRowOnBaseStyle(&out.writer, row, ui_render.bold_style, .bold);
    }
    return out.toOwnedSlice();
}

const BaseStyle = enum {
    bold,
    foreground,

    fn endParameter(self: BaseStyle) []const u8 {
        return switch (self) {
            .bold => "22",
            .foreground => "39",
        };
    }
};

fn writeRowOnBaseStyle(
    writer: *std.Io.Writer,
    row: []const u8,
    base: []const u8,
    kind: BaseStyle,
) !void {
    try writer.writeAll(base);
    var index: usize = 0;
    while (index < row.len) {
        if (row[index] != 0x1b) {
            const next = std.mem.findScalarPos(u8, row, index, 0x1b) orelse row.len;
            try writer.writeAll(row[index..next]);
            index = next;
            continue;
        }
        const end = display_width.ansiSequenceEnd(row, index);
        try writer.writeAll(row[index..end]);
        if (sgrEnds(row[index..end], kind)) try writer.writeAll(base);
        index = end;
    }
    try writer.writeAll(ui_render.reset_style);
}

fn sgrEnds(sequence: []const u8, kind: BaseStyle) bool {
    return shared_theme.sgrHasParam(sequence, "") or
        shared_theme.sgrHasParam(sequence, "0") or
        shared_theme.sgrHasParam(sequence, kind.endParameter());
}

fn writeQuestionRows(
    writer: *std.Io.Writer,
    question: []const u8,
    shown: usize,
    row_budget: usize,
) !void {
    const truncated = shown < rowCount(question);
    var rows = std.mem.splitScalar(u8, question, '\n');
    var written: usize = 0;
    while (written < shown) : (written += 1) {
        const row = rows.next() orelse break;
        if (truncated and written + 1 == shown) {
            try writeRowWithEllipsis(writer, row, row_budget);
        } else {
            try writer.writeAll(row);
        }
        try writer.writeByte('\n');
    }
}

const hyperlink_open = "\x1b]8;";
const hyperlink_close = "\x1b]8;;\x1b\\";

fn writeRowWithEllipsis(writer: *std.Io.Writer, row: []const u8, row_budget: usize) !void {
    const width = row_budget -| 1;
    var visible: usize = 0;
    var cut: usize = 0;
    var text_end: usize = 0;
    while (cut < row.len) {
        if (row[cut] == 0x1b) {
            cut = display_width.ansiSequenceEnd(row, cut);
            continue;
        }
        const unit = display_width.displayUnitAt(row, cut);
        if (unit.byte_len == 0 or visible + unit.cell_width > width) break;
        visible += unit.cell_width;
        cut += unit.byte_len;
        if (row[cut - unit.byte_len] != ' ') text_end = cut;
    }

    if (text_end == 0) {
        try writer.writeAll("  ");
    } else {
        try writer.writeAll(row[0..text_end]);
    }
    var index = text_end;
    while (index < cut) {
        if (row[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(row, index);
            try writer.writeAll(row[index..end]);
            index = end;
        } else {
            index += 1;
        }
    }
    try writer.writeAll("…");
    try writer.writeAll(ui_render.reset_style);
    if (std.mem.find(u8, row, hyperlink_open) != null) try writer.writeAll(hyperlink_close);
}

const reverse_style = "\x1b[7m";

const OptionWindow = struct {
    top: usize,
    len: usize,
};

fn solveOptionWindow(
    total: usize,
    rows: usize,
    focus_start: usize,
    focus_end: usize,
    option_starts: []const usize,
) OptionWindow {
    std.debug.assert(total > rows and rows >= 3);
    if (focus_end <= rows - 1) return .{ .top = 0, .len = rows - 1 };

    var top = focus_end - (rows - 2);
    if (top > focus_start) {
        top = focus_start;
    } else for (option_starts) |start| {
        if (start < top) continue;
        if (start <= focus_start) top = start;
        break;
    }
    if (top + rows - 1 >= total) return .{ .top = total - (rows - 1), .len = rows - 1 };
    return .{ .top = top, .len = if (top == 0) rows - 1 else rows - 2 };
}

fn writeWindowedQuestionPanel(
    alloc: Allocator,
    writer: *std.Io.Writer,
    entry: question_prompt.EntryProjection,
    question: []const u8,
    options: OptionRows,
    row_budget: usize,
    max_rows: usize,
) !void {
    const option_starts = options.starts;
    const total = options.total;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    try lines.ensureTotalCapacity(alloc, total);
    var line_start: usize = 0;
    while (line_start < options.text.len) {
        lines.appendAssumeCapacity(nextPanelLine(options.text, &line_start));
    }

    const question_lines = rowCount(question);
    const min_body: usize = @min(total, 3);
    const question_shown = @min(question_lines, @max(max_rows -| (min_body + 1), 1));
    const gap: usize = @intFromBool(max_rows -| question_shown > min_body);
    const body_rows = max_rows -| question_shown -| gap;

    try writeQuestionRows(writer, question, question_shown, row_budget);
    if (gap > 0) try writer.writeByte('\n');

    if (total <= body_rows or body_rows < 3) {
        for (lines.items[0..@min(total, body_rows)]) |line| {
            try writer.writeAll(line);
            try writer.writeByte('\n');
        }
        return;
    }

    const selected = @min(entry.choice_index, entry.options.len - 1);
    var focus_start = option_starts[selected];
    var focus_end = if (selected + 1 < option_starts.len) option_starts[selected + 1] else total;
    if (entry.options[selected].is_freeform_slot) {
        for (lines.items[focus_start..focus_end], focus_start..) |line, row| {
            if (std.mem.find(u8, line, reverse_style) == null) continue;
            focus_start = row;
            focus_end = row + 1;
            break;
        }
    }

    const window = solveOptionWindow(total, body_rows, focus_start, focus_end, option_starts);
    const window_end = window.top + window.len;
    var above: usize = 0;
    var below: usize = 0;
    for (option_starts) |start| {
        above += @intFromBool(start < window.top);
        below += @intFromBool(start >= window_end);
    }
    if (window.top > 0) try writeScrollMarker(writer, "↑", above);
    for (lines.items[window.top..window_end]) |line| {
        try writer.writeAll(line);
        try writer.writeByte('\n');
    }
    if (window_end < total) try writeScrollMarker(writer, "↓", below);
}

fn writeScrollMarker(writer: *std.Io.Writer, arrow: []const u8, count: usize) !void {
    try writer.writeAll(ui_render.dim_style);
    try writer.writeAll(question_freeform_layout.option_row_indent);
    if (count > 0) {
        try writer.print("{s} {d} more", .{ arrow, count });
    } else {
        try writer.print("{s} more", .{arrow});
    }
    try writer.writeAll(ui_render.reset_style);
    try writer.writeByte('\n');
}

fn questionTextWidth(row_budget: usize) usize {
    return @max(row_budget -| 2, 1);
}

fn writeQuestionPanelOptionLine(
    alloc: Allocator,
    writer: *std.Io.Writer,
    entry: question_prompt.EntryProjection,
    opt: question_prompt.OwnedQuestionOption,
    index: usize,
    row_budget: usize,
) !void {
    const selected = index == entry.choice_index;
    const option_style = if (selected) ui_render.selected_completion_style else ui_render.dim_style;

    var ordinal_buf: [16]u8 = undefined;
    const ordinal = std.mem.print(&ordinal_buf, "{d}) ", .{index + 1}) catch "";
    const prefix_width = question_freeform_layout.optionPrefixWidth(index);

    if (selected and opt.is_freeform_slot) {
        try writeSelectedFreeformOptionLines(writer, entry, ordinal, prefix_width, row_budget);
        return;
    }

    const label = questionOptionLabel(entry, opt);
    const description = opt.description orelse "";
    const has_description = description.len > 0;
    const description_col = if (has_description) questionDescriptionColumn(row_budget) else 0;
    const widths = questionOptionLabelWidths(index, row_budget, has_description);

    const description_width = @max(row_budget -| (if (description_col > 0) description_col else prefix_width), 1);
    const description_rows = if (has_description)
        try composeDescriptionRows(alloc, description, entry.question_markdown, description_width)
    else
        "";
    defer if (has_description) alloc.free(description_rows);
    var descriptions = std.mem.splitScalar(u8, description_rows, '\n');
    var description_row: ?[]const u8 = if (has_description) descriptions.next() else null;

    if (description_col > 0) {
        const description_indent = description_col - 1;
        var label_start: usize = 0;
        var row_index: usize = 0;
        while (row_index == 0 or label_start < label.len or description_row != null) : (row_index += 1) {
            const label_available = row_index == 0 or label_start < label.len;
            const label_line = if (!label_available or label.len == 0)
                WrappedTextLine{ .content_end = label_start, .next_start = label_start }
            else
                nextWrappedTextLine(label, label_start, if (row_index == 0) widths.first else widths.continuation);

            if (row_index == 0) {
                try writer.writeAll(option_style);
                try writer.writeAll(question_freeform_layout.option_row_indent);
                try writer.writeAll(ordinal);
            } else {
                try writer.splatByteAll(' ', prefix_width);
                try writer.writeAll(option_style);
            }
            if (label_available) try writer.writeAll(label[label_start..label_line.content_end]);
            try writer.writeAll(ui_render.reset_style);

            if (description_row) |row| {
                const visible = prefix_width + if (label_available)
                    display_width.visibleWidth(label[label_start..label_line.content_end])
                else
                    0;
                if (visible < description_indent) {
                    try writer.splatByteAll(' ', description_indent - visible);
                } else {
                    try writer.writeByte(' ');
                }
                try writer.writeAll(row);
                description_row = descriptions.next();
            }
            try writer.writeByte('\n');

            if (label_available) label_start = label_line.next_start;
        }
        return;
    }

    var start: usize = 0;
    var first = true;
    while (first or start < label.len) {
        const line = if (label.len == 0)
            WrappedTextLine{ .content_end = 0, .next_start = 0 }
        else
            nextWrappedTextLine(label, start, if (first) widths.first else widths.continuation);

        if (first) {
            try writer.writeAll(option_style);
            try writer.writeAll(question_freeform_layout.option_row_indent);
            try writer.writeAll(ordinal);
        } else {
            try writer.splatByteAll(' ', prefix_width);
            try writer.writeAll(option_style);
        }
        try writer.writeAll(label[start..line.content_end]);
        try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');
        if (label.len == 0) break;
        first = false;
        start = line.next_start;
    }

    while (description_row) |row| : (description_row = descriptions.next()) {
        try writer.splatByteAll(' ', prefix_width);
        try writer.writeAll(row);
        try writer.writeByte('\n');
    }
}

fn composeDescriptionRows(
    alloc: Allocator,
    description: []const u8,
    markdown: bool,
    width: usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    const gutter: usize = 2;
    const render_cols = std.math.cast(u16, width + gutter);
    if (markdown and render_cols != null and markdown_document.gutterWidth(render_cols.?) == gutter) {
        const rendered = try markdown_document.renderRows(alloc, description, render_cols.?, markdownStyles());
        defer alloc.free(rendered);
        var rows = std.mem.splitScalar(u8, rendered, '\n');
        while (rows.next()) |row| {
            if (markdown_document.isBlankRow(row)) continue;
            if (out.written().len > 0) try out.writer.writeByte('\n');
            const text = if (std.mem.startsWith(u8, row, "  ")) row[gutter..] else row;
            try writeRowOnBaseStyle(&out.writer, text, ui_render.dim_style, .foreground);
        }
        if (out.written().len > 0) return out.toOwnedSlice();
    }

    var start: usize = 0;
    while (start < description.len) {
        const line = nextWrappedTextLine(description, start, width);
        if (start > 0) try out.writer.writeByte('\n');
        try out.writer.writeAll(ui_render.dim_style);
        try out.writer.writeAll(description[start..line.content_end]);
        try out.writer.writeAll(ui_render.reset_style);
        start = line.next_start;
    }
    return out.toOwnedSlice();
}

fn questionOptionLabel(
    entry: question_prompt.EntryProjection,
    opt: question_prompt.OwnedQuestionOption,
) []const u8 {
    if (!opt.is_freeform_slot) return opt.label;
    return if (entry.freeform_buffer.len == 0)
        opt.label
    else
        entry.freeform_buffer;
}

const QuestionOptionLabelWidths = struct {
    first: usize,
    continuation: usize,
};

fn questionOptionLabelWidths(
    index: usize,
    row_budget: usize,
    has_description: bool,
) QuestionOptionLabelWidths {
    const prefix_width = question_freeform_layout.optionPrefixWidth(index);
    const description_col = if (has_description) questionDescriptionColumn(row_budget) else 0;
    const label_end = if (description_col > prefix_width + 2) description_col - 2 else row_budget;
    const first = @max(label_end -| prefix_width, 1);
    return .{
        .first = first,
        .continuation = if (description_col > 0)
            first
        else
            @max(row_budget -| prefix_width, 1),
    };
}

fn writeSelectedFreeformOptionLines(
    writer: *std.Io.Writer,
    entry: question_prompt.EntryProjection,
    ordinal: []const u8,
    prefix_width: usize,
    row_budget: usize,
) !void {
    const reverse = reverse_style;
    const buffer = entry.freeform_buffer;
    const cursor = question_freeform_layout.normalizedCursor(buffer, entry.freeform_cursor);
    const content_width = question_freeform_layout.contentWidth(entry.choice_index, row_budget);

    if (buffer.len == 0) {
        try writer.writeAll(ui_render.selected_completion_style);
        try writer.writeAll(question_freeform_layout.option_row_indent);
        try writer.writeAll(ordinal);
        try writer.writeAll(ui_render.reset_style);
        try writer.writeAll(reverse);
        try writer.writeByte(' ');
        try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');
        return;
    }

    var start: usize = 0;
    var first = true;
    var last_width: usize = 0;
    var trailing_hard_break = false;
    while (start < buffer.len) {
        const line = question_freeform_layout.nextLine(buffer, start, content_width);
        const end = line.content_end;
        last_width = display_width.visibleWidth(buffer[start..end]);
        trailing_hard_break = line.hard_break and line.next_start == buffer.len;

        if (first) {
            try writer.writeAll(ui_render.selected_completion_style);
            try writer.writeAll(question_freeform_layout.option_row_indent);
            try writer.writeAll(ordinal);
        } else {
            try writer.splatByteAll(' ', prefix_width);
            try writer.writeAll(ui_render.selected_completion_style);
        }

        if (cursor >= start and cursor < end) {
            try writer.writeAll(buffer[start..cursor]);
            try writer.writeAll(ui_render.reset_style);
            try writer.writeAll(reverse);
            const cursor_unit = display_width.displayUnitAt(buffer, cursor);
            const cursor_end = @min(cursor + cursor_unit.byte_len, end);
            try writer.writeAll(buffer[cursor..cursor_end]);
            try writer.writeAll(ui_render.reset_style);
            if (cursor_end < end) {
                try writer.writeAll(ui_render.selected_completion_style);
                try writer.writeAll(buffer[cursor_end..end]);
            }
        } else {
            try writer.writeAll(buffer[start..end]);
        }

        if (cursor == end and line.hard_break) {
            try writer.writeAll(ui_render.reset_style);
            try writer.writeAll(reverse);
            try writer.writeByte(' ');
        } else if (line.next_start == buffer.len and !line.hard_break and cursor == buffer.len and last_width < content_width) {
            try writer.writeAll(ui_render.reset_style);
            try writer.writeAll(reverse);
            try writer.writeByte(' ');
        }
        try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');

        first = false;
        start = line.next_start;
    }

    if (trailing_hard_break or (cursor == buffer.len and last_width == content_width)) {
        try writer.splatByteAll(' ', prefix_width);
        try writer.writeAll(reverse);
        try writer.writeByte(' ');
        try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');
    }
}

fn questionDescriptionColumn(row_budget: usize) usize {
    if (row_budget >= 72) return 38;
    if (row_budget >= 52) return 30;
    return 0;
}

pub fn composeQuestionResolutions(
    alloc: Allocator,
    prompt: *const question_prompt.QuestionPrompt,
    cancelled: bool,
    cols: u16,
) ![]u8 {
    if (cancelled) {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeCancelledResolution(&out.writer);
        return out.toOwnedSlice();
    }

    const answers = try resolvedAnswers(alloc, prompt);
    defer alloc.free(answers);
    return composeResolvedQuestionAnswers(alloc, answers, cols);
}

pub fn resolvedAnswers(
    alloc: Allocator,
    prompt: *const question_prompt.QuestionPrompt,
) ![]types.QuestionAnswer {
    const answers = try alloc.alloc(types.QuestionAnswer, prompt.entries.items.len);
    for (prompt.entries.items, answers) |entry, *answer| {
        answer.* = .{ .question = entry.question, .answer = entry.answer orelse "" };
    }
    return answers;
}

pub const composeResolvedQuestionAnswers = question_resolution.compose;

fn writeCancelledResolution(writer: *std.Io.Writer) !void {
    try writer.writeAll(ui_render.red_style);
    try writer.writeAll("▪");
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll(" Cancelled");
    try writer.writeByte('\n');
}
