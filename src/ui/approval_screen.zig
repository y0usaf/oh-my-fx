const std = @import("std");
const diff_mod = @import("../core/output/diff.zig");
const input_action = @import("../core/input/input_action.zig");
const display_width = @import("../core/shared/display_width.zig");
const permission_request = @import("../core/permissions/permission_request.zig");
const shared_theme = @import("../core/shared/theme.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const types = @import("../core/shared/types.zig");
const approval_readiness = @import("footer/approval_readiness.zig");
const approval_ui = @import("footer/approval_ui.zig");
const interaction_state = @import("footer/interaction_state.zig");
const approval_prompt = @import("../core/permissions/approval_prompt.zig");
const surface_frame = @import("footer/surface_frame.zig");
const transcript_blocks = @import("render_engine/transcript_blocks.zig");
const transcript_painter = @import("transcript/painter.zig");
const ui_render = @import("render.zig");

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const skipVisualRowsInLine = transcript_blocks.skipVisualRowsInLine;
const visualRowsForLine = transcript_blocks.visualRowsForLine;

const file_screen_min_rows: u16 = 8;
const file_screen_spaced_controls_min_rows: u16 = 15;
const command_screen_spaced_controls_min_rows: u16 = 13;
const review_line_number_min_width: usize = 5;
const document_scroll_wheel_rows: i32 = 3;
const transcript_review_separator_rows: usize = 2;
const progressive_transcript_entry_threshold: usize = 128;
const progressive_transcript_byte_threshold: usize = 32 * 1024;
const progressive_review_row_threshold: usize = 512;
const transcript_layout_checkpoint_lines: usize = 64;
const solid_divider_glyph = "\xe2\x94\x80";
const dotted_divider_glyph = "\xe2\x94\x84";

pub const Paint = struct {
    bytes: []u8,
    file_identity_visible: bool,
    all_decision_controls_visible: bool,
    changed_or_notice_visible: bool,
    document_scrollable: bool,
    needs_full_file_projection: bool,

    pub fn deinit(self: Paint, alloc: Allocator) void {
        alloc.free(self.bytes);
    }
};

pub const TranscriptDocumentPlan = union(enum) {
    none,
    progressive: bool,
    projected,
};

pub const TranscriptDocument = union(enum) {
    none,
    progressive: bool,
    projected: []const u8,
};

const ReviewPaintResult = struct {
    changed_or_notice_visible: bool,
    painted_rows: u16,
};

const FileDocumentWindow = struct {
    start: usize,
    end: usize,
};

const TranscriptLayoutCheckpoint = struct {
    byte_start: usize,
    visual_start: usize,
};

const TranscriptDocumentLayout = struct {
    checkpoints: []TranscriptLayoutCheckpoint,
    total_rows: usize,

    fn init(alloc: Allocator, bytes: []const u8, width: u16) !TranscriptDocumentLayout {
        var checkpoints: std.ArrayList(TranscriptLayoutCheckpoint) = .empty;
        errdefer checkpoints.deinit(alloc);
        const physical_lines = std.mem.count(u8, bytes, "\n") +
            @intFromBool(bytes.len > 0 and bytes[bytes.len - 1] != '\n');
        try checkpoints.ensureTotalCapacity(
            alloc,
            (physical_lines +| transcript_layout_checkpoint_lines - 1) /
                transcript_layout_checkpoint_lines,
        );

        var line_start: usize = 0;
        var visual_start: usize = 0;
        var line_index: usize = 0;
        while (line_start < bytes.len) {
            if (line_index % transcript_layout_checkpoint_lines == 0) {
                checkpoints.appendAssumeCapacity(.{
                    .byte_start = line_start,
                    .visual_start = visual_start,
                });
            }
            const relative_newline = std.mem.findScalar(u8, bytes[line_start..], '\n');
            const line_end = if (relative_newline) |offset| line_start + offset else bytes.len;
            visual_start += visualRowsForLine(bytes[line_start..line_end], width);
            line_index += 1;
            if (relative_newline == null) break;
            line_start = line_end + 1;
        }
        return .{
            .checkpoints = try checkpoints.toOwnedSlice(alloc),
            .total_rows = visual_start,
        };
    }

    fn deinit(self: TranscriptDocumentLayout, alloc: Allocator) void {
        alloc.free(self.checkpoints);
    }

    fn checkpointForVisualRow(self: TranscriptDocumentLayout, visual_row: usize) usize {
        std.debug.assert(self.checkpoints.len > 0);
        var low: usize = 0;
        var high = self.checkpoints.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.checkpoints[middle].visual_start <= visual_row) {
                low = middle + 1;
            } else {
                high = middle;
            }
        }
        return low -| 1;
    }
};

const FileDocumentLayout = struct {
    transcript_rows: usize,
    review_start: usize,
    chrome_start: usize,
    document_rows: usize,
    start_row: u16,
    visible_rows: u16,
    width: u16,

    fn maxScrollRows(self: FileDocumentLayout) usize {
        return self.document_rows -| @as(usize, self.visible_rows);
    }

    fn visibleWindow(self: FileDocumentLayout, scroll_rows: usize) FileDocumentWindow {
        const tail_start = self.document_rows -| @as(usize, self.visible_rows);
        const start = tail_start -| scroll_rows;
        return .{
            .start = start,
            .end = @min(self.document_rows, start + @as(usize, self.visible_rows)),
        };
    }
};

const FileScreenLayout = struct {
    document_start_row: u16,
    document_rows: u16,
    chrome_rows: []const FileApprovalChromeRow,
};

const CommandScreenLayout = struct {
    divider_row: ?u16,
    header_row: ?u16,
    question_row: ?u16,
    reason_row: ?u16,
    command_start_row: u16,
    command_rows: u16,
    choice_start_row: u16,
    choice_count: u16,
    footer_divider_row: ?u16,
    hint_row: ?u16,
};

const FileApprovalChromeRow = union(enum) {
    spacer,
    dotted_divider,
    row: approval_ui.FileApprovalScreenRowKind,
};

const compact_file_approval_chrome_rows = [_]FileApprovalChromeRow{
    .dotted_divider,
    .{ .row = .header },
    .{ .row = .question },
    .{ .row = .{ .choice = 0 } },
    .{ .row = .{ .choice = 1 } },
    .{ .row = .{ .choice = 2 } },
    .{ .row = .divider },
    .{ .row = .hint },
};

