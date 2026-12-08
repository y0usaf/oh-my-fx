const std = @import("std");
const build_options = @import("build_options");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const config_runtime = @import("../config/config_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const host = @import("../hosts/host.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const closer = @import("../agent/runtime/closer.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const shared_theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const record_tape = @import("../workspace/record_tape.zig");
const types = @import("../shared/types.zig");
const startup_state = @import("../config/startup_state.zig");
const ui_render = @import("../../ui/render.zig");
const transcript_presentation = @import("../output/transcript_presentation.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const ui_terminal = @import("../../ui/terminal/terminal.zig");
const program_status = @import("../../ui/terminal/program_status.zig");
const terminal_progress = @import("../../ui/terminal/terminal_progress.zig");
const terminal_diff = @import("../../ui/render_engine/terminal_diff.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const PermissionMode = types.PermissionMode;
const CursorPosition = shell_runtime.CursorPosition;
const TerminalState = shell_runtime.TerminalState;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
pub const ResizeHandler = shell_runtime.ResizeHandler;
pub const default_permission_mode = config_runtime.default_permission_mode;

const abnormal_exit_restore_prefix = "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>\x1b[?1049l\x1b[?7h\x1b[4l\x1b[?6l\x1b[0m\x1b[?25h\x1b[?2031l\x1b[?2004l" ++ ui_terminal.foreground_reset_sequence ++ ui_render.terminal_title_clear_sequence ++ program_status.clear_sequence;
const abnormal_exit_restore = abnormal_exit_restore_prefix ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m\n";
const progress_abnormal_exit_restore = abnormal_exit_restore_prefix ++ terminal_progress.clear_sequence ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m\n";
const tmux_abnormal_exit_restore = abnormal_exit_restore_prefix ++ "\x1b[>4;0m\n";
const normal_exit_restore_prefix = ui_terminal.theme_notification_disable_sequence ++ "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>\x1b[4l\x1b[?6l\x1b[?2004l" ++ ui_terminal.foreground_reset_sequence ++ program_status.clear_sequence;
const normal_exit_restore = normal_exit_restore_prefix ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m";
const progress_normal_exit_restore = normal_exit_restore_prefix ++ terminal_progress.clear_sequence ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m";
const tmux_normal_exit_restore = normal_exit_restore_prefix ++ "\x1b[>4;0m";
const alternate_screen_enter = "\x1b[?1049h";
const alternate_mouse_tracking_enter = "\x1b[?1000h\x1b[?1006h";

var old_sigterm_action: ?std.posix.Sigaction = null;
var old_sighup_action: ?std.posix.Sigaction = null;

var found_termios: ?std.posix.termios = null;

fn restoreFoundTty(fd: std.posix.fd_t) void {
    const found = found_termios orelse return;
    _ = std.c.tcsetattr(fd, .NOW, &found);
}

fn abnormalExitHandlerWithRestore(comptime restore: []const u8, sig: std.posix.SIG) void {
    process_group.killLive();
    restoreFoundTty(std.posix.STDIN_FILENO);
    _ = std.c.write(
        std.posix.STDOUT_FILENO,
        restore.ptr,
        restore.len,
    );

    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &default_action, null);
    _ = std.c.raise(sig);
}

fn abnormalExitHandler(sig: std.posix.SIG) callconv(.c) void {
    abnormalExitHandlerWithRestore(abnormal_exit_restore, sig);
}

fn progressAbnormalExitHandler(sig: std.posix.SIG) callconv(.c) void {
    abnormalExitHandlerWithRestore(progress_abnormal_exit_restore, sig);
}

fn tmuxAbnormalExitHandler(sig: std.posix.SIG) callconv(.c) void {
    abnormalExitHandlerWithRestore(tmux_abnormal_exit_restore, sig);
}

pub fn closeOnHangup(turn_running: bool) void {
    if (!turn_running) {
        _ = process_group.stopEvery(process_group.stop_every_wait_ms, .{ .terminals = false });
        return;
    }
    closer.claimClose(std.posix.SIG.HUP);
    const saved = closer.saveAndStop();
    debug_trace.logf("app", "event=closing cause=hangup records_saved={d} turn=left_open", .{saved});
    if (io_mod.getenv("TMUX") != null) {
        abnormalExitHandlerWithRestore(tmux_abnormal_exit_restore, std.posix.SIG.HUP);
    } else if (terminal_progress.supported()) {
        abnormalExitHandlerWithRestore(progress_abnormal_exit_restore, std.posix.SIG.HUP);
    } else {
        abnormalExitHandlerWithRestore(abnormal_exit_restore, std.posix.SIG.HUP);
    }
    std.c._exit(closer.signal_exit_base + @as(c_int, @intCast(@backingInt(std.posix.SIG.HUP))));
}

pub fn installAbnormalExitHandlers(tmux: ?[]const u8, found: std.posix.termios) void {
    installAbnormalExitHandlersWithProgress(tmux, false, found);
}

fn installAbnormalExitHandlersWithProgress(
    tmux: ?[]const u8,
    progress_enabled: bool,
    found: std.posix.termios,
) void {
    if (!shell_runtime.supports_resize_signal) return;
    found_termios = found;

    const finish: closer.Finish = if (tmux != null)
        tmuxAbnormalExitHandler
    else if (progress_enabled)
        progressAbnormalExitHandler
    else
        abnormalExitHandler;
    const handler: std.posix.Sigaction.handler_fn = if (closer.start(finish)) closer.handler else finish;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    var old_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, &act, &old_term);
    old_sigterm_action = old_term;

    var old_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, &act, &old_hup);
    old_sighup_action = old_hup;

    std.posix.sigaction(std.posix.SIG.INT, &act, null);
}

pub fn uninstallAbnormalExitHandlers() void {
    if (!shell_runtime.supports_resize_signal) return;
    if (old_sigterm_action == null and old_sighup_action == null) return;
    closer.claimExit();

    if (old_sigterm_action) |old| {
        std.posix.sigaction(std.posix.SIG.TERM, &old, null);
        old_sigterm_action = null;
    }
    if (old_sighup_action) |old| {
        std.posix.sigaction(std.posix.SIG.HUP, &old, null);
        old_sighup_action = null;
    }
}

pub const BootstrapConfig = struct {
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
    footer_rows: u16,
    startup_min_body_rows: u16 = 0,
    takes_over_screen: bool = false,
    default_model: []const u8,
    default_agent_step_limit: usize,
    secret_store: host.SecretStore,
    auth_mode: credentials.AuthMode = .local,
    resize_handler: ResizeHandler,
    fx_version: []const u8 = "",
    provider_override: ?model_provider.ProviderId = null,
    model_override: ?[]const u8 = null,
};

pub fn bootstrapInteractiveApp(cfg: BootstrapConfig) !startup_state.StartupState {
    try cfg.terminal.ensureInteractive();
    try cfg.terminal.captureOriginalTermios();

    cfg.shell.sync_updates_enabled = shell_runtime.detectSyncUpdatesEnabled(cfg.alloc);
    cfg.shell.history_reset_uses_ris = shell_runtime.detectHistoryResetUsesRis(cfg.alloc);
    cfg.shell.layout = minimalLayout();
    try cfg.shell.initBacking(cfg.alloc);

    var state = try startup_state.loadInteractiveStartupState(
        cfg.alloc,
        cfg.secret_store,
        cfg.default_model,
        cfg.default_agent_step_limit,
        cfg.auth_mode,
        cfg.provider_override,
        cfg.model_override,
    );
    errdefer state.deinit(cfg.alloc);

    state.credential_onboarding_skipped = cfg.auth_mode == .host_managed or startup_state.credentialOnboardingDisabled();

    errdefer shutdownInteractiveShell(
        cfg.terminal,
        cfg.shell,
        cfg.metrics,
        cfg.terminal_title,
    );

    installAbnormalExitHandlersWithProgress(
        io_mod.getenv("TMUX"),
        terminal_progress.supported(),
        cfg.terminal.original_termios,
    );
    try cfg.terminal.enableRawMode();
    cfg.terminal.installResizeSignal(cfg.resize_handler);
    cfg.shell.layout = try cfg.terminal.queryLayout(cfg.footer_rows);

    record_tape.configureFromEnv(
        cfg.alloc,
        cfg.shell.layout.cols,
        cfg.shell.layout.rows,
        cfg.fx_version,
    ) catch |err| {
        debug_trace.logf("record", "startup recording failed err={s}", .{@errorName(err)});
        return record_tape.startFailure(err);
    };

    try cfg.shell.enableShadowVt(cfg.alloc);

    const truecolor = ui_render.truecolorSupportedForValues(
        io_mod.getenv("COLORTERM"),
        io_mod.getenv("TERM_PROGRAM"),
    );
    ui_render.setTruecolorSupport(truecolor);
    var configured_theme: ?[]const u8 = state.theme;
    var theme_origin: themes.Origin = .settings;
    if (startup_state.themeEnvOverride()) |value| {
        configured_theme = value;
        theme_origin = .env;
    }
    const theme_value: themes.Value = if (configured_theme) |text| themes.parseValue(text) orelse .fx else .fx;
    switch (theme_value) {
        .light, .dark => {
            shared_theme.setSource(null, if (theme_value == .light) .light else .dark);
            ui_render.initTheme(theme_value == .light, null);
        },
        .off => {
            shared_theme.setSource(null, .off);
            ui_render.applyTheme(shared_theme.off(false), null);
        },
        .named => |name| {
            shared_theme.setSource(name, .none);
            const detected = ui_render.detectTheme(cfg.alloc, cfg.terminal);
            ui_render.noteTerminalMode(detected.light);
            const resolved = state.theme_source.resolve(cfg.alloc, cfg.alloc, name, detected.light, .{ .truecolor = truecolor }) catch |err| blk: {
                debug_trace.logf("theme", "custom_theme_resolve_failed name={s} err={s}", .{ name, @errorName(err) });
                break :blk null;
            };
            if (if (resolved) |result| result.loaded() else null) |theme| {
                ui_render.applyTheme(theme, detected.rgb);
                shared_theme.noteSourceShown(true);
            } else {
                ui_render.initTheme(detected.light, detected.rgb);
            }
            if (resolved) |*result| state.theme_notice = try themes.fallbackNotice(cfg.alloc, theme_origin, name, result, null);
        },
        .fx => {
            shared_theme.setSource(null, .none);
            const detected = ui_render.detectTheme(cfg.alloc, cfg.terminal);
            ui_render.noteTerminalMode(detected.light);
            ui_render.initTheme(detected.light, detected.rgb);
        },
    }
    state.theme_monitor_enabled = !ui_render.themeInputLocked();

    const cursor = cfg.terminal.queryCursorPosition() catch blk: {
        break :blk CursorPosition{
            .row = cfg.shell.layout.content_bottom,
            .col = 1,
        };
    };
    const start_row = shell_runtime.normalizeStartCursor(cfg.shell.layout, cursor).row;
    if (cursor.row == 0 or cursor.row > cfg.shell.layout.rows) {
        debug_trace.logf("render", "launch_cursor_clamped raw_row={d} raw_col={d} clamped_row={d} rows={d}", .{
            cursor.row,
            cursor.col,
            start_row,
            cfg.shell.layout.rows,
        });
    }
    var launch_start_row = start_row;
    const effective_startup_min_body_rows = if (cfg.takes_over_screen) kept: {
        debug_trace.logf("render", "launch_scrollback_push skipped start_row={d} reason=first_frame_clears_terminal", .{start_row});
        break :kept cfg.startup_min_body_rows;
    } else try prepareStartupViewport(
        cfg.shell,
        cfg.metrics,
        &launch_start_row,
        cfg.startup_min_body_rows,
    );
    try enableInteractiveTerminalModes(cfg.shell, cfg.metrics, true);
    try cfg.shell.initViewportWithReservedRows(cfg.metrics, launch_start_row, effective_startup_min_body_rows);

    return state;
}

fn prepareStartupViewport(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    launch_start_row: *u16,
    startup_min_body_rows: u16,
) !u16 {
    if (shell.layout.content_bottom > 0) {
        const reserve_rows = @min(startup_min_body_rows, shell.layout.content_bottom);
        const max_start_row = if (reserve_rows > 0)
            shell.layout.content_bottom - reserve_rows + 1
        else
            shell.layout.content_bottom;
        if (launch_start_row.* > max_start_row) {
            try pushLaunchRowsIntoScrollback(shell, metrics, launch_start_row.* - max_start_row);
            launch_start_row.* = max_start_row;
        }
    }
    return startup_min_body_rows;
}

fn pushLaunchRowsIntoScrollback(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    rows: u16,
) !void {
    if (rows == 0 or shell.layout.rows == 0) return;
    debug_trace.logf("render", "launch_scrollback_push rows={d} cols={d} content_bottom={d}", .{
        rows,
        shell.layout.cols,
        shell.layout.content_bottom,
    });
    var cursor_buf: [32]u8 = undefined;
    const cursor = try ui_terminal.moveCursorSequence(&cursor_buf, shell.layout.rows, 1);
    try writeLifecycleTerminalBytes(shell, metrics, cursor);

    var newlines: [64]u8 = undefined;
    @memset(newlines[0..], '\n');
    var remaining = rows;
    while (remaining > 0) {
        const count: u16 = @min(remaining, newlines.len);
        try writeLifecycleTerminalBytes(shell, metrics, newlines[0..count]);
        remaining -= count;
    }
}

const shutdown_hold_timeout_ms: i64 = 15_000;
const shutdown_hold_file_permissions = std.Io.File.Permissions.fromMode(0o600);

const ShutdownReleaseControls = struct {
    held_path: []const u8,
    release_path: []const u8,
};

fn shutdownReleaseControls(
    held_path: ?[]const u8,
    release_path: ?[]const u8,
) ?ShutdownReleaseControls {
    return .{
        .held_path = held_path orelse return null,
        .release_path = release_path orelse return null,
    };
}

fn writeShutdownMarker(path: []const u8) !void {
    var marker = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
        .truncate = true,
        .permissions = shutdown_hold_file_permissions,
    });
    defer marker.close(io_mod.getIo());
    try marker.writeStreamingAll(io_mod.getIo(), "shutdown_release_held");
    try marker.sync(io_mod.getIo());
}

