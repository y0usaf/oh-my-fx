const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const types = @import("../../core/shared/types.zig");
const ui_terminal = @import("../terminal/terminal.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const frame_cell_match = @import("frame_cell_match.zig");
const frame_scroll_plan = @import("frame_scroll_plan.zig");
const frame_surface = @import("frame_surface.zig");
const paint_plan = @import("paint_plan.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;

pub const ShadowCommitState = enum {
    committed,
    terminal_partial_write,
    shadow_feed_failed,

    pub fn is_committed(self: ShadowCommitState) bool {
        return self == .committed;
    }
};

pub const FrameSinkWriteResult = union(enum) {
    complete,
    partial: struct {
        accepted_bytes: usize,
        err: anyerror,
    },
};

pub const FrameSink = struct {
    ctx: *anyopaque,
    write_frame: *const fn (ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) FrameSinkWriteResult,
    owe_bytes: ?*const fn (ctx: *anyopaque, bytes: []const u8) bool = null,
};

pub const FrameTerminalTransition = union(enum) {
    none,
    restore_normal_screen: struct {
        mouse_tracking_active: bool,
    },

    fn sequence(self: FrameTerminalTransition) []const u8 {
        return switch (self) {
            .none => "",
            .restore_normal_screen => |restore| ui_terminal.alternateScreenFrameRestoreSequence(
                restore.mouse_tracking_active,
            ),
        };
    }
};

pub const FrameReset = enum {
    none,
    clear,
    ris,
    ris_without_paste_events,

    pub fn fromPlan(reset_terminal: bool, history_reset_uses_ris: bool) FrameReset {
        return fromPlanWithPasteEvents(reset_terminal, history_reset_uses_ris, true);
    }

    pub fn fromPlanWithPasteEvents(
        reset_terminal: bool,
        history_reset_uses_ris: bool,
        paste_events_enabled: bool,
    ) FrameReset {
        if (!reset_terminal) return .none;
        if (!history_reset_uses_ris) return .clear;
        return if (paste_events_enabled) .ris else .ris_without_paste_events;
    }

    fn isRis(self: FrameReset) bool {
        return self == .ris or self == .ris_without_paste_events;
    }
};

pub const FrameCommitInput = struct {
    previous: *vt_emulator.Grid,
    surface: *const frame_surface.FrameSurface,
    repaint_window: paint_plan.FrameRepaintWindow,
    synchronized_update: bool,
    history_reset_uses_ris: bool = false,
    paste_events_enabled: bool = true,
    scroll_plan: frame_scroll_plan.FrameScrollPlan,
    document_append: frame_scroll_plan.FrameDocumentAppend = .{},
    terminal_transition: FrameTerminalTransition = .none,
    prepared_movement: ?*const PreparedTerminalMovement = null,
    sink: FrameSink,
    metrics: *Metrics,
};

pub const TerminalMovementSegment = struct {
    start: usize = 0,
    end: usize = 0,
    scroll_rows: u16 = 0,
    skip: ?WireSkip = null,

    pub fn hasBytes(self: TerminalMovementSegment) bool {
        return self.end > self.start;
    }

    fn absolute(self: TerminalMovementSegment, base: usize) TerminalMovementSegment {
        return .{
            .start = base + self.start,
            .end = base + self.end,
            .scroll_rows = self.scroll_rows,
            .skip = if (self.skip) |gap| gap.absolute(base) else null,
        };
    }
};

pub const WireSkip = struct {
    start: usize,
    end: usize,
    document_end: usize,
    rows: u16,
    resume_bytes: []const u8,

    fn absolute(self: WireSkip, base: usize) WireSkip {
        return .{
            .start = base + self.start,
            .end = base + self.end,
            .document_end = base + self.document_end,
            .rows = self.rows,
            .resume_bytes = self.resume_bytes,
        };
    }
};

fn feedWithSkip(
    grid: *vt_emulator.Grid,
    bytes: []const u8,
    start: usize,
    end: usize,
    skip: ?WireSkip,
    stats: *vt_emulator.FeedStats,
) !void {
    const gap = skip orelse return grid.feedWithStats(bytes[start..end], stats);
    if (gap.start < start or gap.document_end > end) return grid.feedWithStats(bytes[start..end], stats);

    var oracle: ?vt_emulator.Grid = if (builtin.is_test) try grid.duplicate(grid.alloc) else null;
    defer if (oracle) |*copy| copy.deinit();
    var oracle_stats = stats.*;
    if (oracle) |*copy| {
        const counted = vt_emulator.test_fed_bytes;
        defer vt_emulator.test_fed_bytes = counted;
        try copy.feedWithStats(bytes[start..end], &oracle_stats);
    }

    try grid.feedWithStats(bytes[start..gap.start], stats);
    if (canSkipDocumentRows(grid.*)) {
        grid.skipRowAdvances(gap.rows, stats);
        try grid.feedWithStats(gap.resume_bytes, stats);
        try grid.feedWithStats(bytes[gap.end..end], stats);
    } else {
        try grid.feedWithStats(bytes[gap.start..end], stats);
    }

    if (oracle) |copy| {
        if (!grid.sameVisibleState(copy) or !std.meta.eql(stats.*, oracle_stats)) return error.DocumentSkipMismatch;
    }
}

fn canSkipDocumentRows(grid: vt_emulator.Grid) bool {
    return grid.appliesNextByteAtOnce() and grid.cursor_col == 1 and !grid.pending_wrap and
        grid.autowrap and grid.current_style.eql(.{}) and
        grid.scroll_top == 1 and grid.scroll_bottom == grid.rows;
}

pub const TerminalMovementSegments = struct {
    terminal_transition: TerminalMovementSegment = .{},
    document_append: TerminalMovementSegment = .{},
    alignment_scroll: TerminalMovementSegment = .{},
};

pub const FrameScrollAttribution = struct {
    control_prefix_scroll_rows: u16 = 0,
    document_append_scroll_rows: u16 = 0,
    alignment_scroll_rows: u16 = 0,
    movement_gap_scroll_rows: u16 = 0,
    paint_tail_scroll_rows: u16 = 0,

    pub fn movementScrollRows(self: FrameScrollAttribution) u16 {
        return self.document_append_scroll_rows +| self.alignment_scroll_rows;
    }

    pub fn neutralScrollRows(self: FrameScrollAttribution) u16 {
        return self.control_prefix_scroll_rows +|
            self.movement_gap_scroll_rows +|
            self.paint_tail_scroll_rows;
    }

    pub fn totalScrollRows(self: FrameScrollAttribution) u16 {
        return self.movementScrollRows() +| self.neutralScrollRows();
    }
};

pub const PreparedTerminalMovement = struct {
    bytes: []u8,
    post_movement: vt_emulator.Grid,
    document_append_start: usize = 0,
    document_append_end: usize = 0,
    segments: TerminalMovementSegments = .{},
    scroll_rows: frame_scroll_plan.TerminalMovementRows = .{
        .planned_scroll_rows = 0,
        .materialized_scroll_rows = 0,
        .alignment_scroll_rows = 0,
        .expected_scroll_rows = 0,
    },
    terminal_transition: FrameTerminalTransition = .none,
    reset: FrameReset = .none,
    sync_prefix_offset: usize = 0,
    reset_replay: bool = false,
    source_rows: u16,
    source_cols: u16,
    target_rows: u16,
    target_cols: u16,

    pub fn deinit(self: *PreparedTerminalMovement, alloc: Allocator) void {
        if (self.bytes.len > 0) alloc.free(self.bytes);
        self.post_movement.deinit();
        self.* = undefined;
    }

    pub fn hasDocumentAppend(self: PreparedTerminalMovement) bool {
        return self.segments.document_append.hasBytes();
    }

    fn validateForCommit(
        self: *const PreparedTerminalMovement,
        source: *const vt_emulator.Grid,
        target_cols: u16,
        target_rows: u16,
        planned_scroll_rows: u16,
        non_deferable_scroll_rows: u16,
        terminal_transition: FrameTerminalTransition,
        reset: FrameReset,
        reset_replay: bool,
    ) !void {
        const expected_rows = try resolveTerminalMovementRows(
            planned_scroll_rows,
            self.scroll_rows.materialized_scroll_rows,
            non_deferable_scroll_rows,
            reset_replay,
            source.cols,
            source.rows,
            target_cols,
            target_rows,
        );
        if (self.source_rows != source.rows or
            self.source_cols != source.cols or
            self.target_rows != target_rows or
            self.target_cols != target_cols or
            !std.meta.eql(self.scroll_rows, expected_rows) or
            !std.meta.eql(self.terminal_transition, terminal_transition) or
            self.reset != reset or
            self.reset.isRis() != (self.sync_prefix_offset > 0) or
            self.sync_prefix_offset > self.bytes.len or
            (self.hasDocumentAppend() and self.sync_prefix_offset > self.document_append_start) or
            self.reset_replay != reset_replay or
            self.segments.terminal_transition.scroll_rows != 0 or
            self.segments.document_append.scroll_rows != self.scroll_rows.materialized_scroll_rows or
            self.segments.alignment_scroll.scroll_rows != self.scroll_rows.alignment_scroll_rows)
        {
            return error.InvalidFrameScrollPlan;
        }
    }

    fn validateCompleteWrite(
        self: *const PreparedTerminalMovement,
        accepted_bytes: usize,
        frame_bytes: usize,
        scroll_attribution: FrameScrollAttribution,
    ) !void {
        if (accepted_bytes != frame_bytes) return;
        if (scroll_attribution.neutralScrollRows() != 0 or
            scroll_attribution.document_append_scroll_rows != self.scroll_rows.materialized_scroll_rows or
            scroll_attribution.alignment_scroll_rows != self.scroll_rows.alignment_scroll_rows or
            scroll_attribution.totalScrollRows() != self.scroll_rows.emittedScrollRows())
        {
            return error.InvalidFrameScrollPlan;
        }
    }

    fn documentAppendWireRange(self: *const PreparedTerminalMovement, prefix_len: usize) DocumentAppendWireRange {
        if (!self.hasDocumentAppend()) return .{};
        return .{
            .start = prefix_len + self.document_append_start,
            .end = prefix_len + self.document_append_end,
        };
    }
};

pub const FrameCommitResult = struct {
    bytes_written: usize,
    changed_cells: usize,
    full_repaint: bool,
    terminal_scroll_rows_committed: u16 = 0,
    scroll_commit_receipt: ?frame_scroll_plan.FrameScrollCommit = null,
    scroll_attribution: FrameScrollAttribution = .{},
    document_append_committed: bool = false,
    committed_cursor_row: u16,
    committed_cursor_col: u16,
    committed_cursor_visible: bool = true,
    shadow_state: ShadowCommitState,
    next_invalidation: paint_plan.FrameInvalidationSet,

    pub fn state(self: FrameCommitResult) ShadowCommitState {
        return self.shadow_state;
    }

    pub fn is_committed(self: FrameCommitResult) bool {
        return self.state().is_committed();
    }

    pub fn terminal_scroll_rows_applied(self: FrameCommitResult) u16 {
        return self.terminal_scroll_rows_committed;
    }

    pub fn document_append_applied(self: FrameCommitResult) bool {
        return self.document_append_committed;
    }

    pub fn committed_cursor(self: FrameCommitResult) ?paint_plan.FrameCursorTarget {
        if (!self.is_committed()) return null;
        return .{
            .row = self.committed_cursor_row,
            .col = self.committed_cursor_col,
            .visible = self.committed_cursor_visible,
        };
    }

    pub fn retry_invalidation(self: FrameCommitResult) ?paint_plan.FrameInvalidationRange {
        if (self.is_committed()) return null;
        std.debug.assert(self.next_invalidation.len <= 1);
        if (self.next_invalidation.isEmpty()) return null;
        return self.next_invalidation.ranges()[0];
    }

    pub fn scrollCommit(
        self: FrameCommitResult,
        scroll_plan: frame_scroll_plan.FrameScrollPlan,
    ) frame_scroll_plan.FrameScrollCommit {
        if (self.scroll_commit_receipt) |receipt| {
            std.debug.assert(receipt.matchesPlan(scroll_plan));
            return receipt;
        }
        std.debug.assert(builtin.is_test);
        return scroll_plan.commit(self.terminal_scroll_rows_committed);
    }
};

const CleanupState = enum {
    none,
    complete,
    owed,
    failed,
};

const DocumentAppendWireRange = struct {
    start: usize = 0,
    end: usize = 0,

    fn isEmpty(self: DocumentAppendWireRange) bool {
        return self.end == 0;
    }

    fn committed(self: DocumentAppendWireRange, accepted_bytes: usize) bool {
        return !self.isEmpty() and accepted_bytes >= self.end;
    }

    fn interrupted(self: DocumentAppendWireRange, accepted_bytes: usize) bool {
        return !self.isEmpty() and accepted_bytes > self.start and !self.committed(accepted_bytes);
    }
};

const AcceptedFrameWrite = struct {
    accepted_bytes: usize,
    applied_scroll_rows: u16,
    scroll_attribution: FrameScrollAttribution,
    document_append_committed: bool,
    document_append_interrupted: bool,
};

const DocumentAppendMovement = struct {
    segment: TerminalMovementSegment = .{},
};

const FrameMovementSegments = struct {
    movement_start: usize = 0,
    movement_end: usize = 0,
    document_append: TerminalMovementSegment = .{},
    alignment_scroll: TerminalMovementSegment = .{},

    fn none() FrameMovementSegments {
        return .{};
    }

    fn fromPreparedMovement(prefix_len: usize, movement: PreparedTerminalMovement) FrameMovementSegments {
        return .{
            .movement_start = if (movement.sync_prefix_offset == 0) prefix_len else 0,
            .movement_end = prefix_len + movement.bytes.len,
            .document_append = movement.segments.document_append.absolute(prefix_len),
            .alignment_scroll = movement.segments.alignment_scroll.absolute(prefix_len),
        };
    }
};

const ScrollAttributionBucket = enum {
    control_prefix,
    document_append,
    alignment_scroll,
    movement_gap,
    paint_tail,
};

const ShadowTestFault = enum {
    none,
    normal_clone_feed,
    normal_clone_invalid,
    repair_resize,
    repair_canonical_feed,
};

var shadow_test_fault: if (builtin.is_test) ShadowTestFault else void = if (builtin.is_test) .none else {};

pub fn flushFrame(input: FrameCommitInput) !FrameCommitResult {
    try input.surface.plan.validate();
    try input.surface.validate();

    const alloc = input.surface.alloc;
    var target = try input.surface.copyToTargetGrid(alloc);
    defer target.deinit();
    try input.scroll_plan.validate(target.rows);
    try input.repaint_window.validate(input.surface.plan);

    const repaint_window = input.repaint_window;
    const terminal_scroll_rows = input.scroll_plan.terminal_scroll_rows;
    if (input.document_append.reset_replay and !input.surface.plan.reset_terminal) {
        return error.InvalidFrameScrollPlan;
    }
    const reset = FrameReset.fromPlanWithPasteEvents(
        input.surface.plan.reset_terminal,
        input.history_reset_uses_ris,
        input.paste_events_enabled,
    );
    var local_movement: ?PreparedTerminalMovement = null;
    defer if (local_movement) |*movement| movement.deinit(alloc);
    const movement = if (input.prepared_movement) |prepared|
        prepared
    else blk: {
        local_movement = try prepareTerminalMovementForFrame(
            alloc,
            input.previous,
            input.document_append,
            terminal_scroll_rows,
            input.scroll_plan.preserved_release_rows,
            target.cols,
            target.rows,
            0,
            input.terminal_transition,
            reset,
        );
        break :blk &local_movement.?;
    };
    try movement.validateForCommit(
        input.previous,
        target.cols,
        target.rows,
        terminal_scroll_rows,
        input.scroll_plan.preserved_release_rows,
        input.terminal_transition,
        reset,
        input.document_append.reset_replay,
    );
    const terminal_scroll_bytes = movement.bytes;
    if (terminal_scroll_rows > 0 or movement.hasDocumentAppend()) {
        debug_trace.logf(
            "frame_commit",
            "terminal_movement planned_rows={d} materialized_rows={d} alignment_rows={d} append_bytes={d} append_wire_bytes={d}",
            .{
                terminal_scroll_rows,
                movement.scroll_rows.materialized_scroll_rows,
                movement.scroll_rows.alignment_scroll_rows,
                input.document_append.bytes.len,
                movement.document_append_end -| movement.document_append_start,
            },
        );
    }

    const dimensions_changed = input.previous.rows != target.rows or input.previous.cols != target.cols;
    const previous_for_diff = movement.post_movement;
    const changed_cells = countChangedCells(previous_for_diff, target, repaint_window);
    const full_repaint = input.surface.plan.reset_terminal or dimensions_changed or terminal_scroll_rows > 0 or invalidationRequiresFullRepaint(input.surface.plan.invalidation);
    if (terminal_scroll_bytes.len == 0 and
        terminal_scroll_rows == 0 and
        !full_repaint and
        changed_cells == 0 and
        cursorMatches(previous_for_diff, target) and
        themeForeground() == input.previous.default_foreground)
    {
        debug_trace.logf(
            "frame_commit",
            "skipped_noop bytes=0 changed_cells=0 band={d}..{d} cursor={d},{d}",
            .{ firstRepaintRow(repaint_window), lastRepaintRow(repaint_window), target.cursor_row, target.cursor_col },
        );
        return committed_result(
            0,
            0,
            false,
            input.scroll_plan.commit(0),
            .{},
            false,
            &target,
        );
    }

    var wire_frame: std.Io.Writer.Allocating = .init(alloc);
    defer wire_frame.deinit();
    const prefix_len = try composeWireFrame(
        &wire_frame,
        input,
        &previous_for_diff,
        &target,
        repaint_window,
        full_repaint,
        movement,
    );
    const wire_frame_bytes = wire_frame.written();
    const document_append_range = movement.documentAppendWireRange(prefix_len);
    const frame_movement_segments = FrameMovementSegments.fromPreparedMovement(prefix_len, movement.*);
    const complete_scroll_attribution = try validateFrameScrollAttribution(
        alloc,
        input.previous,
        target.cols,
        target.rows,
        wire_frame_bytes,
        frame_movement_segments,
        movement.scroll_rows,
    );

    const sink_result = input.sink.write_frame(input.sink.ctx, input.metrics, wire_frame_bytes);
    const character_rest = switch (sink_result) {
        .complete => wire_frame_bytes[0..0],
        .partial => |partial| cutCharacterRest(wire_frame_bytes, partial.accepted_bytes),
    };
    const terminal_result: FrameSinkWriteResult = switch (sink_result) {
        .complete => .complete,
        .partial => |partial| .{ .partial = .{
            .accepted_bytes = partial.accepted_bytes + character_rest.len,
            .err = partial.err,
        } },
    };
    const accepted_write = try acceptedFrameWrite(
        alloc,
        input.previous,
        target.cols,
        target.rows,
        wire_frame_bytes,
        terminal_result,
        document_append_range,
        frame_movement_segments,
        complete_scroll_attribution,
    );
    try movement.validateCompleteWrite(
        accepted_write.accepted_bytes,
        wire_frame_bytes.len,
        accepted_write.scroll_attribution,
    );
    const scroll_commit = input.scroll_plan.commitWithExpectedRows(
        accepted_write.applied_scroll_rows,
        movement.scroll_rows.expected_scroll_rows,
    );
    switch (sink_result) {
        .complete => {},
        .partial => |partial| {
            debug_trace.logf(
                "frame_commit",
                "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} err={s}",
                .{ wire_frame_bytes.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.none), @errorName(partial.err) },
            );
            return recoverPartialFrame(
                input,
                changed_cells,
                full_repaint,
                wire_frame_bytes,
                partial.accepted_bytes,
                partial.err,
                character_rest,
                accepted_write,
                scroll_commit,
            );
        },
    }

    var fed_shadow = cloneAuthoritativeShadow(alloc, input.previous, target.cols, target.rows) catch |err| {
        return shadowFeedFailedWithRepair(input, changed_cells, full_repaint, accepted_write.accepted_bytes, scroll_commit, accepted_write.scroll_attribution, accepted_write.document_append_committed, err);
    };
    var fed_shadow_initialized = true;
    defer if (fed_shadow_initialized) fed_shadow.deinit();
    if (consumeShadowTestFault(.normal_clone_feed)) {
        return shadowFeedFailedWithRepair(
            input,
            changed_cells,
            full_repaint,
            accepted_write.accepted_bytes,
            scroll_commit,
            accepted_write.scroll_attribution,
            accepted_write.document_append_committed,
            error.TestShadowFeedFailure,
        );
    }
    var shadow_stats: vt_emulator.FeedStats = .{};
    feedWithSkip(&fed_shadow, wire_frame_bytes, 0, wire_frame_bytes.len, frame_movement_segments.document_append.skip, &shadow_stats) catch |err| {
        return shadowFeedFailedWithRepair(input, changed_cells, full_repaint, accepted_write.accepted_bytes, scroll_commit, accepted_write.scroll_attribution, accepted_write.document_append_committed, err);
    };
    if (consumeShadowTestFault(.normal_clone_invalid)) fed_shadow.defer_sync_updates = true;

    if (!authoritativeShadowHasSteadyState(
        fed_shadow,
        previous_for_diff.autowrap,
        target.cursor_visible,
    )) {
        return shadowFeedFailedWithRepair(
            input,
            changed_cells,
            full_repaint,
            accepted_write.accepted_bytes,
            scroll_commit,
            accepted_write.scroll_attribution,
            accepted_write.document_append_committed,
            error.InvalidAuthoritativeShadowState,
        );
    }

    if (!targetMatches(fed_shadow, target, repaint_window)) {
        return shadowFeedFailedWithRepair(
            input,
            changed_cells,
            full_repaint,
            accepted_write.accepted_bytes,
            scroll_commit,
            accepted_write.scroll_attribution,
            accepted_write.document_append_committed,
            error.ShadowCrossCheckFailed,
        );
    }

    input.previous.deinit();
    input.previous.* = fed_shadow;
    fed_shadow_initialized = false;

    debug_trace.logf(
        "frame_commit",
        "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s}",
        .{ wire_frame_bytes.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.none) },
    );

    return committed_result(
        accepted_write.accepted_bytes,
        changed_cells,
        full_repaint,
        scroll_commit,
        accepted_write.scroll_attribution,
        accepted_write.document_append_committed,
        &target,
    );
}