const spaced_file_approval_chrome_rows = [_]FileApprovalChromeRow{
    .dotted_divider,
    .{ .row = .header },
    .spacer,
    .{ .row = .question },
    .spacer,
    .{ .row = .{ .choice = 0 } },
    .{ .row = .{ .choice = 1 } },
    .{ .row = .{ .choice = 2 } },
    .spacer,
    .{ .row = .divider },
    .{ .row = .hint },
};

const compact_file_approval_chrome_rows_with_reason = [_]FileApprovalChromeRow{
    .dotted_divider,
    .{ .row = .header },
    .{ .row = .question },
    .{ .row = .reason },
    .{ .row = .{ .choice = 0 } },
    .{ .row = .{ .choice = 1 } },
    .{ .row = .{ .choice = 2 } },
    .{ .row = .divider },
    .{ .row = .hint },
};

const spaced_file_approval_chrome_rows_with_reason = [_]FileApprovalChromeRow{
    .dotted_divider,
    .{ .row = .header },
    .spacer,
    .{ .row = .question },
    .{ .row = .reason },
    .spacer,
    .{ .row = .{ .choice = 0 } },
    .{ .row = .{ .choice = 1 } },
    .{ .row = .{ .choice = 2 } },
    .spacer,
    .{ .row = .divider },
    .{ .row = .hint },
};

pub fn needsScreen(
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    layout: Layout,
    queued_rows: usize,
) !bool {
    if (request.file != null) return true;
    const command = approvalCommand(request) orelse return false;
    return !(try surface_frame.commandApprovalFitsInline(
        alloc,
        request.label,
        command,
        layout,
        queued_rows,
    ));
}

pub fn transcriptDocumentPlan(
    approval: approval_prompt.Projection,
    screen_state: *const interaction_state.ApprovalScreenState,
    entries: []const transcript_blocks.TranscriptEntry,
    layout: Layout,
) !TranscriptDocumentPlan {
    if (approval.request.file == null or layout.rows < file_screen_min_rows) return .none;
    const review = try fileReviewSource(approval);
    if (!screen_state.file_document_hydrated and
        screen_state.document_scroll_rows == 0 and
        fileDocumentNeedsProgressiveFirstFrame(entries, review))
    {
        return .{ .progressive = entries.len > 0 };
    }
    return .projected;
}

pub fn paint(
    alloc: Allocator,
    approval: approval_prompt.Projection,
    screen_state: *interaction_state.ApprovalScreenState,
    transcript_document: TranscriptDocument,
    layout: Layout,
    clear_display: bool,
) !Paint {
    const request = approval.request;
    if (request.file == null) {
        return paintCommandApproval(alloc, approval, screen_state, layout, clear_display);
    }
    return paintFileApproval(alloc, approval, screen_state, transcript_document, layout, clear_display);
}

fn paintFileApproval(
    alloc: Allocator,
    approval: approval_prompt.Projection,
    screen_state: *interaction_state.ApprovalScreenState,
    transcript_document: TranscriptDocument,
    layout: Layout,
    clear_display: bool,
) !Paint {
    const request = approval.request;
    const file_request = request.file orelse return error.MissingFileApprovalRequest;
    if (layout.rows == 0 or layout.cols == 0) return error.InvalidApprovalScreenLayout;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("\x1b[?25l\x1b[H");
    if (clear_display or layout.rows < file_screen_min_rows) {
        try out.writer.writeAll("\x1b[2J");
    }

    var file_identity_visible = false;
    var changed_or_notice_visible = false;
    var all_decision_controls_visible = false;
    var document_scrollable = false;
    var needs_full_file_projection = false;
    if (layout.rows < file_screen_min_rows) {
        try paintCompactFileApproval(
            &out.writer,
            alloc,
            approval,
            file_request,
            layout.rows,
            layout.cols,
        );
    } else {
        const screen_layout = fileScreenLayout(layout.rows, request.explanation != null);
        const review = try fileReviewSource(approval);
        const progressive = transcript_document == .progressive;
        const document_result = if (progressive) blk: {
            needs_full_file_projection = true;
            break :blk try writeProgressiveFileDocumentRows(
                &out.writer,
                alloc,
                transcript_document.progressive,
                review,
                file_request,
                approval.choice_index,
                approval,
                screen_state.changed_or_notice_observed,
                screen_layout,
                layout.cols,
            );
        } else blk: {
            const transcript = switch (transcript_document) {
                .projected => |bytes| bytes,
                .none, .progressive => return error.MissingTranscriptProjection,
            };
            const transcript_layout = try TranscriptDocumentLayout.init(
                alloc,
                transcript,
                layout.cols,
            );
            defer transcript_layout.deinit(alloc);

            const document_layout = try fileDocumentLayout(
                alloc,
                transcript_layout.total_rows,
                review,
                screen_layout.chrome_rows.len,
                screen_layout.document_start_row,
                screen_layout.document_rows,
                layout.cols,
            );
            screen_state.clampDocumentScroll(document_layout.maxScrollRows());

            break :blk try writeDocumentRows(
                &out.writer,
                alloc,
                transcript,
                transcript_layout,
                review,
                file_request,
                approval.choice_index,
                approval,
                screen_state.changed_or_notice_observed,
                screen_layout.chrome_rows,
                screen_state.document_scroll_rows,
                document_layout,
            );
        };
        if (progressive) {
            screen_state.markFileDocumentHydrated();
        } else {
            screen_state.clampDocumentScroll(document_result.max_scroll_rows);
        }
        file_identity_visible = document_result.file_identity_visible;
        all_decision_controls_visible = document_result.all_decision_controls_visible;
        changed_or_notice_visible = document_result.changed_or_notice_visible;
        document_scrollable = document_result.max_scroll_rows > 0;
    }

    return .{
        .bytes = try out.toOwnedSlice(),
        .file_identity_visible = file_identity_visible,
        .all_decision_controls_visible = all_decision_controls_visible,
        .changed_or_notice_visible = changed_or_notice_visible,
        .document_scrollable = document_scrollable,
        .needs_full_file_projection = needs_full_file_projection,
    };
}