var before_disable_raw_test_hook: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

fn holdBeforeDisableRawMode() void {
    if (builtin.is_test) {
        if (before_disable_raw_test_hook) |hook| hook();
    }
    if (comptime build_options.libfx) return;
    const controls = shutdownReleaseControls(
        io_mod.getenvAbsolutePath("FX_TEST_SHUTDOWN_RELEASE_HELD"),
        io_mod.getenvAbsolutePath("FX_TEST_SHUTDOWN_RELEASE_RELEASE"),
    ) orelse return;
    writeShutdownMarker(controls.held_path) catch return;

    const deadline = io_mod.milliTimestamp() + shutdown_hold_timeout_ms;
    while (io_mod.milliTimestamp() < deadline) {
        if (std.Io.Dir.accessAbsolute(io_mod.getIo(), controls.release_path, .{})) |_| break else |_| {}
        io_mod.sleep(std.time.ns_per_ms);
    }
}

pub fn shutdownInteractiveShell(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
) void {
    shutdownInteractiveShellWithOptions(terminal, shell, metrics, terminal_title, true);
}

pub fn shutdownInteractiveShellForProcessExit(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
) void {
    shutdownInteractiveShellWithOptions(terminal, shell, metrics, terminal_title, false);
}

fn shutdownInteractiveShellWithOptions(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
    uninstall_close_handlers: bool,
) void {
    leaveAlternateScreens(terminal, shell, metrics);
    _ = writeLifecycleTerminalBytes(
        shell,
        metrics,
        normalExitRestoreSequenceWithProgress(io_mod.getenv("TMUX"), terminal_progress.supported()),
    ) catch {};
    terminal_title.clear();
    record_tape.shutdown();
    holdBeforeDisableRawMode();
    finishLeavingInteractiveMode(terminal, shell, metrics);
    terminal.uninstallResizeSignal();
    if (uninstall_close_handlers) uninstallAbnormalExitHandlers();
}