fn committed_result(
    bytes_written: usize,
    changed_cells: usize,
    full_repaint: bool,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    scroll_attribution: FrameScrollAttribution,
    document_append_committed: bool,
    target: *const vt_emulator.Grid,
) FrameCommitResult {
    return .{
        .bytes_written = bytes_written,
        .changed_cells = changed_cells,
        .full_repaint = full_repaint,
        .terminal_scroll_rows_committed = scroll_commit.physical_terminal_scroll_rows,
        .scroll_commit_receipt = scroll_commit,
        .scroll_attribution = scroll_attribution,
        .document_append_committed = document_append_committed,
        .committed_cursor_row = target.cursor_row,
        .committed_cursor_col = target.cursor_col,
        .committed_cursor_visible = target.cursor_visible,
        .shadow_state = .committed,
        .next_invalidation = paint_plan.FrameInvalidationSet.empty(),
    };
}

fn composeWireFrame(
    wire_frame: *std.Io.Writer.Allocating,
    input: FrameCommitInput,
    previous_for_diff: *const vt_emulator.Grid,
    target: *const vt_emulator.Grid,
    repaint_window: paint_plan.FrameRepaintWindow,
    full_repaint: bool,
    movement: *const PreparedTerminalMovement,
) !usize {
    try wire_frame.writer.writeAll(movement.bytes[0..movement.sync_prefix_offset]);
    const prefix_start = wire_frame.written().len;
    if (input.synchronized_update) try wire_frame.writer.writeAll("\x1b[?2026h");
    try wire_frame.writer.writeAll("\x1b[?25l");
    const prefix_len = wire_frame.written().len - prefix_start;
    try wire_frame.writer.writeAll(movement.bytes[movement.sync_prefix_offset..]);

    if (!repaint_window.isEmpty()) {
        if (full_repaint) {
            var clear_baseline = try cloneAuthoritativeShadow(
                input.surface.alloc,
                previous_for_diff,
                target.cols,
                target.rows,
            );
            defer clear_baseline.deinit();

            for (repaint_window.ranges()) |range| {
                const clear_start = wire_frame.written().len;
                try writeBandClears(&wire_frame.writer, range.top, range.bottom);
                const clear_bytes = wire_frame.written()[clear_start..];
                try clear_baseline.feed(clear_bytes);
                try vt_emulator.Grid.diffBand(clear_baseline, target.*, range.top, range.bottom, &wire_frame.writer);
            }
        } else {
            for (repaint_window.ranges()) |range| {
                try vt_emulator.Grid.diffBand(previous_for_diff.*, target.*, range.top, range.bottom, &wire_frame.writer);
            }
        }
    }

    const terminal_foreground = if (movement.reset.isRis()) null else input.previous.default_foreground;
    try writeThemeForeground(&wire_frame.writer, themeForeground(), terminal_foreground);
    try writeCursorPosition(&wire_frame.writer, target.*);
    if (input.synchronized_update) try wire_frame.writer.writeAll("\x1b[?2026l");
    if (target.cursor_visible) try wire_frame.writer.writeAll("\x1b[?25h");
    return prefix_len;
}

