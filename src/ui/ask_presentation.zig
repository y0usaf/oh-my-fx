const std = @import("std");
const assistant_presentation = @import("../core/agent/assistant_presentation.zig");
const diff_mod = @import("../core/output/diff.zig");
const types = @import("../core/shared/types.zig");
const io_mod = @import("../core/shared/io.zig");
const render_engine = @import("render_engine.zig");
const render_request = @import("render_request.zig");
const shared_theme = @import("../core/shared/theme.zig");
const themes = @import("../core/themes/themes.zig");
const shell_runtime = @import("shell_runtime.zig");
const shimmer_runtime = @import("transcript/shimmer_runtime.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const transcript_painter = @import("transcript/painter.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tooling_presentation = @import("../core/tooling/tool_presentation.zig");
const ui_render = @import("render.zig");
const ui_terminal = @import("terminal/terminal.zig");
const terminal_hangup = @import("../core/shared/terminal_hangup.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

const restore_terminal_sequence = "\x1b[0m\x1b]8;;\x1b\\\x1b[?25h\x1b[?7h\n";
const prepare_terminal_sequence = "\x1b[0m\x1b]8;;\x1b\\\x1b[?7l";
const thinking_activity_label = "• Thinking";
const outside_prompt_terminal_sequence = "\x1b[?7h";

pub const CommandRows = struct {
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    sessions: tooling_presentation.LiveSessions,
};

pub const Runtime = struct {
    alloc: Allocator,
    shell: TranscriptRuntime,
    metrics: Metrics = .{},
    no_color: bool,
    thinking: bool = true,
    terminal_prepared: bool = false,
    finished: bool = false,
    freed: bool = false,
    restarted_below_prompt: bool = false,
    pending_error: ?anyerror = null,
    theme_notice: ThemeNotice = .{},
    command_rows: ?CommandRows = null,
    mutex: std.Io.Mutex = .init,

    pub fn init(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
    ) !Runtime {
        const raw_layout = try ui_terminal.queryLayout(std.posix.STDOUT_FILENO, 0);
        const layout = zeroFooterLayout(raw_layout);
        var terminal = shell_runtime.TerminalState{};
        var theme_notice: ThemeNotice = .{};
        const cursor = probeTerminal(&terminal, layout, no_color, .startup, &theme_notice);
        var runtime = try initConfigured(
            alloc,
            header,
            no_color,
            std.Io.File.stdout(),
            layout,
            cursor,
            shell_runtime.detectSyncUpdatesEnabled(alloc),
        );
        runtime.theme_notice = theme_notice;
        return runtime;
    }

    pub fn themeNotice(self: *const Runtime) ?[]const u8 {
        return self.theme_notice.text();
    }

    pub fn initConfiguredForTest(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
    ) !Runtime {
        return initConfigured(alloc, header, no_color, stdout_file, layout, cursor, sync_updates_enabled);
    }

    fn initConfigured(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
    ) !Runtime {
        var self = try initBare(alloc, no_color, stdout_file, layout, cursor, sync_updates_enabled);
        errdefer self.deinit();
        self.thinking = true;

        const banner = try ui_render.askHeaderMessage(alloc, header);
        defer alloc.free(banner);
        try self.shell.writeTranscriptClassified(
            alloc,
            &self.metrics,
            banner,
            true,
            .welcome,
        );
        try self.render();
        return self;
    }

    fn initBare(
        alloc: Allocator,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
    ) !Runtime {
        var self = Runtime{
            .alloc = alloc,
            .shell = .{
                .stdout_file = stdout_file,
                .sync_updates_enabled = sync_updates_enabled,
                .history_reset_uses_ris = shell_runtime.detectHistoryResetUsesRis(alloc),
                .layout = layout,
                .notebook = .{ .transcript_release = .{ .policy = .append_only } },
            },
            .no_color = no_color,
            .thinking = false,
        };
        errdefer self.deinit();

        try self.shell.initBacking(alloc);
        try self.shell.enableShadowVt(alloc);
        self.shell.setCommandOutputRenderPolicy(.{
            .code_highlight_theme = if (ui_render.is_light) .light else .dark,
        });
        const start = shell_runtime.normalizeStartCursor(layout, cursor);
        self.shell.shadow_vt.?.cursor_row = start.row;
        self.shell.shadow_vt.?.cursor_col = start.col;
        self.shell.cursor_row = start.row;
        self.shell.cursor_col = start.col;

        self.terminal_prepared = true;
        try self.writeTerminalBytes(prepare_terminal_sequence);
        try self.shell.initViewport(&self.metrics, start.row);
        return self;
    }

    pub fn deinit(self: *Runtime) void {
        if (!self.finished) {
            if (self.thinking and self.pending_error == null) {
                self.thinking = false;
                self.render() catch {};
            }
            self.restoreTerminal() catch {};
        }
        self.shell.deinit(self.alloc);
        self.finished = true;
        self.freed = true;
    }

    pub fn semanticSink(self: *Runtime) @import("../core/agent/agent_runtime.zig").SemanticPresentationSink {
        return .{
            .ctx = self,
            .table = pushTable,
            .code_block = pushCodeBlock,
            .thematic_rule = pushThematicRule,
            .assistant_tail = pushAssistantTail,
        };
    }

    pub fn setThinking(self: *Runtime, active: bool) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (self.finished) return;
        if (self.thinking == active) return;
        self.thinking = active;
        self.render() catch |err| return self.failWith(err);
    }

    fn pushAssistantTail(raw: *anyopaque, alloc: std.mem.Allocator, events: []assistant_presentation.Event) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        const id = self.shell.stageAssistantTail(alloc, events);
        self.shell.applyStagedAssistantTail(self.alloc, id);
        self.render() catch |err| self.rememberFailure(err);
    }

    pub fn pushText(self: *Runtime, text: []const u8) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (text.len > 0) self.thinking = false;
        _ = self.shell.streamAssistantChunk(self.alloc, &self.metrics, text) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn pushToolLifecycle(self: *Runtime, event: types.ToolLifecycleEvent) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.thinking = false;
        _ = self.shell.applyToolLifecycle(self.alloc, event) catch |err| {
            if (err != error.UnknownToolLifecycleIdentity or !self.restarted_below_prompt) return self.failWith(err);
            debug_trace.logf("ask", "tool event for a call that started above the prompt has no row here", .{});
            return;
        };
        if (self.command_rows) |rows| switch (event) {
            .authoritative_started => |started| self.shell.nameStartedCommand(self.alloc, rows.registry, rows.workspace_root, rows.sessions, started),
            else => {},
        };
        self.render() catch |err| return self.failWith(err);
        switch (event) {
            .turn_finished => self.shell.finishLifecycleBatch(self.alloc) catch |err| return self.failWith(err),
            else => {},
        }
    }

    pub fn pushDiffBlock(self: *Runtime, payload: diff_mod.DiffEntryPayload) !void {
        defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.thinking = false;
        _ = self.shell.appendRawTranscriptEntryClassified(
            self.alloc,
            payload.preview,
            .diff_block,
        ) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn pushNotice(self: *Runtime, notice: types.SemanticNotice) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (notice.visibility != .full_only) self.thinking = false;
        _ = self.shell.appendSemanticNotice(self.alloc, notice) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn finish(self: *Runtime) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (self.finished) return;
        if (self.thinking) {
            self.thinking = false;
            try self.render();
        } else {
            try self.renderPending();
        }
        try self.restoreTerminal();
        self.finished = true;
    }

    fn pushTable(raw: *anyopaque, table: assistant_presentation.TablePayload) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.thinking = false;
        _ = self.shell.appendAssistantTableOwned(self.alloc, table) catch |err| return self.failWith(err);
        self.render() catch |err| {
            self.rememberFailure(err);
        };
    }

    fn pushCodeBlock(raw: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.thinking = false;
        _ = self.shell.appendAssistantCodeBlockOwned(self.alloc, block) catch |err| return self.failWith(err);
        self.render() catch |err| {
            self.rememberFailure(err);
        };
    }

    fn pushThematicRule(raw: *anyopaque) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.thinking = false;
        _ = self.shell.appendAssistantThematicRule(self.alloc) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    fn lock(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
    }

    fn unlock(self: *Runtime) void {
        self.mutex.unlock(io_mod.getIo());
    }

    fn checkPendingError(self: *Runtime) !void {
        if (self.pending_error) |err| return err;
    }

    fn rememberFailure(self: *Runtime, err: anyerror) void {
        if (self.pending_error == null) self.pending_error = err;
    }

    fn failWith(self: *Runtime, err: anytype) @TypeOf(err) {
        self.rememberFailure(err);
        return err;
    }

    fn renderPending(self: *Runtime) !void {
        if (!self.shell.render_requests.hasPending()) return;
        try self.render();
    }
    fn render(self: *Runtime) !void {
        if (!self.shell.render_requests.hasPending()) self.shell.render_requests.request(.transcript);
        var attempt = (try self.shell.render_requests.beginAttempt()) orelse return;
        defer attempt.deinit();

        var source = try self.shell.prepareTranscriptSource(self.alloc, null);
        defer source.deinit(self.alloc);
        if (source.preview.natural_visual_rows == 0) {
            attempt.restore();
            return;
        }
        var prepared: ?transcript_painter.PreparedTranscriptSurfacePaint = null;
        defer if (prepared) |*paint| paint.deinit(self.alloc);
        var resolved_target: ?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget = null;
        var invalidations = attempt.snapshot.invalidations;
        self.shell.normalizeFrameInvalidations(&invalidations);

        const activity_state: render_engine.frame_layout.ActivityState = if (self.thinking)
            .{ .thinking = .{
                .gap_above_activity = self.shell.transientAssistantGapRows(),
            } }
        else
            .none;

        var solve_context = SolveContext{
            .runtime = self,
            .source = &source,
            .prepared = &prepared,
            .resolved_target = &resolved_target,
            .invalidations = invalidations,
        };
        const fixed = try render_engine.frame_fixed_point.solve(
            SolveContext,
            &solve_context,
            .{
                .terminal = self.shell.layout,
                .owned_top = self.shell.owned_top_row,
                .footer = .{ .natural_rows = 0, .min_rows = 0, .max_rows = 0 },
                .transcript = source.preview,
                .activity = activity_state,
                .prior = self.shell.committed_frame_layout,
            },
            SolveContext.prepareCandidate,
            SolveContext.resolveCandidate,
        );
        const paint = if (prepared) |*value| value else return error.MissingTranscriptPaint;
        const target = resolved_target orelse return error.MissingResolvedTranscriptTarget;

        const activity_placement: render_engine.activity_overlay.ActivityPlacement = if (self.thinking)
            if (fixed.layout.activity_row) |row|
                .{ .transient_row = .{
                    .row = row,
                    .row_count = @max(fixed.layout.activity_rows, 1),
                    .gap_above_rows = activity_state.thinking.gap_above_activity,
                } }
            else
                .none
        else
            .none;

        var plan = fixed.layout.toPaintPlan(.{
            .footer_rows = zeroFooterRows(self.shell.layout.rows),
            .viewport = target.selection(),
            .activity = activity_placement,
            .invalidation = invalidations,
            .synchronized_update = self.shell.sync_updates_enabled,
            .cursor_target = .{
                .row = activity_placement.row() orelse target.cursorRow(),
                .col = if (activity_placement.row() != null) 1 else target.cursorCol(),
                .visible = !self.thinking,
            },
            .preserve_scrollback = !self.shell.pending_scroll_compact,
            .reset_terminal = false,
        });
        var transition = try self.shell.sealTranscriptTransition(
            self.alloc,
            &source,
            paint,
            &plan,
            target,
        );
        defer transition.deinit(self.alloc);
        var paint_context = PaintContext{ .runtime = self, .prepared = paint };
        const transcript_body: render_engine.frame_builder.TranscriptBodyDisposition = switch (transition.body_disposition) {
            .paint => .paint,
            .retain_committed => |retained| .{ .retain = retained },
        };
        const result = try render_engine.frame_builder.buildAndFlushFrame(
            self.alloc,
            &self.shell,
            &self.metrics,
            .{
                .plan = plan,
                .transcript_body = transcript_body,
                .scroll_plan = fixed.scroll_plan,
                .document_append = transition.document_append,
                .body_painter = .{ .ctx = &paint_context, .paint = PaintContext.paint },
                .activity_painter = if (activity_placement != .none)
                    .{ .ctx = &paint_context, .paint = PaintContext.paintActivity }
                else
                    null,
                .presentation = if (self.no_color) .neutral else .styled,
            },
        );

        self.shell.consumeFrameScrollCommit(self.alloc, fixed.scroll_plan, result, &transition);
        if (!result.is_committed()) {
            attempt.restore();
            return error.FrameCommitFailed;
        }
        self.shell.has_committed_frame = true;
        self.shell.terminal_reset_pending = false;
        self.shell.transcript_band_dirty = false;
        attempt.commit(0, render_request.animation_interval_ms, false);
    }

    fn writeTerminalBytes(self: *Runtime, bytes: []const u8) !void {
        self.shell.stdout_file.writeStreamingAll(io_mod.getIo(), bytes) catch |err| {
            if (terminal_hangup.terminalGone(self.shell.stdout_file.handle, err)) return error.TerminalHungUp;
            return err;
        };
        self.metrics.ansi_bytes += bytes.len;
        if (self.shell.shadow_vt) |shadow| try shadow.feed(bytes);
    }

    fn restoreTerminal(self: *Runtime) !void {
        if (!self.terminal_prepared) return;
        self.terminal_prepared = false;
        if (self.shell.shadow_vt) |shadow| {
            if (shadow.default_foreground != null) try self.writeTerminalBytes(ui_terminal.foreground_reset_sequence);
        }
        try self.writeTerminalBytes(restore_terminal_sequence);
    }

    pub fn beginOutsidePrompt(self: *Runtime) !void {
        self.lock();
        errdefer self.unlock();
        try self.checkPendingError();
        if (self.finished or !self.terminal_prepared) return;
        if (self.thinking) {
            self.thinking = false;
            self.render() catch |err| return self.failWith(err);
        } else {
            self.renderPending() catch |err| return self.failWith(err);
        }
        if (self.shell.shadow_vt.?.cursor_col > 1) self.writeTerminalBytes("\r\n") catch |err| return self.failWith(err);
        self.writeTerminalBytes(outside_prompt_terminal_sequence) catch |err| return self.failWith(err);
    }

    pub fn endOutsidePrompt(self: *Runtime) void {
        defer self.unlock();
        if (self.finished or !self.terminal_prepared) return;
        const layout = self.shell.layout;
        var terminal = shell_runtime.TerminalState{};
        const cursor = probeTerminal(&terminal, layout, self.no_color, .after_outside_prompt, null);
        debug_trace.logf("ask", "presentation restarts below an outside prompt cursor={d},{d} layout={d}x{d}", .{ cursor.row, cursor.col, layout.rows, layout.cols });
        self.restartBelow(layout, cursor) catch |err| self.rememberFailure(err);
    }

    fn restartBelow(self: *Runtime, layout: types.Layout, cursor: shell_runtime.CursorPosition) !void {
        const next = try initBare(self.alloc, self.no_color, self.shell.stdout_file, layout, cursor, self.shell.sync_updates_enabled);
        if (self.shell.shadow_vt) |old| {
            if (next.shell.shadow_vt) |new| new.default_foreground = old.default_foreground;
        }
        self.shell.deinit(self.alloc);
        self.shell = next.shell;
        self.metrics = next.metrics;
        self.restarted_below_prompt = true;
    }
};