pub const ShutdownStageTrace = struct {
    pub const max_recorded_stages = 16;

    pub const Stage = struct {
        name: []const u8,
        step_ms: i64,
        total_ms: i64,
    };

    started_ms: i64,
    last_ms: i64,
    stages: [max_recorded_stages]Stage = undefined,
    stages_len: usize = 0,

    pub fn init() ShutdownStageTrace {
        const now_ms = io_mod.milliTimestamp();
        return .{ .started_ms = now_ms, .last_ms = now_ms };
    }

    pub fn mark(self: *ShutdownStageTrace, stage: []const u8) void {
        const now_ms = io_mod.milliTimestamp();
        const step_ms = now_ms - self.last_ms;
        const total_ms = now_ms - self.started_ms;
        debug_trace.logf(
            "shutdown",
            "stage name={s} step_ms={d} total_ms={d}",
            .{ stage, step_ms, total_ms },
        );
        self.last_ms = now_ms;
        if (self.stages_len < max_recorded_stages) {
            self.stages[self.stages_len] = .{ .name = stage, .step_ms = step_ms, .total_ms = total_ms };
            self.stages_len += 1;
        }
    }

    pub fn recordedStages(self: *const ShutdownStageTrace) []const Stage {
        return self.stages[0..self.stages_len];
    }

    pub fn totalMs(self: *const ShutdownStageTrace) i64 {
        return self.last_ms - self.started_ms;
    }
};