fn themeForeground() ?u24 {
    if (!vt_emulator.colors_enabled) return null;
    const rgb = shared_theme.current().foreground orelse return null;
    return (@as(u24, rgb.r) << 16) | (@as(u24, rgb.g) << 8) | rgb.b;
}

fn writeThemeForeground(writer: *std.Io.Writer, wanted: ?u24, terminal_has: ?u24) std.Io.Writer.Error!void {
    if (wanted == terminal_has) return;
    const color = wanted orelse return writer.writeAll(ui_terminal.foreground_reset_sequence);
    try ui_terminal.writeForeground(writer, .{ .r = @truncate(color >> 16), .g = @truncate(color >> 8), .b = @truncate(color) });
}

fn recoverPartialFrame(
    input: FrameCommitInput,
    changed_cells: usize,
    full_repaint: bool,
    wire_frame: []const u8,
    sink_accepted: usize,
    sink_err: anyerror,
    character_rest: []const u8,
    accepted_write: AcceptedFrameWrite,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
) !FrameCommitResult {
    var cleanup_buf: CutCleanupBuffer = undefined;
    const cleanup = cutCleanupWith(&cleanup_buf, character_rest, input.synchronized_update, input.previous.autowrap);
    const nothing_to_clean = sink_accepted == 0 and sink_err == error.WouldBlock;
    const cleanup_result: FrameSinkWriteResult = if (nothing_to_clean)
        .complete
    else
        input.sink.write_frame(input.sink.ctx, input.metrics, cleanup);
    const cleanup_accepted = if (nothing_to_clean) 0 else acceptedBytesForSinkResult(cleanup, cleanup_result) catch {
        debug_trace.logf(
            "frame_commit",
            "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s}",
            .{ wire_frame.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.failed) },
        );
        return error.TerminalSyncRecoveryFailed;
    };
    switch (cleanup_result) {
        .complete => {},
        .partial => |partial| owed: {
            if (partial.err == error.WouldBlock) {
                if (input.sink.owe_bytes) |owe| {
                    if (owe(input.sink.ctx, cleanup[cleanup_accepted..])) break :owed;
                }
            }
            debug_trace.logf(
                "frame_commit",
                "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} cleanup={s} cleanup_accepted={d} err={s}",
                .{ wire_frame.len, accepted_write.accepted_bytes, accepted_write.applied_scroll_rows, @tagName(CleanupState.failed), cleanup_accepted, @errorName(partial.err) },
            );
            if (partial.err == error.TerminalHungUp) {
                debug_trace.logf(
                    "frame_commit",
                    "frame dropped: the terminal hung up during its write accepted_bytes={d} bytes={d}",
                    .{ accepted_write.accepted_bytes, wire_frame.len },
                );
                return error.TerminalHungUp;
            }
            return error.TerminalSyncRecoveryFailed;
        },
    }
    if (input.surface.plan.reset_terminal) {
        debug_trace.logf(
            "frame_commit",
            "wire_frame bytes={d} accepted_bytes={d} reset_cut=true",
            .{ wire_frame.len, accepted_write.accepted_bytes },
        );
        return error.TerminalRedrawCut;
    }
    try repairAcceptedScroll(
        input.surface.alloc,
        input.previous,
        input.surface.plan.layout.cols,
        input.surface.plan.layout.rows,
        scroll_commit.physical_terminal_scroll_rows,
    );
    debug_trace.logf(
        "frame_commit",
        "wire_frame bytes={d} accepted_bytes={d} applied_scroll_rows={d} append_interrupted={s} cleanup={s}",
        .{
            wire_frame.len,
            accepted_write.accepted_bytes,
            accepted_write.applied_scroll_rows,
            if (accepted_write.document_append_interrupted) "true" else "false",
            @tagName(if (nothing_to_clean) CleanupState.none else if (cleanup_accepted == cleanup.len) CleanupState.complete else CleanupState.owed),
        },
    );
    return retry_result(
        .terminal_partial_write,
        input.surface.plan,
        scroll_commit,
        input.repaint_window,
        .partial_write,
        changed_cells,
        full_repaint,
        sink_accepted + cleanup_accepted,
        accepted_write.scroll_attribution,
        accepted_write.document_append_committed,
    );
}