fn paintCommandApproval(
    alloc: Allocator,
    approval: approval_prompt.Projection,
    screen_state: *interaction_state.ApprovalScreenState,
    layout: Layout,
    clear_display: bool,
) !Paint {
    const request = approval.request;
    const command = approvalCommand(request) orelse return error.MissingCommandApprovalRequest;
    if (layout.rows == 0 or layout.cols == 0) return error.InvalidApprovalScreenLayout;

    var encoded = try approval_ui.projectCommandText(alloc, command);
    defer encoded.deinit(alloc);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("\x1b[?25l\x1b[H");
    if (clear_display) try out.writer.writeAll("\x1b[2J");

    const screen_layout = commandScreenLayout(layout.rows);
    if (screen_layout.divider_row) |row| {
        try writeCommandDivider(&out.writer, row, layout.cols);
    }
    if (screen_layout.header_row) |row| {
        try writeApprovalPanelScreenRow(&out.writer, alloc, approval, layout.cols, row, 0);
    }
    if (screen_layout.question_row) |row| {
        try writeApprovalPanelScreenRow(&out.writer, alloc, approval, layout.cols, row, 1);
    }
    if (screen_layout.reason_row) |row| {
        try writeApprovalPanelScreenRow(&out.writer, alloc, approval, layout.cols, row, 2);
    }

    const max_scroll_rows = try writeCommandRows(
        &out.writer,
        encoded.bytes,
        screen_state.document_scroll_rows,
        screen_layout.command_start_row,
        screen_layout.command_rows,
        layout.cols,
    );
    screen_state.clampDocumentScroll(max_scroll_rows);

    var choice: u16 = 0;
    while (choice < screen_layout.choice_count) : (choice += 1) {
        try writeApprovalPanelScreenRow(
            &out.writer,
            alloc,
            approval,
            layout.cols,
            screen_layout.choice_start_row + choice,
            4 + choice,
        );
    }
    if (screen_layout.footer_divider_row) |row| {
        try writeCommandDivider(&out.writer, row, layout.cols);
    }
    if (screen_layout.hint_row) |row| {
        try writeCommandReviewHint(
            &out.writer,
            row,
            layout.cols,
            approval.can_amend_selected_choice(),
        );
    }

    return .{
        .bytes = try out.toOwnedSlice(),
        .file_identity_visible = false,
        .all_decision_controls_visible = screen_layout.choice_count == 3,
        .changed_or_notice_visible = false,
        .document_scrollable = max_scroll_rows > 0,
        .needs_full_file_projection = false,
    };
}

fn approvalCommand(request: anytype) ?[]const u8 {
    return approval_ui.commandTargetForApproval(request.label, request.command);
}

fn commandScreenLayout(rows: u16) CommandScreenLayout {
    if (rows >= command_screen_spaced_controls_min_rows) {
        const choice_start_row = rows - 5;
        return .{
            .divider_row = 1,
            .header_row = 2,
            .question_row = 3,
            .reason_row = 4,
            .command_start_row = 6,
            .command_rows = choice_start_row - 6,
            .choice_start_row = choice_start_row,
            .choice_count = 3,
            .footer_divider_row = rows - 1,
            .hint_row = rows,
        };
    }

    const choice_count = @min(rows, @as(u16, 3));
    const choice_start_row = rows - choice_count + 1;
    return .{
        .divider_row = null,
        .header_row = null,
        .question_row = null,
        .reason_row = null,
        .command_start_row = 1,
        .command_rows = choice_start_row - 1,
        .choice_start_row = choice_start_row,
        .choice_count = choice_count,
        .footer_divider_row = null,
        .hint_row = null,
    };
}

fn writeCommandDivider(writer: *std.Io.Writer, row: u16, width: u16) !void {
    try writer.print("\x1b[{d};1H", .{row});
    var col: u16 = 0;
    while (col < width) : (col += 1) try writer.writeAll(solid_divider_glyph);
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll("\x1b[K");
}

fn writeApprovalPanelScreenRow(
    writer: *std.Io.Writer,
    alloc: Allocator,
    approval: approval_prompt.Projection,
    width: u16,
    row: u16,
    panel_row: u16,
) !void {
    var composed = try approval_ui.composeApprovalPanelRow(
        alloc,
        approval,
        width,
        panel_row,
        interaction_state.approval_panel_rows_compact,
    );
    defer composed.deinit(alloc);
    try writeComposedRow(writer, row, composed.items);
}

fn writeCommandRows(
    writer: *std.Io.Writer,
    command: []const u8,
    scroll_rows: usize,
    start_row: u16,
    row_count: u16,
    width: u16,
) !usize {
    const content_width = @as(usize, width) -|
        (display_width.visibleWidth("  $ ") + 1);
    if (row_count == 0 or content_width == 0) return 0;

    const max_scroll_rows = commandMaxScrollRows(command, content_width, row_count) orelse
        return error.CommandReviewLineDoesNotFit;
    const clamped_scroll_rows = @min(scroll_rows, max_scroll_rows);
    var segments = approval_ui.CommandSegmentIterator.initContentWidth(
        command,
        content_width,
    );
    var visual_row: usize = 0;
    var painted_rows: u16 = 0;
    while (try segments.next()) |segment| {
        if (visual_row >= clamped_scroll_rows and painted_rows < row_count) {
            try writer.print("\x1b[{d};1H", .{start_row + painted_rows});
            try writer.writeAll(ui_render.tag_style);
            try writer.writeAll(if (visual_row == 0) "  $ " else "    ");
            try writer.writeAll(segment);
            try writer.writeAll(ui_render.reset_style);
            try writer.writeAll("\x1b[K");
            painted_rows += 1;
        }
        visual_row += 1;
    }
    try clearRows(writer, start_row + painted_rows, row_count - painted_rows);
    return max_scroll_rows;
}

fn commandMaxScrollRows(command: []const u8, content_width: usize, row_count: u16) ?usize {
    var segments = approval_ui.CommandSegmentIterator.initContentWidth(
        command,
        content_width,
    );
    var visual_rows: usize = 0;
    while (segments.next() catch return null) |_| {
        visual_rows += 1;
    }
    return visual_rows -| @as(usize, row_count);
}

const command_review_amendment_hints = [_][]const u8{
    "1–3 choose now    ↑↓ options    tab amend    wheel scroll    enter confirm    esc cancel",
    "1–3 choose now    ↑↓ options    wheel scroll    enter confirm    esc cancel",
    "1–3 choose    wheel scroll    enter confirm    esc cancel",
    interaction_state.approval_hint_compact,
    interaction_state.approval_hint_minimal,
};