pub fn writeLastShutdownReport(alloc: Allocator, trace: *const ShutdownStageTrace) void {
    writeLastShutdownReportInner(alloc, trace) catch |err| {
        debug_trace.logf("shutdown", "last shutdown report write failed err={s}", .{@errorName(err)});
    };
}

fn writeLastShutdownReportInner(alloc: Allocator, trace: *const ShutdownStageTrace) !void {
    const home = io_mod.homeDir() orelse return;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"version\":1,\"recorded_at_ms\":");
    try out.writer.print("{d}", .{io_mod.milliTimestamp()});
    try out.writer.writeAll(",\"total_ms\":");
    try out.writer.print("{d}", .{trace.totalMs()});
    try out.writer.writeAll(",\"stages\":[");
    for (trace.recordedStages(), 0..) |stage, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print(
            "{{\"name\":\"{s}\",\"step_ms\":{d},\"total_ms\":{d}}}",
            .{ stage.name, stage.step_ms, stage.total_ms },
        );
    }
    try out.writer.writeAll("]}");

    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    defer fx_dir.close();
    var diagnostics = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, profile_paths.diagnostics_dir_name);
    defer diagnostics.close();
    try io_mod.durableReplaceVerified(
        alloc,
        &diagnostics,
        profile_paths.last_shutdown_report_file_name,
        out.writer.buffered(),
    );
}