fn retry_result(
    state: ShadowCommitState,
    plan: paint_plan.PaintPlan,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    repaint_window: paint_plan.FrameRepaintWindow,
    reason: paint_plan.FrameInvalidationReason,
    changed_cells: usize,
    full_repaint: bool,
    bytes_written: usize,
    scroll_attribution: FrameScrollAttribution,
    document_append_applied: bool,
) FrameCommitResult {
    std.debug.assert(!state.is_committed());
    var next_invalidation = repaint_window.retryInvalidations(reason);
    if (next_invalidation.isEmpty()) {
        const band = paint_plan.paintedContentBand(plan);
        std.debug.assert(!band.isEmpty());
        next_invalidation.replaceWith(.{
            .reason = reason,
            .top = band.top,
            .bottom = band.bottom,
        });
    }
    std.debug.assert(next_invalidation.len == 1);
    return .{
        .bytes_written = bytes_written,
        .changed_cells = changed_cells,
        .full_repaint = full_repaint,
        .terminal_scroll_rows_committed = scroll_commit.physical_terminal_scroll_rows,
        .scroll_commit_receipt = scroll_commit,
        .scroll_attribution = scroll_attribution,
        .document_append_committed = document_append_applied,
        .committed_cursor_row = 0,
        .committed_cursor_col = 0,
        .shadow_state = state,
        .next_invalidation = next_invalidation,
    };
}

const max_character_rest_bytes = 3;
const max_recovery_bytes = 32;

comptime {
    for ([_]bool{ true, false }) |sync| for ([_]bool{ true, false }) |autowrap| {
        if (recoveryBytes(sync, autowrap).len > max_recovery_bytes) @compileError("raise max_recovery_bytes");
    };
}