const command_review_navigation_hints = [_][]const u8{
    "1–3 choose now    ↑↓ or tab options    wheel scroll    enter confirm    esc cancel",
    "1–3 choose now    ↑↓ options    wheel scroll    enter confirm    esc cancel",
    "1–3 choose    wheel scroll    enter confirm    esc cancel",
    interaction_state.approval_hint_compact,
    interaction_state.approval_hint_minimal,
};

fn writeCommandReviewHint(
    writer: *std.Io.Writer,
    row: u16,
    width: u16,
    can_amend_selected_choice: bool,
) !void {
    const variants: []const []const u8 = if (can_amend_selected_choice)
        &command_review_amendment_hints
    else
        &command_review_navigation_hints;
    const hint = display_width.widestFitting(variants, width -| 2);
    var line_buf: [96]u8 = undefined;
    const line = std.mem.print(&line_buf, "  {s}", .{hint}) catch hint;
    const clipped = text_utils.prefixTerminalSafeByWidth(line, width);
    try writer.print("\x1b[{d};1H", .{row});
    try writer.writeAll(ui_render.dim_style);
    try writer.writeAll(clipped);
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll("\x1b[K");
}

pub fn fileApprovalAffirmativeReady(
    shell: anytype,
    approval: approval_prompt.Projection,
    screen_state: *const interaction_state.ApprovalScreenState,
) bool {
    const settled = approval_readiness.settledFileApproval(shell, approval) orelse return false;
    return approval_readiness.screenCommitSupportsAffirmative(settled, screen_state);
}

pub fn documentWheelDelta(direction: input_action.MouseWheel) i32 {
    return switch (direction) {
        .up => document_scroll_wheel_rows,
        .down => -document_scroll_wheel_rows,
    };
}

fn fileScreenLayout(rows: u16, explained: bool) FileScreenLayout {
    std.debug.assert(rows >= file_screen_min_rows);

    const spaced = rows >= file_screen_spaced_controls_min_rows;
    const with_reason: []const FileApprovalChromeRow = if (spaced)
        &spaced_file_approval_chrome_rows_with_reason
    else
        &compact_file_approval_chrome_rows_with_reason;
    const without_reason: []const FileApprovalChromeRow = if (spaced)
        &spaced_file_approval_chrome_rows
    else
        &compact_file_approval_chrome_rows;
    return .{
        .document_start_row = 1,
        .document_rows = rows,
        .chrome_rows = if (explained and with_reason.len <= rows) with_reason else without_reason,
    };
}

fn fileDocumentLayout(
    alloc: Allocator,
    transcript_rows: usize,
    review: FileReviewSource,
    chrome_row_count: usize,
    start_row: u16,
    visible_rows: u16,
    width: u16,
) !FileDocumentLayout {
    const review_rows = try reviewVisualRowCount(alloc, review, width);
    const review_start = transcript_rows +
        transcriptReviewSeparatorRowCount(transcript_rows, review_rows);
    const chrome_start = review_start + review_rows;
    return .{
        .transcript_rows = transcript_rows,
        .review_start = review_start,
        .chrome_start = chrome_start,
        .document_rows = chrome_start + chrome_row_count,
        .start_row = start_row,
        .visible_rows = visible_rows,
        .width = width,
    };
}

fn fileDocumentNeedsProgressiveFirstFrame(
    entries: []const transcript_blocks.TranscriptEntry,
    review: FileReviewSource,
) bool {
    if (entries.len > progressive_transcript_entry_threshold or
        review.rowCount() > progressive_review_row_threshold)
    {
        return true;
    }
    for (entries) |entry| switch (entry) {
        .raw_bytes => |value| {
            if (value.bytes.len > progressive_transcript_byte_threshold) return true;
        },
        .semantic_notice => |value| {
            if (value.topic.len +| value.body.len > progressive_transcript_byte_threshold) {
                return true;
            }
        },
        .user_turn => |value| {
            if (value.turn.text.len > progressive_transcript_byte_threshold) return true;
        },
        .assistant_turn => |value| {
            if (value.segments.text.items.len > progressive_transcript_byte_threshold) return true;
        },
        else => {},
    };
    return false;
}

fn paintCompactFileApproval(
    writer: *std.Io.Writer,
    alloc: Allocator,
    approval: approval_prompt.Projection,
    request: permission_request.FileApprovalRequest,
    rows: u16,
    width: u16,
) !void {
    const choice_rows = @min(@as(u16, 3), rows);
    for (0..choice_rows) |index| {
        _ = try writeFileChromeRow(
            writer,
            alloc,
            request,
            approval.choice_index,
            width,
            @intCast(index + 1),
            .{ .choice = @intCast(index) },
            false,
            false,
            approval,
        );
    }
}

fn writeFileChromeRow(
    writer: *std.Io.Writer,
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    width: u16,
    row: u16,
    kind: approval_ui.FileApprovalScreenRowKind,
    affirmative_visible: bool,
    document_scrollable: bool,
    amendment: approval_prompt.Projection,
) !bool {
    var composed = try approval_ui.composeFileApprovalScreenRow(
        alloc,
        request,
        amendment.request.origin,
        selected_choice,
        width,
        kind,
        affirmative_visible,
        document_scrollable,
        amendment,
    );
    defer composed.text.deinit(alloc);
    try writeComposedRow(writer, row, composed.text.items);
    return composed.complete;
}

const FileReviewSource = union(enum) {
    full: *const diff_mod.FileReview,
    preview: diff_mod.FileChangePreview,

    fn rowCount(self: FileReviewSource) usize {
        return switch (self) {
            .full => |review| review.rowCount(),
            .preview => |value| @max(value.lines.len, 1),
        };
    }

    fn viewport(
        self: FileReviewSource,
        alloc: Allocator,
        start_row: usize,
        max_rows: usize,
    ) Allocator.Error!diff_mod.ReviewViewport {
        return switch (self) {
            .full => |review| review.viewport(alloc, start_row, max_rows),
            .preview => |value| blk: {
                const total_rows = @max(value.lines.len, 1);
                const start = @min(start_row, total_rows);
                const count = @min(max_rows, total_rows - start);
                const lines = try alloc.alloc(diff_mod.ReviewLine, count);
                if (value.lines.len == 0) {
                    if (count == 1) {
                        lines[0] = .{ .op = .notice, .text = "No content changes" };
                    }
                } else {
                    for (value.lines[start..][0..count], lines) |source, *line| {
                        line.* = .{
                            .op = if (source.op == .elision) .notice else source.op,
                            .old_line = source.old_line,
                            .new_line = source.new_line,
                            .text = source.text,
                        };
                    }
                }
                break :blk .{ .lines = lines, .total_rows = total_rows };
            },
        };
    }
};