pub fn readLastShutdownReport(alloc: Allocator) io_mod.FileRead {
    const home = io_mod.homeDir() orelse return .missing;
    const path = profile_paths.lastShutdownReportPath(alloc, home) catch return .unreadable;
    defer alloc.free(path);
    return readLastShutdownReportAt(alloc, path);
}

const last_shutdown_max_bytes = 64 * 1024;

fn readLastShutdownReportAt(alloc: Allocator, path: []const u8) io_mod.FileRead {
    return io_mod.readRegularFile(alloc, path, last_shutdown_max_bytes);
}

fn suspendTerminalForJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) void {
    leaveAlternateScreens(terminal, shell, metrics);
    _ = writeLifecycleTerminalBytes(
        shell,
        metrics,
        normalExitRestoreSequenceWithProgress(io_mod.getenv("TMUX"), terminal_progress.supported()),
    ) catch {};
    finishLeavingInteractiveMode(terminal, shell, metrics);
}

pub fn suspendToJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_rows: u16,
    paste_events_enabled: bool,
) !void {
    if (!shell_runtime.supports_resize_signal) return;

    suspendTerminalForJobControl(terminal, shell, metrics);
    _ = std.c.raise(std.posix.SIG.TSTP);
    try resumeTerminalAfterJobControl(terminal, shell, metrics, footer_rows, paste_events_enabled);
}