fn cutCharacterRest(wire: []const u8, accepted: usize) []const u8 {
    if (accepted == 0 or accepted >= wire.len) return wire[0..0];
    var start = accepted;
    while (start > 0 and accepted - start < max_character_rest_bytes and wire[start - 1] & 0xc0 == 0x80) start -= 1;
    if (start == 0) return wire[0..0];
    const length = std.unicode.utf8ByteSequenceLength(wire[start - 1]) catch return wire[0..0];
    const end = @min(start - 1 + length, wire.len);
    var rest_end = accepted;
    while (rest_end < end and wire[rest_end] & 0xc0 == 0x80) rest_end += 1;
    return wire[accepted..rest_end];
}

pub const CutCleanupBuffer = [max_character_rest_bytes + max_recovery_bytes]u8;

pub fn cutCleanup(buf: *CutCleanupBuffer, wire: []const u8, accepted: usize, synchronized_update: bool, expected_autowrap: bool) []const u8 {
    return cutCleanupWith(buf, cutCharacterRest(wire, accepted), synchronized_update, expected_autowrap);
}

fn cutCleanupWith(buf: *CutCleanupBuffer, character_rest: []const u8, synchronized_update: bool, expected_autowrap: bool) []const u8 {
    const recovery = recoveryBytes(synchronized_update, expected_autowrap);
    @memcpy(buf[0..character_rest.len], character_rest);
    @memcpy(buf[character_rest.len..][0..recovery.len], recovery);
    return buf[0 .. character_rest.len + recovery.len];
}

fn recoveryBytes(synchronized_update: bool, expected_autowrap: bool) []const u8 {
    if (synchronized_update) {
        return if (expected_autowrap)
            "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?2026l\x1b[?25h"
        else
            "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?2026l\x1b[?7l\x1b[?25h";
    }
    return if (expected_autowrap)
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?25h"
    else
        "\x18\x1b]8;;\x1b\\\x1b[0m\x1b[?7l\x1b[?25h";
}

fn acceptedBytesForSinkResult(bytes: []const u8, result: FrameSinkWriteResult) !usize {
    return switch (result) {
        .complete => bytes.len,
        .partial => |partial| if (partial.accepted_bytes <= bytes.len)
            partial.accepted_bytes
        else
            error.InvalidFrameSinkProgress,
    };
}

fn acceptedFrameWrite(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    sink_result: FrameSinkWriteResult,
    document_append_range: DocumentAppendWireRange,
    frame_movement_segments: FrameMovementSegments,
    complete_scroll_attribution: ?FrameScrollAttribution,
) !AcceptedFrameWrite {
    const accepted_bytes = try acceptedBytesForSinkResult(wire_frame, sink_result);
    const scroll_attribution = if (complete_scroll_attribution != null and accepted_bytes == wire_frame.len)
        complete_scroll_attribution.?
    else
        try attributeAcceptedTerminalScrollRows(
            alloc,
            authoritative,
            target_cols,
            target_rows,
            wire_frame,
            accepted_bytes,
            frame_movement_segments,
        );
    return .{
        .accepted_bytes = accepted_bytes,
        .applied_scroll_rows = scroll_attribution.totalScrollRows(),
        .scroll_attribution = scroll_attribution,
        .document_append_committed = document_append_range.committed(accepted_bytes),
        .document_append_interrupted = document_append_range.interrupted(accepted_bytes),
    };
}

fn validateFrameScrollAttribution(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    frame_movement_segments: FrameMovementSegments,
    movement_rows: frame_scroll_plan.TerminalMovementRows,
) !FrameScrollAttribution {
    const attribution = try attributeAcceptedTerminalScrollRows(
        alloc,
        authoritative,
        target_cols,
        target_rows,
        wire_frame,
        wire_frame.len,
        frame_movement_segments,
    );
    if (attribution.neutralScrollRows() != 0 or
        attribution.document_append_scroll_rows != movement_rows.materialized_scroll_rows or
        attribution.alignment_scroll_rows != movement_rows.alignment_scroll_rows or
        attribution.totalScrollRows() != movement_rows.emittedScrollRows())
    {
        return error.InvalidFrameScrollPlan;
    }
    return attribution;
}

fn attributeAcceptedTerminalScrollRows(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    wire_frame: []const u8,
    accepted_bytes: usize,
    frame_movement_segments: FrameMovementSegments,
) !FrameScrollAttribution {
    const accepted_len = @min(accepted_bytes, wire_frame.len);
    if (accepted_len == 0) return .{};
    var simulated = try cloneAuthoritativeShadow(alloc, authoritative, target_cols, target_rows);
    defer simulated.deinit();
    var attribution: FrameScrollAttribution = .{};
    var cursor: usize = 0;

    const document_append = frame_movement_segments.document_append;
    if (document_append.hasBytes()) {
        const segment_start = @min(document_append.start, accepted_len);
        try feedNeutralAttributionRange(
            &simulated,
            wire_frame,
            cursor,
            segment_start,
            frame_movement_segments,
            &attribution,
        );
        cursor = segment_start;
        const segment_end = @min(document_append.end, accepted_len);
        try feedAttributionRangeSkipping(
            &simulated,
            wire_frame,
            cursor,
            segment_end,
            .document_append,
            document_append.skip,
            &attribution,
        );
        cursor = segment_end;
    }

    const alignment_scroll = frame_movement_segments.alignment_scroll;
    if (alignment_scroll.hasBytes()) {
        const segment_start = @min(alignment_scroll.start, accepted_len);
        try feedNeutralAttributionRange(
            &simulated,
            wire_frame,
            cursor,
            segment_start,
            frame_movement_segments,
            &attribution,
        );
        cursor = segment_start;
        const segment_end = @min(alignment_scroll.end, accepted_len);
        try feedAttributionRange(
            &simulated,
            wire_frame,
            cursor,
            segment_end,
            .alignment_scroll,
            &attribution,
        );
        cursor = segment_end;
    }

    try feedNeutralAttributionRange(
        &simulated,
        wire_frame,
        cursor,
        accepted_len,
        frame_movement_segments,
        &attribution,
    );
    return attribution;
}

fn feedNeutralAttributionRange(
    simulated: *vt_emulator.Grid,
    wire_frame: []const u8,
    start: usize,
    end: usize,
    frame_movement_segments: FrameMovementSegments,
    attribution: *FrameScrollAttribution,
) !void {
    var cursor = start;
    if (cursor < @min(end, frame_movement_segments.movement_start)) {
        const control_end = @min(end, frame_movement_segments.movement_start);
        try feedAttributionRange(simulated, wire_frame, cursor, control_end, .control_prefix, attribution);
        cursor = control_end;
    }
    if (cursor < @min(end, frame_movement_segments.movement_end)) {
        const movement_gap_end = @min(end, frame_movement_segments.movement_end);
        try feedAttributionRange(simulated, wire_frame, cursor, movement_gap_end, .movement_gap, attribution);
        cursor = movement_gap_end;
    }
    if (cursor < end) {
        try feedAttributionRange(simulated, wire_frame, cursor, end, .paint_tail, attribution);
    }
}

fn feedAttributionRange(
    simulated: *vt_emulator.Grid,
    wire_frame: []const u8,
    start: usize,
    end: usize,
    bucket: ScrollAttributionBucket,
    attribution: *FrameScrollAttribution,
) !void {
    return feedAttributionRangeSkipping(simulated, wire_frame, start, end, bucket, null, attribution);
}

fn feedAttributionRangeSkipping(
    simulated: *vt_emulator.Grid,
    wire_frame: []const u8,
    start: usize,
    end: usize,
    bucket: ScrollAttributionBucket,
    skip: ?WireSkip,
    attribution: *FrameScrollAttribution,
) !void {
    if (end <= start) return;
    var stats: vt_emulator.FeedStats = .{};
    try feedWithSkip(simulated, wire_frame, start, end, skip, &stats);
    switch (bucket) {
        .control_prefix => attribution.control_prefix_scroll_rows +|= stats.scroll_rows,
        .document_append => attribution.document_append_scroll_rows +|= stats.scroll_rows,
        .alignment_scroll => attribution.alignment_scroll_rows +|= stats.scroll_rows,
        .movement_gap => attribution.movement_gap_scroll_rows +|= stats.scroll_rows,
        .paint_tail => attribution.paint_tail_scroll_rows +|= stats.scroll_rows,
    }
}