const SolveContext = struct {
    runtime: *Runtime,
    source: *transcript_runtime.TranscriptPreparationSource,
    prepared: *?transcript_painter.PreparedTranscriptSurfacePaint,
    resolved_target: *?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget,
    invalidations: render_engine.paint_plan.FrameInvalidationSet,
    scroll_facts: ?transcript_runtime.TranscriptScrollFacts = null,

    fn prepareCandidate(
        self: *SolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
    ) !render_engine.frame_fixed_point.CandidatePreparation {
        if (self.prepared.*) |*paint| {
            paint.deinit(self.runtime.alloc);
            self.prepared.* = null;
        }
        self.resolved_target.* = null;
        self.scroll_facts = null;
        if (candidate.transcript_area.isEmpty()) return .{
            .inline_advance_rows = 0,
            .occupied_transcript_rows = 0,
        };
        self.prepared.* = try self.runtime.shell.prepareTranscriptSurfacePaintFromSourceForArea(
            self.runtime.alloc,
            &self.runtime.metrics,
            self.source,
            candidate.transcript_area,
        );
        const paint = &self.prepared.*.?;
        const scroll_facts = try self.runtime.shell.prepareTranscriptScrollFactsForFrame(
            self.runtime.alloc,
            paint,
            false,
            false,
        );
        self.scroll_facts = scroll_facts;
        const occupied_transcript_rows = if (paint.selection.last_visible_row >= candidate.transcript_area.top)
            paint.selection.last_visible_row - candidate.transcript_area.top + 1
        else
            0;
        return .{
            .inline_advance_rows = scroll_facts.planned_rows,
            .occupied_transcript_rows = occupied_transcript_rows,
        };
    }

    fn resolveCandidate(
        self: *SolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    ) !render_engine.frame_fixed_point.CandidateResolution {
        if (candidate.transcript_area.isEmpty()) return .{ .occupied_transcript_rows = 0 };
        const paint = if (self.prepared.*) |*value| value else return error.MissingTranscriptPaint;
        const scroll_facts = self.scroll_facts orelse return error.MissingTranscriptScrollFacts;
        const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(candidate);
        const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
            self.runtime.shell.committed_frame_layout.transcript_area,
            self.invalidations,
        );
        const target = try self.runtime.shell.resolveTranscriptTransitionTargetForFrame(
            self.runtime.alloc,
            self.source,
            paint,
            target_layout,
            scroll_plan,
            scroll_facts,
            destructive_invalidation,
            false,
        );
        self.resolved_target.* = target;
        return .{ .occupied_transcript_rows = target.occupiedTranscriptRows() };
    }
};