fn leaveAlternateScreens(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) void {
    switch (terminal.alternate_screen_owner) {
        .none => {},
        .file_approval => _ = leaveApprovalScreen(terminal, shell, metrics) catch {},
        .full_transcript => _ = leaveFullTranscriptScreen(terminal, shell, metrics) catch {},
        .catalog_menu => _ = leaveCatalogMenuScreen(terminal, shell, metrics) catch {},
    }
}

fn finishLeavingInteractiveMode(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) void {
    shell.footer_viewport.eraseCurrentFrame(shell, metrics) catch {};
    terminal.disableRawMode();
    emitShutdownCleanupAndResume(shell, metrics);
}

fn resumeTerminalAfterJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_rows: u16,
    paste_events_enabled: bool,
) !void {
    shell.layout = terminal.queryLayout(footer_rows) catch shell.layout;
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    try enableInteractiveTerminalModes(shell, metrics, paste_events_enabled);
    debug_trace.logf("app", "event=job_control_resume_redraw dropped=terminal_screen_and_scrollback reason=resumed_after_suspend", .{});
    try shell.requestTerminalReset(metrics);
    shell.render_requests.request(.first_frame);
}

fn enableInteractiveTerminalModes(shell: *TranscriptRuntime, metrics: *Metrics, paste_events_enabled: bool) !void {
    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        ui_terminal.interactiveModeEnableSequenceWithPasteEvents(io_mod.getenv("TMUX"), paste_events_enabled),
    );
}

fn normalExitRestoreSequenceWithProgress(tmux: ?[]const u8, progress_enabled: bool) []const u8 {
    if (tmux != null) return tmux_normal_exit_restore;
    return if (progress_enabled)
        progress_normal_exit_restore
    else
        normal_exit_restore;
}

const FullTranscriptLifecycleState = enum {
    inactive,
    active,
    terminal_only,
    projection_only,
};

pub const FullTranscriptApprovalTransition = enum {
    inactive,
    closed,
    handed_off,
};

fn fullTranscriptLifecycleState(
    terminal: *const TerminalState,
    shell: *const TranscriptRuntime,
) FullTranscriptLifecycleState {
    const terminal_active = terminal.fullTranscriptScreenActive();
    const projection_active = shell.fullTranscriptActive();
    if (terminal_active and projection_active) return .active;
    if (terminal_active) return .terminal_only;
    if (projection_active) return .projection_only;
    return .inactive;
}

fn fullTranscriptActive(
    terminal: *const TerminalState,
    shell: *const TranscriptRuntime,
) bool {
    return fullTranscriptStateIsActive(fullTranscriptLifecycleState(terminal, shell));
}

fn fullTranscriptStateIsActive(state: FullTranscriptLifecycleState) bool {
    return state != .inactive;
}

fn fullTranscriptStateOwnsAlternateScreen(state: FullTranscriptLifecycleState) bool {
    return state == .active or state == .terminal_only;
}

fn fullTranscriptStateDrifted(state: FullTranscriptLifecycleState) bool {
    return state == .terminal_only or state == .projection_only;
}