fn authoritativeShadowHasSteadyState(
    shadow: vt_emulator.Grid,
    expected_autowrap: bool,
    expected_cursor_visible: bool,
) bool {
    return !shadow.defer_sync_updates and
        shadow.atControlSequenceBoundary() and
        shadow.autowrap == expected_autowrap and
        shadow.cursor_visible == expected_cursor_visible and
        shadow.current_style.eql(.{});
}

fn cloneAuthoritativeShadow(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
) !vt_emulator.Grid {
    var next = try authoritative.clone(alloc);
    errdefer next.deinit();
    try next.copySavedNormalScreenFrom(authoritative.*);
    try next.resize(target_cols, target_rows);
    next.defer_sync_updates = false;
    next.autowrap = authoritative.autowrap;
    next.cursor_row = @min(@max(authoritative.cursor_row, 1), target_rows);
    next.cursor_col = @min(@max(authoritative.cursor_col, 1), target_cols);
    next.cursor_visible = authoritative.cursor_visible;
    next.pending_wrap = authoritative.pending_wrap;
    try next.copyPresentationStateFrom(authoritative.*);
    return next;
}

fn feedCanonicalScroll(shadow: *vt_emulator.Grid, target_rows: u16, accepted_scroll_rows: u16) !void {
    var scroll: std.Io.Writer.Allocating = .init(shadow.alloc);
    defer scroll.deinit();
    try writeTerminalScroll(&scroll.writer, accepted_scroll_rows, target_rows);
    try shadow.feed(scroll.written());
}

fn repairAcceptedScroll(
    alloc: Allocator,
    authoritative: *vt_emulator.Grid,
    target_cols: u16,
    target_rows: u16,
    accepted_scroll_rows: u16,
) !void {
    if (accepted_scroll_rows == 0) return;
    if (consumeShadowTestFault(.repair_resize)) return error.ShadowScrollRepairFailed;

    var repaired = cloneAuthoritativeShadow(alloc, authoritative, target_cols, target_rows) catch
        return error.ShadowScrollRepairFailed;
    errdefer repaired.deinit();
    repaired.cursor_visible = true;
    repaired.sync_active = false;
    if (consumeShadowTestFault(.repair_canonical_feed)) return error.ShadowScrollRepairFailed;
    feedCanonicalScroll(&repaired, target_rows, accepted_scroll_rows) catch
        return error.ShadowScrollRepairFailed;
    if (!authoritativeShadowHasSteadyState(repaired, authoritative.autowrap, true)) {
        return error.ShadowScrollRepairFailed;
    }

    authoritative.deinit();
    authoritative.* = repaired;
}

fn shadowFeedFailedWithRepair(
    input: FrameCommitInput,
    changed_cells: usize,
    full_repaint: bool,
    bytes_written: usize,
    scroll_commit: frame_scroll_plan.FrameScrollCommit,
    scroll_attribution: FrameScrollAttribution,
    document_append_committed: bool,
    err: anyerror,
) !FrameCommitResult {
    debug_trace.logf(
        "frame_commit",
        "shadow_feed_failed bytes={d} changed_cells={d} full_repaint={s} err={s}",
        .{ bytes_written, changed_cells, if (full_repaint) "true" else "false", @errorName(err) },
    );
    try repairAcceptedScroll(
        input.surface.alloc,
        input.previous,
        input.surface.plan.layout.cols,
        input.surface.plan.layout.rows,
        scroll_commit.physical_terminal_scroll_rows,
    );
    return retry_result(
        .shadow_feed_failed,
        input.surface.plan,
        scroll_commit,
        input.repaint_window,
        .shadow_feed_failure,
        changed_cells,
        full_repaint,
        bytes_written,
        scroll_attribution,
        document_append_committed,
    );
}

fn consumeShadowTestFault(fault: ShadowTestFault) bool {
    if (!builtin.is_test) return false;
    if (shadow_test_fault != fault) return false;
    shadow_test_fault = .none;
    return true;
}

fn invalidationRequiresFullRepaint(set: paint_plan.FrameInvalidationSet) bool {
    for (set.ranges()) |range| {
        switch (range.reason) {
            .reserved_gap_clear, .owned_band_change => {},
            .resize,
            .viewport_reanchor,
            .terminal_scroll,
            .external_clear,
            .toggle_command_output,
            .partial_write,
            .shadow_feed_failure,
            .diagnostic_wipe,
            => return true,
        }
    }
    return false;
}

fn writeBandClears(out: *std.Io.Writer, top: u16, bottom: u16) !void {
    try out.writeAll("\x1b[0m");
    var row = top;
    while (row <= bottom) : (row += 1) {
        try out.print("\x1b[{d};1H\x1b[2K", .{row});
    }
}

fn writeTerminalScroll(out: *std.Io.Writer, scroll_rows: u16, bottom_row: u16) !void {
    if (scroll_rows == 0 or bottom_row == 0) return;
    try out.print("\x1b[{d};1H", .{bottom_row});
    var row: u16 = 0;
    while (row < scroll_rows) : (row += 1) {
        try out.writeByte('\n');
    }
}

fn writeDocumentAppendClear(
    out: *std.Io.Writer,
    start_row: u16,
    start_col: u16,
    target_cols: u16,
    target_rows: u16,
) !void {
    try out.writeAll("\x1b[0m");
    if (start_col < target_cols) {
        try out.writeAll("\x1b[0J");
        return;
    }
    if (start_row == target_rows) return;
    try out.print(
        "\x1b[{d};1H\x1b[0J\x1b[{d};{d}H",
        .{ start_row + 1, start_row, start_col },
    );
}

pub fn prepareTerminalMovement(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    planned_scroll_rows: u16,
    target_cols: u16,
    target_rows: u16,
) !PreparedTerminalMovement {
    return prepareTerminalMovementForFrame(
        alloc,
        authoritative,
        document_append,
        planned_scroll_rows,
        planned_scroll_rows,
        target_cols,
        target_rows,
        0,
        .none,
        if (document_append.reset_replay) .clear else .none,
    );
}

pub fn prepareTerminalMovementForFrame(
    alloc: Allocator,
    authoritative: *const vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    planned_scroll_rows: u16,
    non_deferable_scroll_rows: u16,
    target_cols: u16,
    target_rows: u16,
    alignment_clear_start_row: u16,
    terminal_transition: FrameTerminalTransition,
    reset: FrameReset,
) !PreparedTerminalMovement {
    if (document_append.reset_replay and (planned_scroll_rows != 0 or reset == .none)) {
        return error.InvalidFrameScrollPlan;
    }
    var post_movement = try cloneAuthoritativeShadow(alloc, authoritative, target_cols, target_rows);
    errdefer post_movement.deinit();

    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();

    const transition_segment = try appendTerminalTransition(
        &bytes,
        &post_movement,
        terminal_transition,
    );
    const sync_prefix_offset = try appendFrameReset(&bytes, &post_movement, reset);

    const document_movement = try appendDocumentMovement(
        &bytes,
        &post_movement,
        document_append,
        target_cols,
        target_rows,
    );

    const movement_rows = try resolveTerminalMovementRows(
        planned_scroll_rows,
        document_movement.segment.scroll_rows,
        non_deferable_scroll_rows,
        document_append.reset_replay,
        authoritative.cols,
        authoritative.rows,
        target_cols,
        target_rows,
    );
    const requested_alignment_rows =
        planned_scroll_rows -| document_movement.segment.scroll_rows;
    const deferred_alignment_rows =
        requested_alignment_rows -| movement_rows.alignment_scroll_rows;
    if (deferred_alignment_rows > 0) {
        debug_trace.logf(
            "frame_commit",
            "alignment_scroll_deferred rows={d} source={d}x{d} target={d}x{d}",
            .{
                deferred_alignment_rows,
                authoritative.cols,
                authoritative.rows,
                target_cols,
                target_rows,
            },
        );
    }
    const alignment_segment = try appendAlignmentScroll(
        &bytes,
        &post_movement,
        movement_rows.alignment_scroll_rows,
        target_rows,
        if (document_movement.segment.hasBytes()) 0 else alignment_clear_start_row,
    );

    return .{
        .bytes = try bytes.toOwnedSlice(),
        .post_movement = post_movement,
        .document_append_start = document_movement.segment.start,
        .document_append_end = document_movement.segment.end,
        .segments = .{
            .terminal_transition = transition_segment,
            .document_append = document_movement.segment,
            .alignment_scroll = alignment_segment,
        },
        .scroll_rows = movement_rows,
        .terminal_transition = terminal_transition,
        .reset = reset,
        .sync_prefix_offset = sync_prefix_offset,
        .reset_replay = document_append.reset_replay,
        .source_rows = authoritative.rows,
        .source_cols = authoritative.cols,
        .target_rows = target_rows,
        .target_cols = target_cols,
    };
}

