const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const display_width = @import("../../core/shared/display_width.zig");
const types = @import("../../core/shared/types.zig");
const ui_render = @import("../render.zig");
const markdown_document = @import("markdown_document.zig");
const transcript_blocks = @import("transcript_blocks.zig");

const Allocator = std.mem.Allocator;

pub fn dupeAnswers(alloc: Allocator, answers: []const types.QuestionAnswer) ![]types.QuestionAnswer {
    const owned = try alloc.alloc(types.QuestionAnswer, answers.len);
    var copied: usize = 0;
    errdefer {
        for (owned[0..copied]) |answer| {
            alloc.free(answer.question);
            alloc.free(answer.answer);
        }
        alloc.free(owned);
    }
    for (answers, owned) |answer, *slot| {
        const question = try alloc.dupe(u8, answer.question);
        errdefer alloc.free(question);
        slot.* = .{ .question = question, .answer = try alloc.dupe(u8, answer.answer) };
        copied += 1;
    }
    return owned;
}

pub fn freeAnswers(alloc: Allocator, answers: []const types.QuestionAnswer) void {
    for (answers) |answer| {
        alloc.free(answer.question);
        alloc.free(answer.answer);
    }
    alloc.free(answers);
}

pub fn answersRetainedBytes(answers: []const types.QuestionAnswer) usize {
    var total: usize = 0;
    for (answers) |answer| total += answer.question.len + answer.answer.len;
    return total;
}

pub fn markdownStyles() transcript_blocks.Styles {
    return .{
        .reset_style = ui_render.reset_style,
        .dim_style = ui_render.dim_style,
        .code_highlight_theme = if (ui_render.is_light) .light else .dark,
    };
}

pub const ComposeError = error{ OutOfMemory, WriteFailed };

pub fn compose(
    alloc: Allocator,
    answers: []const types.QuestionAnswer,
    cols: u16,
) ComposeError![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    for (answers, 0..) |answer, index| {
        try writeQuestionAnswer(alloc, &out.writer, answer.question, answer.answer, index + 1, cols);
    }

    return out.toOwnedSlice();
}

fn writeQuestionAnswer(
    alloc: Allocator,
    writer: *std.Io.Writer,
    question: []const u8,
    answer: []const u8,
    number: usize,
    cols: u16,
) !void {
    var prefix_buf: [16]u8 = undefined;
    const question_prefix = std.mem.print(&prefix_buf, "  {d}) ", .{number}) catch "  ";
    var indent_buf: [16]u8 = undefined;
    const indent = blk: {
        const width = @min(display_width.visibleWidth(question_prefix), indent_buf.len);
        @memset(indent_buf[0..width], ' ');
        break :blk indent_buf[0..width];
    };
    if (!try writeMarkdownQuestion(alloc, writer, question_prefix, indent, question, cols)) {
        try writeField(writer, question_prefix, indent, question, cols, null);
    }
    try writeField(writer, indent, indent, answer, cols, ui_render.statusline_style);
}

fn writeMarkdownQuestion(
    alloc: Allocator,
    writer: *std.Io.Writer,
    first_prefix: []const u8,
    indent: []const u8,
    question: []const u8,
    cols: u16,
) !bool {
    const gutter: usize = 2;
    if (indent.len < gutter or cols < indent.len + 4) return false;
    const render_cols: u16 = @intCast(cols - (indent.len - gutter));
    if (markdown_document.gutterWidth(render_cols) != gutter) return false;

    const rendered = markdown_document.renderRows(alloc, question, render_cols, markdownStyles()) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("question", "answered question markdown failed err={s}; drawn as plain text", .{@errorName(err)});
        return false;
    };
    defer alloc.free(rendered);
    if (rendered.len == 0) return false;

    var rows = std.mem.splitScalar(u8, rendered, '\n');
    var first = true;
    while (rows.next()) |row| {
        if (!markdown_document.isBlankRow(row)) {
            try writer.writeAll(if (first) first_prefix else indent);
            try writer.writeAll(if (std.mem.startsWith(u8, row, "  ")) row[gutter..] else row);
        }
        try writer.writeByte('\n');
        first = false;
    }
    return true;
}

fn writeField(
    writer: *std.Io.Writer,
    first_prefix: []const u8,
    continuation_prefix: []const u8,
    text: []const u8,
    cols: u16,
    style: ?[]const u8,
) !void {
    var start: usize = 0;
    var first = true;
    while (first or start < text.len) {
        const prefix = if (first) first_prefix else continuation_prefix;
        const budget = @as(usize, cols) -| display_width.visibleWidth(prefix);
        const line = nextWrappedTextLine(text, start, budget);

        if (style) |row_style| try writer.writeAll(row_style);
        try writer.writeAll(prefix);
        try writer.writeAll(text[start..line.content_end]);
        if (style != null) try writer.writeAll(ui_render.reset_style);
        try writer.writeByte('\n');

        if (text.len == 0) break;
        first = false;
        start = line.next_start;
    }
}

pub const WrappedTextLine = struct {
    content_end: usize,
    next_start: usize,
};

pub fn nextWrappedTextLine(text: []const u8, start: usize, content_width: usize) WrappedTextLine {
    if (start >= text.len) return .{ .content_end = text.len, .next_start = text.len };

    const newline = std.mem.findScalar(u8, text[start..], '\n');
    const segment_end = if (newline) |relative| start + relative else text.len;
    const segment = text[start..segment_end];
    const prefix = display_width.wrapCutIgnoringAnsi(segment, content_width);
    if (prefix.len < segment.len) {
        if (prefix.len > 0) {
            const content_end = start + prefix.len;
            var next_start = content_end;
            while (next_start < segment_end and
                (text[next_start] == ' ' or text[next_start] == '\t'))
            {
                next_start += 1;
            }
            if (next_start == segment_end and segment_end < text.len) next_start += 1;
            return .{ .content_end = content_end, .next_start = next_start };
        }

        const unit = display_width.displayUnitAt(text, start);
        const end = @min(start + unit.byte_len, segment_end);
        return .{ .content_end = end, .next_start = end };
    }

    return .{
        .content_end = segment_end,
        .next_start = if (segment_end < text.len) segment_end + 1 else segment_end,
    };
}

test "nextWrappedTextLine leaves no blank row when only spaces come between the cut and a line break" {
    const text = "aaaa bbbb \ncccc";
    const first = nextWrappedTextLine(text, 0, 9);
    try std.testing.expectEqualStrings("aaaa bbbb", text[0..first.content_end]);
    const second = nextWrappedTextLine(text, first.next_start, 9);
    try std.testing.expectEqualStrings("cccc", text[first.next_start..second.content_end]);
    try std.testing.expectEqual(text.len, second.next_start);
}

test "dupeAnswers frees what it copied when an allocation fails" {
    const Check = struct {
        fn run(alloc: Allocator) !void {
            const answers = [_]types.QuestionAnswer{
                .{ .question = "Ship it?", .answer = "Yes" },
                .{ .question = "Which branch?", .answer = "main" },
                .{ .question = "Notify the team?", .answer = "" },
            };
            const owned = try dupeAnswers(alloc, &answers);
            defer freeAnswers(alloc, owned);
            try std.testing.expectEqualStrings("Which branch?", owned[1].question);
            try std.testing.expectEqualStrings("main", owned[1].answer);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{});
}