pub fn closeFullTranscriptIfActive(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !bool {
    if (!fullTranscriptActive(terminal, shell)) return false;
    try closeFullTranscript(alloc, terminal, shell, metrics);
    return true;
}

pub fn recoverFullTranscriptDriftBeforeRender(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !bool {
    const state = fullTranscriptLifecycleState(terminal, shell);
    if (!fullTranscriptStateDrifted(state)) return false;

    debug_trace.logf(
        "full_transcript",
        "reconcile_before_render state={s} action=recover_to_inline",
        .{@tagName(state)},
    );
    try closeFullTranscript(alloc, terminal, shell, metrics);
    return true;
}

pub fn transitionFullTranscriptForApproval(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    approval_screen_active: bool,
) !FullTranscriptApprovalTransition {
    const state = fullTranscriptLifecycleState(terminal, shell);
    if (!fullTranscriptStateIsActive(state)) return .inactive;

    if (approval_screen_active and fullTranscriptStateOwnsAlternateScreen(state)) {
        try handoffFullTranscriptToApproval(alloc, terminal, shell, metrics);
        return .handed_off;
    }

    try closeFullTranscript(alloc, terminal, shell, metrics);
    return .closed;
}

pub fn enterApprovalScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .file_approval);
}

pub fn leaveApprovalScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .file_approval);
}

pub fn approvalInlineRestoreTransition(
    terminal: *const TerminalState,
) terminal_diff.FrameTerminalTransition {
    if (!terminal.fileApprovalScreenActive()) return .none;
    return .{ .restore_normal_screen = .{
        .mouse_tracking_active = terminal.alternate_mouse_tracking_active,
    } };
}

pub fn commitApprovalInlineRestore(terminal: *TerminalState, shell: *TranscriptRuntime) void {
    if (!terminal.fileApprovalScreenActive()) return;
    terminal.alternate_mouse_tracking_active = false;
    terminal.alternate_screen_owner = .none;
    terminal.alternate_frame_layout = .{};
    shell.forgetScreenPaintCut();
}

pub fn setApprovalScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    enabled: bool,
) !void {
    try setAlternateScreenMouseTracking(terminal, shell, metrics, .file_approval, enabled);
}

pub fn enterCatalogMenuScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .catalog_menu);
}

pub fn leaveCatalogMenuScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .catalog_menu);
}

pub fn openFullTranscript(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    if (terminal.alternate_screen_owner != .none and !terminal.fullTranscriptScreenActive()) {
        return error.AlternateScreenAlreadyOwned;
    }

    try setFullTranscriptProjection(alloc, shell, .full);
    errdefer {
        if (terminal.fullTranscriptScreenActive()) {
            leaveFullTranscriptScreen(terminal, shell, metrics) catch {};
        }
        setFullTranscriptProjection(alloc, shell, .inline_mode) catch {};
    }

    try enterFullTranscriptScreen(terminal, shell, metrics);
}

pub fn closeFullTranscript(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    const primary_restore = shell.fullTranscriptPrimaryRestore();
    debug_trace.logf(
        "full_transcript",
        "close_full_transcript restore={s}",
        .{@tagName(primary_restore)},
    );
    if (terminal.fullTranscriptScreenActive()) {
        try leaveFullTranscriptScreen(terminal, shell, metrics);
    }
    try setFullTranscriptProjection(alloc, shell, .inline_mode);
    switch (primary_restore) {
        .changed => {},
        .exact => shell.retainRestoredPrimaryTranscript(),
        .resized => shell.repaintRestoredPrimaryTranscriptAfterResize(),
    }
}

pub fn handoffFullTranscriptToApproval(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    if (!fullTranscriptStateOwnsAlternateScreen(fullTranscriptLifecycleState(terminal, shell))) {
        return error.FullTranscriptScreenNotActive;
    }
    try setFullTranscriptScreenMouseTracking(terminal, shell, metrics, true);
    const from = shell.transcriptPresentationDepth();
    try setFullTranscriptProjection(alloc, shell, .inline_mode);
    debug_trace.logf(
        "full_transcript",
        "depth_transition from={s} to=inline route=root trigger=approval_handoff",
        .{switch (from) {
            .inline_mode => "inline",
            .full => "full",
        }},
    );
    terminal.alternate_screen_owner = .file_approval;
    terminal.alternate_frame_layout = .{};
}