const PaintContext = struct {
    runtime: *Runtime,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,

    fn paint(raw: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) !void {
        const self: *PaintContext = @ptrCast(@alignCast(raw));
        if (surface.plan.transcript_band.isEmpty()) return;
        _ = try self.runtime.shell.paintPreparedTranscriptIntoSurface(
            self.runtime.alloc,
            surface,
            self.prepared,
        );
    }

    fn paintActivity(_: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) !void {
        if (surface.plan.activity_band.isEmpty()) return;
        _ = try shimmer_runtime.paintActivityIntoSurface(surface, .{
            .label = thinking_activity_label,
            .shimmer_pos = 0,
            .style = .live,
            .thinking_blink = true,
        });
    }
};

const TerminalProbe = enum { startup, after_outside_prompt };

fn probeTerminal(
    terminal: *shell_runtime.TerminalState,
    layout: types.Layout,
    no_color: bool,
    probe: TerminalProbe,
    theme_notice: ?*ThemeNotice,
) shell_runtime.CursorPosition {
    const fallback = shell_runtime.CursorPosition{ .row = layout.rows, .col = 1 };
    const sets_theme = probe == .startup;
    const theme_locked = ui_render.themeInputLocked();
    if (sets_theme and !theme_locked) {
        const fallback_light = if (no_color) false else ui_render.explicitThemeOverride() orelse false;
        ui_render.initTheme(fallback_light, null);
    }
    if (std.c.isatty(std.posix.STDIN_FILENO) == 0) return fallback;
    terminal.captureOriginalTermios() catch return fallback;
    terminal.enableRawMode() catch return fallback;
    defer terminal.disableRawMode();

    if (sets_theme and !no_color and !theme_locked) {
        const theme = ui_render.detectTheme(std.heap.c_allocator, terminal);
        if (shared_theme.sourceName()) |name| {
            var theme_source: themes.Source = .{};
            defer theme_source.deinit(std.heap.c_allocator);
            const resolved = theme_source.resolve(std.heap.c_allocator, std.heap.c_allocator, name, theme.light, .{ .truecolor = ui_render.truecolorIsEnabled() }) catch null;
            if (if (resolved) |result| result.loaded() else null) |custom| {
                ui_render.applyTheme(custom, theme.rgb);
                shared_theme.noteSourceShown(true);
            } else {
                ui_render.initTheme(theme.light, theme.rgb);
                shared_theme.noteSourceShown(false);
            }
            if (resolved) |*result| if (theme_notice) |out| out.write(name, result);
        } else {
            ui_render.initTheme(theme.light, theme.rgb);
        }
    }
    return terminal.queryCursorPosition() catch fallback;
}