fn fileReviewSource(approval: approval_prompt.Projection) !FileReviewSource {
    if (approval.currentReview()) |review| return .{ .full = review };
    const file_request = approval.request.file orelse return error.MissingFileApprovalRequest;
    return switch (approval.request.origin) {
        .active_session => return error.MissingFileReview,
        .subagent => .{ .preview = file_request.preview },
    };
}

fn walkReviewRows(
    alloc: Allocator,
    review: FileReviewSource,
    width: u16,
    visitor: anytype,
) !usize {
    return walkReviewRowsRange(alloc, review, 0, review.rowCount(), width, visitor);
}

fn walkReviewRowsRange(
    alloc: Allocator,
    review: FileReviewSource,
    first_logical_row: usize,
    logical_row_count: usize,
    width: u16,
    visitor: anytype,
) !usize {
    var logical_start = @min(first_logical_row, review.rowCount());
    var visual_row: usize = 0;
    const logical_end = @min(review.rowCount(), logical_start +| logical_row_count);
    const context_rows: usize = if (reviewWordStylesSet()) diff_mod.word_pair_context_rows else 0;
    while (logical_start < logical_end) {
        const logical_count = @min(@as(usize, 64), logical_end - logical_start);
        const context_start = logical_start -| context_rows;
        const context_end = @min(review.rowCount(), logical_start + logical_count +| context_rows);
        const viewport = try review.viewport(alloc, context_start, context_end - context_start);
        defer viewport.deinit(alloc);
        const first_index = @min(logical_start - context_start, viewport.lines.len);
        const lines = viewport.lines[first_index..][0..@min(
            logical_count,
            viewport.lines.len - first_index,
        )];
        logical_start += lines.len;

        for (lines, first_index..) |line, context_index| {
            var elision_text: [64]u8 = undefined;
            const text = try reviewLineText(line, &elision_text);
            var encoded = try text_utils.encodeTerminalSafe(
                alloc,
                text,
                std.math.maxInt(usize),
            );
            defer encoded.deinit(alloc);
            if (encoded.truncated) return error.TruncatedReviewLine;
            const word_span = if (context_rows > 0)
                try encodedWordSpan(viewport.lines, context_index)
            else
                null;

            var encoded_offset: usize = 0;
            var first_segment = true;
            while (first_segment or encoded_offset < encoded.bytes.len) {
                const available_width: usize =
                    @as(usize, width) -| reviewPrefixWidth(line, first_segment);
                const segment = if (available_width > 0)
                    text_utils.prefixTerminalSafeByWidth(
                        encoded.bytes[encoded_offset..],
                        available_width,
                    )
                else
                    "";
                if (encoded_offset < encoded.bytes.len and segment.len == 0) {
                    return error.ReviewLineDoesNotFit;
                }
                try visitor.visitRow(
                    line,
                    segment,
                    first_segment,
                    visual_row,
                    segmentWordSpan(word_span, encoded_offset, segment.len),
                );
                visual_row += 1;
                encoded_offset += segment.len;
                first_segment = false;
            }
        }
    }
    return visual_row;
}

fn reviewWordStylesSet() bool {
    return ui_render.diff_added_word_style.len != 0 or
        ui_render.diff_removed_word_style.len != 0;
}

fn reviewWordStyle(op: diff_mod.PreviewOp) []const u8 {
    return switch (op) {
        .addition => ui_render.diff_added_word_style,
        .deletion => ui_render.diff_removed_word_style,
        .notice, .context, .elision => "",
    };
}

fn encodedWordSpan(lines: []const diff_mod.ReviewLine, index: usize) std.Io.Writer.Error!?diff_mod.ChangedSpan {
    if (reviewWordStyle(lines[index].op).len == 0) return null;
    const span = diff_mod.changedSpan(lines, index) orelse return null;
    const text = lines[index].text;
    return .{
        .start = try encodedLen(text[0..span.start]),
        .end = try encodedLen(text[0..span.end]),
    };
}

fn encodedLen(raw: []const u8) std.Io.Writer.Error!usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try counter.writer.print("{f}", .{text_utils.terminalSafe(raw)});
    return @intCast(counter.fullCount());
}

fn segmentWordSpan(
    span: ?diff_mod.ChangedSpan,
    segment_start: usize,
    segment_len: usize,
) ?diff_mod.ChangedSpan {
    const line_span = span orelse return null;
    const start = @max(line_span.start, segment_start);
    const end = @min(line_span.end, segment_start + segment_len);
    if (start >= end) return null;
    return .{ .start = start - segment_start, .end = end - segment_start };
}

fn reviewVisualRowCount(
    alloc: Allocator,
    review: FileReviewSource,
    width: u16,
) !usize {
    const counter = struct {
        fn visitRow(_: @This(), _: diff_mod.ReviewLine, _: []const u8, _: bool, _: usize, _: ?diff_mod.ChangedSpan) !void {}
    }{};
    return walkReviewRows(alloc, review, width, counter);
}

fn reviewVisualRowCountRange(
    alloc: Allocator,
    review: FileReviewSource,
    first_logical_row: usize,
    logical_row_count: usize,
    width: u16,
) !usize {
    const counter = struct {
        fn visitRow(_: @This(), _: diff_mod.ReviewLine, _: []const u8, _: bool, _: usize, _: ?diff_mod.ChangedSpan) !void {}
    }{};
    return walkReviewRowsRange(
        alloc,
        review,
        first_logical_row,
        logical_row_count,
        width,
        counter,
    );
}

const DocumentPaintResult = struct {
    file_identity_visible: bool,
    all_decision_controls_visible: bool,
    changed_or_notice_visible: bool,
    max_scroll_rows: usize,
};

const ChromePaintResult = struct {
    file_identity_visible: bool = false,
    all_decision_controls_visible: bool = false,
    painted_rows: u16 = 0,
};

fn writeProgressiveFileDocumentRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    transcript_present: bool,
    review: FileReviewSource,
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    amendment: approval_prompt.Projection,
    changed_or_notice_observed: bool,
    screen_layout: FileScreenLayout,
    width: u16,
) !DocumentPaintResult {
    const visible_rows: usize = screen_layout.document_rows;
    const chrome_visible_rows = @min(screen_layout.chrome_rows.len, visible_rows);
    const available_review_rows = visible_rows - chrome_visible_rows;
    const review_logical_rows = @min(review.rowCount(), available_review_rows);
    const review_logical_start = review.rowCount() - review_logical_rows;
    const review_visual_rows = try reviewVisualRowCountRange(
        alloc,
        review,
        review_logical_start,
        review_logical_rows,
        width,
    );
    const review_visible_rows = @min(review_visual_rows, available_review_rows);
    const leading_blank_rows = available_review_rows - review_visible_rows;
    const document_scrollable = transcript_present or
        review_logical_start > 0 or
        review_visual_rows > review_visible_rows;

    try clearRows(
        writer,
        screen_layout.document_start_row,
        @intCast(leading_blank_rows),
    );
    const review_result = try writeReviewRowsRange(
        writer,
        alloc,
        review,
        review_logical_start,
        review_logical_rows,
        review_visual_rows - review_visible_rows,
        screen_layout.document_start_row + @as(u16, @intCast(leading_blank_rows)),
        review_visible_rows,
        width,
    );
    const chrome_start_offset = screen_layout.chrome_rows.len - chrome_visible_rows;
    const chrome_result = try writeFileChromeRows(
        writer,
        alloc,
        request,
        selected_choice,
        amendment,
        changed_or_notice_observed,
        screen_layout.chrome_rows,
        chrome_start_offset,
        screen_layout.chrome_rows.len,
        screen_layout.document_start_row +
            @as(u16, @intCast(leading_blank_rows)) +
            review_result.painted_rows,
        width,
        review_result.changed_or_notice_visible,
        document_scrollable,
    );
    return .{
        .file_identity_visible = chrome_result.file_identity_visible,
        .all_decision_controls_visible = chrome_result.all_decision_controls_visible,
        .changed_or_notice_visible = review_result.changed_or_notice_visible,
        .max_scroll_rows = @intFromBool(document_scrollable),
    };
}

fn writeDocumentRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    transcript: []const u8,
    transcript_layout: TranscriptDocumentLayout,
    review: FileReviewSource,
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    amendment: approval_prompt.Projection,
    changed_or_notice_observed: bool,
    chrome_rows: []const FileApprovalChromeRow,
    scroll_rows: usize,
    document_layout: FileDocumentLayout,
) !DocumentPaintResult {
    if (document_layout.visible_rows == 0) {
        return .{
            .file_identity_visible = false,
            .all_decision_controls_visible = false,
            .changed_or_notice_visible = false,
            .max_scroll_rows = 0,
        };
    }

    const window = document_layout.visibleWindow(scroll_rows);
    const max_scroll_rows = document_layout.maxScrollRows();

    var painted_rows: u16 = 0;
    if (window.start < document_layout.transcript_rows) {
        const transcript_end = @min(window.end, document_layout.transcript_rows);
        painted_rows = try writeTranscriptRows(
            writer,
            alloc,
            transcript,
            transcript_layout,
            window.start,
            transcript_end,
            document_layout.start_row,
            document_layout.width,
        );
    }

    var changed_or_notice_visible = false;
    if (window.end > document_layout.transcript_rows and
        window.start < document_layout.review_start)
    {
        const separator_start = window.start -| document_layout.transcript_rows;
        const separator_end = @min(window.end, document_layout.review_start) -
            document_layout.transcript_rows;
        painted_rows += try writeTranscriptReviewSeparatorRows(
            writer,
            separator_start,
            separator_end,
            document_layout.start_row + painted_rows,
            document_layout.width,
        );
    }

    if (window.end > document_layout.review_start and
        window.start < document_layout.chrome_start)
    {
        const review_start = window.start -| document_layout.review_start;
        const review_end = @min(window.end, document_layout.chrome_start) -
            document_layout.review_start;
        const review_result = try writeReviewRows(
            writer,
            alloc,
            review,
            review_start,
            document_layout.start_row + painted_rows,
            review_end - review_start,
            document_layout.width,
        );
        painted_rows += review_result.painted_rows;
        changed_or_notice_visible = review_result.changed_or_notice_visible;
    }

    var chrome_result = ChromePaintResult{};
    if (window.end > document_layout.chrome_start) {
        const chrome_start_offset = window.start -| document_layout.chrome_start;
        const chrome_end_offset = window.end - document_layout.chrome_start;
        chrome_result = try writeFileChromeRows(
            writer,
            alloc,
            request,
            selected_choice,
            amendment,
            changed_or_notice_observed,
            chrome_rows,
            chrome_start_offset,
            chrome_end_offset,
            document_layout.start_row + painted_rows,
            document_layout.width,
            changed_or_notice_visible,
            max_scroll_rows > 0,
        );
        painted_rows += chrome_result.painted_rows;
    }

    try clearRows(
        writer,
        document_layout.start_row + painted_rows,
        document_layout.visible_rows - painted_rows,
    );
    return .{
        .file_identity_visible = chrome_result.file_identity_visible,
        .all_decision_controls_visible = chrome_result.all_decision_controls_visible,
        .changed_or_notice_visible = changed_or_notice_visible,
        .max_scroll_rows = max_scroll_rows,
    };
}

fn transcriptReviewSeparatorRowCount(transcript_rows: usize, review_rows: usize) usize {
    return if (transcript_rows > 0 and review_rows > 0)
        transcript_review_separator_rows
    else
        0;
}

fn writeTranscriptReviewSeparatorRows(
    writer: *std.Io.Writer,
    start_offset: usize,
    end_offset: usize,
    start_row: u16,
    width: u16,
) !u16 {
    var painted_rows: u16 = 0;
    for (start_offset..end_offset) |offset| {
        const row = start_row + painted_rows;
        if (offset == 0)
            try writeComposedRow(writer, row, "")
        else
            try writeDocumentDividerRow(writer, row, width, solid_divider_glyph);
        painted_rows += 1;
    }
    return painted_rows;
}