fn appendFrameReset(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    reset: FrameReset,
) !usize {
    if (reset == .none) return 0;
    const start = bytes.written().len;
    var sync_prefix_offset: usize = 0;
    if (reset.isRis()) {
        try bytes.writer.writeAll("\x1bc");
        try bytes.writer.writeAll(ui_terminal.interactiveModeEnableSequenceWithPasteEvents(
            null,
            reset == .ris,
        ));
        sync_prefix_offset = bytes.written().len;
    }
    try bytes.writer.writeAll("\x1b[0m\x1b[2J\x1b[3J\x1b[H");
    const segment = try feedMovementSegment(bytes, post_movement, start, null);
    if (segment.scroll_rows != 0) return error.InvalidFrameScrollPlan;
    return sync_prefix_offset;
}

fn appendTerminalTransition(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    transition: FrameTerminalTransition,
) !TerminalMovementSegment {
    const transition_start = bytes.written().len;
    try bytes.writer.writeAll(transition.sequence());
    const transition_segment = try feedMovementSegment(bytes, post_movement, transition_start, null);
    if (transition_segment.scroll_rows != 0) return error.InvalidFrameScrollPlan;
    return transition_segment;
}

fn resolveTerminalMovementRows(
    planned_scroll_rows: u16,
    materialized_scroll_rows: u16,
    non_deferable_scroll_rows: u16,
    reset_replay: bool,
    source_cols: u16,
    source_rows: u16,
    target_cols: u16,
    target_rows: u16,
) !frame_scroll_plan.TerminalMovementRows {
    if (non_deferable_scroll_rows > planned_scroll_rows) {
        return error.InvalidFrameScrollPlan;
    }
    var rows = try frame_scroll_plan.TerminalMovementRows.resolve(
        planned_scroll_rows,
        materialized_scroll_rows,
        reset_replay,
    );
    if (!reset_replay and
        (source_cols != target_cols or source_rows != target_rows))
    {
        rows.alignment_scroll_rows =
            non_deferable_scroll_rows -| materialized_scroll_rows;
    }
    return rows;
}

fn appendDocumentMovement(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    document_append: frame_scroll_plan.FrameDocumentAppend,
    target_cols: u16,
    target_rows: u16,
) !DocumentAppendMovement {
    if (document_append.isEmpty()) return .{};
    for (document_append.bytes, 0..) |byte, index| {
        if (byte == '\n' and (index == 0 or document_append.bytes[index - 1] != '\r'))
            return error.InvalidFrameScrollPlan;
    }

    const append_start = bytes.written().len;
    const start_col = try document_append.validatedStartCol(target_cols, target_rows);
    if (document_append.start_pending_wrap and
        (start_col != target_cols or document_append.clear != .remainder or document_append.reset_replay))
    {
        return error.InvalidFrameScrollPlan;
    }
    try bytes.writer.print(
        "\x1b[{d};{d}H",
        .{ document_append.start_row, start_col },
    );
    switch (document_append.clear) {
        .remainder => {
            try writeDocumentAppendClear(
                &bytes.writer,
                document_append.start_row,
                start_col,
                target_cols,
                target_rows,
            );
        },
        .rows => {
            const clear_bottom = (try document_append.validatedClearBottom(target_rows)).?;
            try writeBandClears(&bytes.writer, document_append.start_row, clear_bottom);
            try bytes.writer.print(
                "\x1b[{d};{d}H",
                .{ document_append.start_row, start_col },
            );
        },
    }
    const autowrap_was_enabled = post_movement.autowrap;
    if (!autowrap_was_enabled) try bytes.writer.writeAll("\x1b[?7h");
    if (document_append.start_pending_wrap) {
        try post_movement.writePendingWrapRestore(document_append.start_row, &bytes.writer);
    }
    const document_start = bytes.written().len;
    var wire_skip_len = if (document_append.skip) |skip| skip.len else 0;
    if (vt_emulator.colors_enabled) {
        try bytes.writer.writeAll(document_append.bytes);
    } else {
        const split = @min(wire_skip_len, document_append.bytes.len);
        try vt_emulator.writeWithoutColors(&bytes.writer, document_append.bytes[0..split]);
        wire_skip_len = bytes.written().len - document_start;
        try vt_emulator.writeWithoutColors(&bytes.writer, document_append.bytes[split..]);
    }
    const document_end = bytes.written().len;
    if (!autowrap_was_enabled) try bytes.writer.writeAll("\x1b[?7l");

    const append_segment = try feedMovementSegment(
        bytes,
        post_movement,
        append_start,
        documentWireSkip(document_append, document_start, wire_skip_len, document_end, start_col, target_cols, target_rows),
    );
    return .{
        .segment = append_segment,
    };
}

fn documentWireSkip(
    document_append: frame_scroll_plan.FrameDocumentAppend,
    document_start: usize,
    wire_skip_len: usize,
    document_end: usize,
    start_col: u16,
    target_cols: u16,
    target_rows: u16,
) ?WireSkip {
    const skip = document_append.skip orelse return null;
    if (!document_append.reset_replay or document_append.start_pending_wrap or start_col != 1 or
        skip.cols != target_cols or skip.rows_after < target_rows or skip.len > document_append.bytes.len)
    {
        return null;
    }
    return .{
        .start = document_start,
        .end = document_start + wire_skip_len,
        .document_end = document_end,
        .rows = skip.rows,
        .resume_bytes = skip.resume_bytes,
    };
}

fn appendAlignmentScroll(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    alignment_scroll_rows: u16,
    target_rows: u16,
    clear_start_row: u16,
) !TerminalMovementSegment {
    const alignment_start = bytes.written().len;
    if (alignment_scroll_rows > 0 and clear_start_row > 0) {
        if (clear_start_row > target_rows) return error.InvalidFrameScrollPlan;
        try writeBandClears(&bytes.writer, clear_start_row, target_rows);
    }
    try writeTerminalScroll(&bytes.writer, alignment_scroll_rows, target_rows);
    const alignment_segment = try feedMovementSegment(bytes, post_movement, alignment_start, null);
    if (!alignment_segment.hasBytes()) return alignment_segment;

    try validateAlignmentScrollRows(alignment_segment.scroll_rows, alignment_scroll_rows);
    return alignment_segment;
}

fn feedMovementSegment(
    bytes: *std.Io.Writer.Allocating,
    post_movement: *vt_emulator.Grid,
    start: usize,
    skip: ?WireSkip,
) !TerminalMovementSegment {
    const end = bytes.written().len;
    if (end == start) return .{
        .start = start,
        .end = end,
        .scroll_rows = 0,
    };
    var stats: vt_emulator.FeedStats = .{};
    try feedWithSkip(post_movement, bytes.written(), start, end, skip, &stats);
    return .{
        .start = start,
        .end = end,
        .scroll_rows = stats.scroll_rows,
        .skip = skip,
    };
}

fn validateAlignmentScrollRows(
    applied_scroll_rows: u16,
    requested_scroll_rows: u16,
) !void {
    if (applied_scroll_rows != requested_scroll_rows) {
        return error.InvalidFrameScrollPlan;
    }
}