pub const ThemeNotice = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn write(self: *ThemeNotice, name: []const u8, resolved: *const themes.Resolved) void {
        const env_theme = io_mod.getenv("FX_THEME");
        const origin: themes.Origin = if (env_theme != null and env_theme.?.len > 0) .env else .settings;
        var writer: std.Io.Writer = .fixed(&self.buf);
        const wrote = themes.writeFallbackNotice(&writer, origin, name, resolved, null) catch |err| {
            debug_trace.logf("theme", "ask_theme_notice_dropped err={s}", .{@errorName(err)});
            return;
        };
        self.len = if (wrote) writer.buffered().len else 0;
    }

    fn text(self: *const ThemeNotice) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }
};

fn zeroFooterLayout(layout: types.Layout) types.Layout {
    return .{
        .rows = layout.rows,
        .cols = layout.cols,
        .content_bottom = layout.rows,
        .divider_top_row = layout.rows,
        .input_row = layout.rows,
        .divider_bottom_row = layout.rows,
        .hint_row = layout.rows,
    };
}

fn zeroFooterRows(rows: u16) render_engine.footer_layout.FooterRows {
    return .{
        .top = rows,
        .top_divider = rows,
        .banner = rows,
        .input_base = rows,
        .picker_divider = rows,
        .picker_start = rows,
        .bottom_divider = rows,
        .hint = rows,
        .total_rows = 0,
    };
}