fn writeFileChromeRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    request: permission_request.FileApprovalRequest,
    selected_choice: u8,
    amendment: approval_prompt.Projection,
    changed_or_notice_observed: bool,
    chrome_rows: []const FileApprovalChromeRow,
    start_offset: usize,
    end_offset: usize,
    start_row: u16,
    width: u16,
    changed_or_notice_visible: bool,
    document_scrollable: bool,
) !ChromePaintResult {
    var result = ChromePaintResult{};
    var choices_visible: u8 = 0;
    var choices_complete = true;
    var affirmative_visible = false;

    for (chrome_rows[start_offset..end_offset]) |chrome_row| {
        const row = start_row + result.painted_rows;
        switch (chrome_row) {
            .spacer => try writeComposedRow(writer, row, ""),
            .dotted_divider => try writeDocumentDividerRow(
                writer,
                row,
                width,
                dotted_divider_glyph,
            ),
            .row => |kind| {
                const complete = try writeFileChromeRow(
                    writer,
                    alloc,
                    request,
                    selected_choice,
                    width,
                    row,
                    kind,
                    affirmative_visible,
                    document_scrollable,
                    amendment,
                );
                switch (kind) {
                    .header => {
                        result.file_identity_visible = complete;
                        affirmative_visible = complete and
                            (changed_or_notice_visible or changed_or_notice_observed);
                    },
                    .choice => {
                        choices_visible += 1;
                        choices_complete = choices_complete and complete;
                    },
                    else => {},
                }
            },
        }
        result.painted_rows += 1;
    }
    result.all_decision_controls_visible = choices_visible == 3 and choices_complete;
    return result;
}

fn writeTranscriptRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    bytes: []const u8,
    transcript_layout: TranscriptDocumentLayout,
    document_start: usize,
    document_end: usize,
    start_row: u16,
    width: u16,
) !u16 {
    if (transcript_layout.checkpoints.len == 0) return 0;
    var painted_rows: u16 = 0;
    var control_cursor = try transcript_painter.TranscriptDocumentControlCursor.init(
        alloc,
        bytes,
        width,
    );
    defer control_cursor.deinit();
    const checkpoint = transcript_layout.checkpoints[
        transcript_layout.checkpointForVisualRow(document_start)
    ];
    var line_start = checkpoint.byte_start;
    var line_visual_start = checkpoint.visual_start;
    while (line_start < bytes.len and line_visual_start < document_end) {
        const relative_newline = std.mem.findScalar(u8, bytes[line_start..], '\n');
        const line_end = if (relative_newline) |offset| line_start + offset else bytes.len;
        const line = bytes[line_start..line_end];
        const line_visual_rows = visualRowsForLine(line, width);
        const line_visual_end = line_visual_start + line_visual_rows;
        const local_start: u16 = @intCast(document_start -| line_visual_start);
        const local_end: u16 = @intCast(
            @min(document_end, line_visual_end) - line_visual_start,
        );
        var local_row = local_start;
        while (local_row < local_end) : (local_row += 1) {
            const raw_start = line_start + skipVisualRowsInLine(line, width, local_row);
            const raw_end = line_start + skipVisualRowsInLine(line, width, local_row + 1);
            const prepared = try control_cursor.prepareAppendBytes(
                alloc,
                raw_start,
                raw_end,
                true,
            );
            defer if (prepared.len > 0) alloc.free(prepared);
            const row_bytes = if (prepared.len > 0) prepared else bytes[raw_start..raw_end];
            try writeComposedRow(writer, start_row + painted_rows, row_bytes);
            painted_rows += 1;
        }
        line_visual_start = line_visual_end;
        if (relative_newline == null) break;
        line_start = line_end + 1;
    }
    return painted_rows;
}

const ReviewRowPainter = struct {
    writer: *std.Io.Writer,
    alloc: Allocator,
    scroll_rows: usize,
    start_row: u16,
    max_rows: usize,
    width: u16,
    painted_rows: u16 = 0,
    changed_or_notice_visible: bool = false,

    fn visitRow(
        self: *ReviewRowPainter,
        line: diff_mod.ReviewLine,
        segment: []const u8,
        first_segment: bool,
        visual_row: usize,
        word_span: ?diff_mod.ChangedSpan,
    ) !void {
        if (visual_row < self.scroll_rows) return;
        if (@as(usize, self.painted_rows) >= self.max_rows) return;

        var line_out: std.Io.Writer.Allocating = .init(self.alloc);
        defer line_out.deinit();
        const writer = &line_out.writer;
        const style = reviewStyle(line.op);
        const fill_row = shared_theme.sgrHasParam(style, "48");
        if (fill_row) {
            try appendFilledReviewPrefix(writer, line, first_segment, style);
        } else {
            try appendReviewPrefix(writer, line, first_segment);
            try writer.writeAll(style);
        }
        const word_style = reviewWordStyle(line.op);
        if (word_span != null and word_style.len != 0) {
            const span = word_span.?;
            try writer.writeAll(segment[0..span.start]);
            try writer.writeAll(word_style);
            try writer.writeAll(segment[span.start..span.end]);
            try writer.writeAll(shared_theme.closingFor(word_style));
            try writer.writeAll(style);
            try writer.writeAll(segment[span.end..]);
        } else {
            try writer.writeAll(segment);
        }
        if (fill_row) {
            const used = reviewPrefixWidth(line, first_segment) +
                display_width.visibleWidth(segment);
            try writeSpaces(writer, @as(usize, self.width) -| used);
        }
        try writeComposedRow(
            self.writer,
            self.start_row + self.painted_rows,
            line_out.written(),
        );
        if (reviewLineQualifies(line.op)) {
            self.changed_or_notice_visible = true;
        }
        self.painted_rows += 1;
    }
};

fn writeReviewRows(
    writer: *std.Io.Writer,
    alloc: Allocator,
    review: FileReviewSource,
    scroll_rows: usize,
    start_row: u16,
    max_rows: usize,
    width: u16,
) !ReviewPaintResult {
    return writeReviewRowsRange(
        writer,
        alloc,
        review,
        0,
        review.rowCount(),
        scroll_rows,
        start_row,
        max_rows,
        width,
    );
}

fn writeReviewRowsRange(
    writer: *std.Io.Writer,
    alloc: Allocator,
    review: FileReviewSource,
    first_logical_row: usize,
    logical_row_count: usize,
    scroll_rows: usize,
    start_row: u16,
    max_rows: usize,
    width: u16,
) !ReviewPaintResult {
    if (max_rows == 0) {
        return .{
            .changed_or_notice_visible = false,
            .painted_rows = 0,
        };
    }

    var painter = ReviewRowPainter{
        .writer = writer,
        .alloc = alloc,
        .scroll_rows = scroll_rows,
        .start_row = start_row,
        .max_rows = max_rows,
        .width = width,
    };
    _ = try walkReviewRowsRange(
        alloc,
        review,
        first_logical_row,
        logical_row_count,
        width,
        &painter,
    );
    return .{
        .changed_or_notice_visible = painter.changed_or_notice_visible,
        .painted_rows = painter.painted_rows,
    };
}