fn setFullTranscriptProjection(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    depth: transcript_presentation.Depth,
) !void {
    _ = try shell.setTranscriptPresentationDepth(alloc, depth);
}

fn enterFullTranscriptScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .full_transcript);
}

fn leaveFullTranscriptScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .full_transcript);
}

fn setFullTranscriptScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    enabled: bool,
) !void {
    try setAlternateScreenMouseTracking(terminal, shell, metrics, .full_transcript, enabled);
}

fn enterAlternateScreen(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
) !void {
    if (terminal.alternate_screen_owner == owner) return;
    if (terminal.alternate_screen_owner != .none) return error.AlternateScreenAlreadyOwned;
    terminal.alternate_screen_owner = owner;
    terminal.alternate_frame_layout = .{};
    shell.forgetScreenPaintCut();
    try writeLifecycleTerminalBytes(shell, metrics, alternate_screen_enter);
}

fn leaveAlternateScreen(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
) !void {
    if (terminal.alternate_screen_owner != owner) return;
    const restore = ui_terminal.alternateScreenLeaveSequence(
        terminal.alternate_mouse_tracking_active,
    );
    try writeLifecycleTerminalBytes(shell, metrics, restore);
    terminal.alternate_mouse_tracking_active = false;
    terminal.alternate_screen_owner = .none;
    terminal.alternate_frame_layout = .{};
}

fn setAlternateScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
    enabled: bool,
) !void {
    if (terminal.alternate_screen_owner != owner or
        terminal.alternate_mouse_tracking_active == enabled)
    {
        return;
    }
    if (enabled) {
        terminal.alternate_mouse_tracking_active = true;
        try writeLifecycleTerminalBytes(shell, metrics, alternate_mouse_tracking_enter);
        return;
    }

    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        ui_terminal.alternate_mouse_tracking_leave_sequence,
    );
    terminal.alternate_mouse_tracking_active = false;
}

fn emitShutdownCleanupAndResume(shell: *TranscriptRuntime, metrics: *Metrics) void {
    if (shell.sync_updates_enabled) {
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?2026l") catch {};
    }
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?7h\x1b[0m") catch {};

    if (!shell.has_committed_frame and !shell.footer_viewport.has_frame) {
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?25h") catch {};
        return;
    }

    var cursor_buf: [32]u8 = undefined;
    if (ui_terminal.moveCursorSequence(&cursor_buf, shutdownCleanupRow(shell), 1)) |cursor| {
        _ = writeLifecycleTerminalBytes(shell, metrics, cursor) catch {};
    } else |_| {}
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[J\x1b[?25h\n") catch {};
}

pub fn writeLifecycleTerminalBytes(shell: *TranscriptRuntime, metrics: *Metrics, bytes: []const u8) !void {
    try shell.writeTerminalBytes(metrics, bytes);
    feedLifecycleShadow(shell, bytes);
}

pub fn feedLifecycleShadow(shell: *TranscriptRuntime, bytes: []const u8) void {
    if (shell.shadow_vt) |grid| {
        grid.feed(bytes) catch |err| debug_trace.logf(
            "render",
            "lifecycle_shadow_feed_drop bytes={d} err={s}",
            .{ bytes.len, @errorName(err) },
        );
    }
}

fn shutdownCleanupRow(shell: *const TranscriptRuntime) u16 {
    const row = if (shell.footer_viewport.has_frame)
        shell.footer_viewport.geometry.top
    else
        shell.cursor_row;

    if (row == 0) return 1;
    if (shell.layout.rows == 0) return row;
    return @min(row, shell.layout.rows);
}

fn minimalLayout() types.Layout {
    return .{
        .rows = 1,
        .cols = 1,
        .content_bottom = 1,
        .divider_top_row = 1,
        .input_row = 1,
        .divider_bottom_row = 1,
        .hint_row = 1,
    };
}