fn writeCursorPosition(out: *std.Io.Writer, target: vt_emulator.Grid) !void {
    var buf: [32]u8 = undefined;
    const seq = try ui_terminal.moveCursorSequence(&buf, target.cursor_row, target.cursor_col);
    try out.writeAll(seq);
}

fn firstRepaintRow(repaint_window: paint_plan.FrameRepaintWindow) u16 {
    if (repaint_window.isEmpty()) return 0;
    return repaint_window.ranges()[0].top;
}

fn lastRepaintRow(repaint_window: paint_plan.FrameRepaintWindow) u16 {
    if (repaint_window.isEmpty()) return 0;
    return repaint_window.ranges()[repaint_window.ranges().len - 1].bottom;
}

fn countChangedCells(prev: vt_emulator.Grid, target: vt_emulator.Grid, repaint_window: paint_plan.FrameRepaintWindow) usize {
    if (repaint_window.isEmpty()) return 0;
    var changed: usize = 0;
    for (repaint_window.ranges()) |range| {
        var row = range.top;
        while (row <= range.bottom) : (row += 1) {
            var col: u16 = 1;
            while (col <= target.cols) : (col += 1) {
                const p = prev.cellAt(row, col) orelse continue;
                const n = target.cellAt(row, col) orelse continue;
                if (!frame_cell_match.gridCellsEqual(prev, p, target, n)) changed += 1;
            }
        }
    }
    return changed;
}

fn targetMatches(prev: vt_emulator.Grid, target: vt_emulator.Grid, repaint_window: paint_plan.FrameRepaintWindow) bool {
    if (prev.rows != target.rows or prev.cols != target.cols) return false;
    if (!cursorMatches(prev, target)) return false;
    if (repaint_window.isEmpty()) return true;
    for (repaint_window.ranges()) |range| {
        var row = range.top;
        while (row <= range.bottom) : (row += 1) {
            var col: u16 = 1;
            while (col <= target.cols) : (col += 1) {
                const p = prev.cellAt(row, col) orelse return false;
                const n = target.cellAt(row, col) orelse return false;
                if (!frame_cell_match.gridCellsEqual(prev, p, target, n)) return false;
            }
        }
    }
    return true;
}

fn cursorMatches(prev: vt_emulator.Grid, target: vt_emulator.Grid) bool {
    return prev.cursor_row == target.cursor_row and
        prev.cursor_col == target.cursor_col and
        prev.cursor_visible == target.cursor_visible;
}

const TestSink = struct {
    bytes: std.ArrayList(u8) = .empty,
    fail: bool = false,
    fail_after_prefix: ?usize = null,
    fail_after_scroll_rows: ?u16 = null,
    fail_on_call: ?usize = null,
    hung_up: bool = false,
    invalid_progress: bool = false,
    write_calls: usize = 0,
    cut_err: anyerror = error.TestFrameWriteFailure,
    second_accept: ?usize = null,
    second_err: anyerror = error.WouldBlock,
    keeps_owed: bool = false,
    owed: std.ArrayList(u8) = .empty,

    fn deinit(self: *TestSink, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.owed.deinit(alloc);
    }

    fn frameSink(self: *TestSink) FrameSink {
        return .{ .ctx = self, .write_frame = writeFrame, .owe_bytes = if (self.keeps_owed) oweBytes else null };
    }

    fn oweBytes(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.owed.clearRetainingCapacity();
        self.owed.appendSlice(std.testing.allocator, bytes) catch return false;
        return true;
    }

    fn writeFrame(ctx: *anyopaque, _: *Metrics, bytes: []const u8) FrameSinkWriteResult {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.write_calls += 1;
        if (self.hung_up) {
            return .{ .partial = .{ .accepted_bytes = 0, .err = error.TerminalHungUp } };
        }
        if (self.write_calls == 2) if (self.second_accept) |taken| {
            const accepted = @min(taken, bytes.len);
            self.bytes.appendSlice(std.testing.allocator, bytes[0..accepted]) catch |err| {
                return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
            };
            return .{ .partial = .{ .accepted_bytes = accepted, .err = self.second_err } };
        };
        if (self.fail_on_call == self.write_calls) {
            return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestFrameWriteFailure } };
        }
        if (self.write_calls == 1 and self.invalid_progress) {
            return .{ .partial = .{ .accepted_bytes = bytes.len + 1, .err = error.TestFrameWriteFailure } };
        }
        if (self.write_calls == 1) {
            if (self.fail_after_scroll_rows) |rows| {
                const start = std.mem.find(u8, bytes, "\x1b[4;1H") orelse 0;
                const accepted = @min(start + "\x1b[4;1H".len + rows, bytes.len);
                self.bytes.appendSlice(std.testing.allocator, bytes[0..accepted]) catch |err| {
                    return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
                };
                return .{ .partial = .{ .accepted_bytes = accepted, .err = error.TestFrameWriteFailure } };
            }
            if (self.fail_after_prefix) |prefix| {
                const accepted = @min(prefix, bytes.len);
                self.bytes.appendSlice(std.testing.allocator, bytes[0..accepted]) catch |err| {
                    return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
                };
                return .{ .partial = .{ .accepted_bytes = accepted, .err = self.cut_err } };
            }
            if (self.fail) return .{ .partial = .{ .accepted_bytes = 0, .err = error.TestFrameWriteFailure } };
        }
        self.bytes.appendSlice(std.testing.allocator, bytes) catch |err| {
            return .{ .partial = .{ .accepted_bytes = 0, .err = err } };
        };
        return .complete;
    }
};

const TestResetReplay = struct {
    bytes: []u8,
    resume_bytes: []u8,
    skip: frame_scroll_plan.DocumentSkip,

    fn init(alloc: Allocator, skipped_rows: u16, open_background: bool, extra_rows: u16) !TestResetReplay {
        var document: std.Io.Writer.Allocating = .init(alloc);
        defer document.deinit();
        var row: u16 = 0;
        while (row < skipped_rows) : (row += 1) {
            if (open_background and row + 1 == skipped_rows) try document.writer.writeAll("\x1b[48;5;236m");
            try document.writer.print("s{d}\r\n", .{row});
        }
        const skip_len = document.written().len;
        try document.writer.writeAll("gray\r\n\x1b[48;5;24mwraps past the edge\r\n\x1b[0mplain\r\n");
        row = 0;
        while (row < extra_rows) : (row += 1) try document.writer.writeAll("\x1b[41mred\r\n\x1b[0m");
        try document.writer.writeAll("tail");

        var presentation = try vt_emulator.Grid.init(alloc, 8, 1);
        defer presentation.deinit();
        var skipped_stats: vt_emulator.FeedStats = .{};
        try presentation.feedWithStats(document.written()[0..skip_len], &skipped_stats);
        var resume_bytes: std.Io.Writer.Allocating = .init(alloc);
        defer resume_bytes.deinit();
        try presentation.writePresentationResume(&resume_bytes.writer);
        var after_stats: vt_emulator.FeedStats = .{};
        try presentation.feedWithStats(document.written()[skip_len..], &after_stats);
        if (skipped_stats.scroll_rows != skipped_rows or after_stats.scroll_rows < 4) return error.TestUnexpectedResult;

        const owned_resume = try resume_bytes.toOwnedSlice();
        errdefer alloc.free(owned_resume);
        return .{
            .bytes = try document.toOwnedSlice(),
            .resume_bytes = owned_resume,
            .skip = .{
                .len = skip_len,
                .rows = skipped_rows,
                .rows_after = after_stats.scroll_rows,
                .cols = 8,
                .resume_bytes = owned_resume,
            },
        };
    }

    fn deinit(self: TestResetReplay, alloc: Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.resume_bytes);
    }

    fn append(self: TestResetReplay, start_row: u16, with_skip: bool) frame_scroll_plan.FrameDocumentAppend {
        return .{
            .bytes = self.bytes,
            .start_row = start_row,
            .start_col = 1,
            .reset_replay = true,
            .skip = if (with_skip) self.skip else null,
        };
    }
};