fn writeComposedRow(
    writer: *std.Io.Writer,
    row: u16,
    text: []const u8,
) !void {
    try writer.print("\x1b[{d};1H", .{row});
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll("\x1b[K");
    try writer.writeAll(text);
    try writer.writeAll(ui_render.reset_style);
}

fn writeDocumentDividerRow(
    writer: *std.Io.Writer,
    row: u16,
    width: u16,
    glyph: []const u8,
) !void {
    try writer.print("\x1b[{d};1H", .{row});
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll("\x1b[K");
    try writer.writeAll(ui_render.divider_style);
    for (0..width) |_| try writer.writeAll(glyph);
    try writer.writeAll(ui_render.reset_style);
}

fn clearRows(writer: *std.Io.Writer, start_row: u16, count: u16) !void {
    var offset: u16 = 0;
    while (offset < count) : (offset += 1) {
        try writeComposedRow(writer, start_row + offset, "");
    }
}

fn reviewPrefixWidth(line: diff_mod.ReviewLine, first_segment: bool) usize {
    if (!first_segment) return review_line_number_min_width + 5;
    if (line.op == .notice) return review_line_number_min_width + 4;
    return reviewNumberWidth(line) + 5;
}

fn reviewLineText(
    line: diff_mod.ReviewLine,
    elision_text: *[64]u8,
) std.mem.PrintError![]const u8 {
    if (line.op != .elision) return line.text;
    return try std.mem.print(
        elision_text,
        "{d} unchanged lines ⋯",
        .{line.elision_count},
    );
}

fn reviewNumberWidth(line: diff_mod.ReviewLine) usize {
    const number = line.new_line orelse line.old_line orelse return review_line_number_min_width;
    return @max(review_line_number_min_width, decimalDigits(number));
}

fn decimalDigits(value: u32) usize {
    var remaining = value;
    var digits: usize = 1;
    while (remaining >= 10) : (digits += 1) {
        remaining /= 10;
    }
    return digits;
}

fn appendReviewPrefix(
    writer: *std.Io.Writer,
    line: diff_mod.ReviewLine,
    first_segment: bool,
) !void {
    if (!first_segment) {
        try writeSpaces(writer, review_line_number_min_width + 5);
        return;
    }

    try writeSpaces(writer, 2);
    if (line.op == .notice) {
        try writeSpaces(writer, review_line_number_min_width + 2);
        return;
    }

    try appendReviewNumber(writer, line);
    const marker_style = reviewMarkerStyle(line.op);
    try writer.writeAll(if (marker_style.len != 0) marker_style else reviewStyle(line.op));
    try writer.writeAll(reviewSign(line.op));
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll(" ");
}

fn appendFilledReviewPrefix(
    writer: *std.Io.Writer,
    line: diff_mod.ReviewLine,
    first_segment: bool,
    style: []const u8,
) !void {
    if (!first_segment or line.op == .notice) {
        const width = reviewPrefixWidth(line, first_segment);
        try writeSpaces(writer, width - 2);
        try writer.writeAll(style);
        try writeSpaces(writer, 2);
        return;
    }

    try writeSpaces(writer, 2);
    try appendReviewNumber(writer, line);
    const marker_style = reviewMarkerStyle(line.op);
    try writer.writeAll(style);
    try writer.writeAll(marker_style);
    try writer.writeAll(reviewSign(line.op));
    if (marker_style.len != 0) {
        try writer.writeAll(shared_theme.closingFor(marker_style));
        try writer.writeAll(style);
    }
    try writer.writeAll(" ");
}

fn appendReviewNumber(writer: *std.Io.Writer, line: diff_mod.ReviewLine) !void {
    var number_buf: [16]u8 = undefined;
    const number_text = if (line.new_line orelse line.old_line) |number|
        std.mem.print(&number_buf, "{d}", .{number}) catch ""
    else
        "";
    try writeSpaces(
        writer,
        reviewNumberWidth(line) -| display_width.visibleWidth(number_text),
    );
    const marker_style = reviewMarkerStyle(line.op);
    try writer.writeAll(if (marker_style.len != 0) marker_style else ui_render.statusline_style);
    try writer.writeAll(number_text);
    try writer.writeAll(ui_render.reset_style);
    try writer.writeAll(" ");
}

fn reviewSign(op: diff_mod.PreviewOp) []const u8 {
    return switch (op) {
        .addition => "+",
        .deletion => "-",
        .context => " ",
        .elision => "⋯",
        .notice => unreachable,
    };
}

fn writeSpaces(writer: *std.Io.Writer, count: usize) !void {
    var remaining = count;
    while (remaining > 0) : (remaining -= 1) {
        try writer.writeAll(" ");
    }
}

fn reviewStyle(op: diff_mod.PreviewOp) []const u8 {
    return switch (op) {
        .addition => ui_render.diff_added_style,
        .deletion => ui_render.diff_removed_style,
        .notice, .context, .elision => ui_render.dim_style,
    };
}

fn reviewMarkerStyle(op: diff_mod.PreviewOp) []const u8 {
    return switch (op) {
        .addition => ui_render.diff_added_marker_style,
        .deletion => ui_render.diff_removed_marker_style,
        .notice, .context, .elision => "",
    };
}

fn reviewLineQualifies(op: diff_mod.PreviewOp) bool {
    return switch (op) {
        .addition, .deletion, .notice => true,
        .context, .elision => false,
    };
}

const SavedReviewStyles = struct {
    added: []const u8,
    removed: []const u8,
    added_word: []const u8,
    removed_word: []const u8,
    added_marker: []const u8,
    removed_marker: []const u8,

    fn capture() SavedReviewStyles {
        return .{
            .added = ui_render.diff_added_style,
            .removed = ui_render.diff_removed_style,
            .added_word = ui_render.diff_added_word_style,
            .removed_word = ui_render.diff_removed_word_style,
            .added_marker = ui_render.diff_added_marker_style,
            .removed_marker = ui_render.diff_removed_marker_style,
        };
    }

    fn restore(self: SavedReviewStyles) void {
        ui_render.diff_added_style = self.added;
        ui_render.diff_removed_style = self.removed;
        ui_render.diff_added_word_style = self.added_word;
        ui_render.diff_removed_word_style = self.removed_word;
        ui_render.diff_added_marker_style = self.added_marker;
        ui_render.diff_removed_marker_style = self.removed_marker;
    }
};
