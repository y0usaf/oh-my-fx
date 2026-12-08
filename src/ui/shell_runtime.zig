const std = @import("std");
const activity_runtime = @import("../core/output/activity_runtime.zig");
const builtin = @import("builtin");
const clipboard_protocol = @import("terminal/clipboard_protocol.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const poll_once = @import("../core/shared/poll_once.zig");
const terminal_env = @import("../core/shared/terminal_env.zig");
const types = @import("../core/shared/types.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const frame_layout = @import("render_engine/frame_layout.zig");
const cursor_probe = @import("terminal/cursor_probe.zig");
const resize_runtime = @import("resize_runtime.zig");
const ui_terminal = @import("terminal/terminal.zig");
const terminal_hangup = @import("../core/shared/terminal_hangup.zig");
const tmux_command = @import("tmux_command.zig");
const wasm_terminal = if (builtin.target.os.tag == .wasi) @import("terminal/wasm_terminal.zig") else struct {};

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const Metrics = types.Metrics;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

pub const supports_resize_signal = resize_runtime.supports_resize_signal;
pub const ResizeHandler = if (builtin.target.os.tag == .wasi)
    *const fn () callconv(.c) void
else
    std.posix.Sigaction.handler_fn;
pub const ResizeApprovalInterlock = resize_runtime.ResizeApprovalInterlock;
pub const RedrawMode = resize_runtime.RedrawMode;

var resize_wake_write_fd: if (supports_resize_signal) std.atomic.Value(std.posix.fd_t) else void =
    if (supports_resize_signal) .init(-1) else {};

pub fn wakeLoop() void {
    notifyResizeWakePipe();
}

pub fn notifyResizeWakePipe() void {
    if (!supports_resize_signal) return;
    const fd = resize_wake_write_fd.load(.acquire);
    if (fd < 0) return;
    const saved_errno = std.c._errno().*;
    defer std.c._errno().* = saved_errno;
    const byte = [_]u8{1};
    while (true) {
        const rc = std.c.write(fd, &byte, 1);
        if (rc >= 0) return;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return,
            else => return,
        }
    }
}

fn drainNonblockingPipe(fd: std.posix.fd_t) void {
    var buf: [64]u8 = undefined;
    while (true) {
        const rc = std.c.read(fd, &buf, buf.len);
        if (rc > 0) continue;
        if (rc < 0 and std.posix.errno(rc) == .INTR) continue;
        return;
    }
}

fn pollResultFromRevents(revents: i16) PollResult {
    return .{
        .readable = (revents & std.posix.POLL.IN) != 0,
        .hung_up = (revents & std.posix.POLL.HUP) != 0,
        .has_error = (revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0,
    };
}

pub const PollResult = struct {
    readable: bool = false,
    writable: bool = false,
    hung_up: bool = false,
    has_error: bool = false,

    pub fn closed(self: PollResult) bool {
        return self.hung_up or self.has_error;
    }
};

pub const CursorPosition = cursor_probe.Position;

pub const AlternateScreenOwner = enum {
    none,
    file_approval,
    full_transcript,
    catalog_menu,
};

pub const TerminalState = struct {
    stdin_fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    original_termios: std.posix.termios = undefined,
    raw_enabled: bool = false,
    alternate_screen_owner: AlternateScreenOwner = .none,
    alternate_frame_layout: frame_layout.CommittedLayoutSnapshot = .{},
    alternate_mouse_tracking_active: bool = false,
    signal_handler_installed: bool = false,
    old_winch_action: ?std.posix.Sigaction = null,
    test_write_sink: if (builtin.is_test) ?*std.Io.Writer else void = if (builtin.is_test) null else {},
    resize_wake_pipe: [2]std.posix.fd_t = .{ -1, -1 },

    pub fn fileApprovalScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .file_approval;
    }

    pub fn fullTranscriptScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .full_transcript;
    }

    pub fn catalogMenuScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .catalog_menu;
    }

    pub fn ensureInteractive(self: TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) return;
        try terminal_hangup.requireTerminals(self.stdin_fd, std.posix.STDOUT_FILENO);
        if (terminal_env.dumbTerminal()) return error.DumbTerminal;
    }

    pub fn captureOriginalTermios(self: *TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) return;
        self.original_termios = try io_mod.tcgetattr(self.stdin_fd);
    }

    pub fn enableRawMode(self: *TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) {
            self.raw_enabled = true;
            return;
        }
        var raw = self.original_termios;

        raw.iflag.BRKINT = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INLCR = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;

        raw.cflag.CSIZE = .CS8;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        const vmin_idx = vminIndex();
        const vtime_idx = vtimeIndex();
        if (vmin_idx < raw.cc.len and vtime_idx < raw.cc.len) {
            raw.cc[vmin_idx] = 1;
            raw.cc[vtime_idx] = 0;
        }

        try io_mod.tcsetattr(self.stdin_fd, .NOW, raw);
        self.raw_enabled = true;
    }

    pub fn disableRawMode(self: *TerminalState) void {
        if (!self.raw_enabled) return;
        if (comptime builtin.target.os.tag != .wasi) {
            io_mod.tcsetattr(self.stdin_fd, .FLUSH, self.original_termios) catch {};
        }
        self.raw_enabled = false;
    }

    pub fn installResizeSignal(self: *TerminalState, handler: ResizeHandler) void {
        if (!supports_resize_signal) return;

        if (self.resize_wake_pipe[0] < 0) {
            self.resize_wake_pipe = std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }) catch |err| blk: {
                debug_trace.logf("resize", "resize_wake_pipe_failed err={s} fallback=poll_timeout", .{@errorName(err)});
                break :blk .{ -1, -1 };
            };
        }
        if (self.resize_wake_pipe[1] >= 0) {
            resize_wake_write_fd.store(self.resize_wake_pipe[1], .release);
        }

        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handler },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        };

        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.WINCH, &act, &old);
        self.old_winch_action = old;
        self.signal_handler_installed = true;
    }

    pub fn uninstallResizeSignal(self: *TerminalState) void {
        if (!supports_resize_signal) return;
        if (self.signal_handler_installed) {
            if (self.old_winch_action) |old| {
                std.posix.sigaction(std.posix.SIG.WINCH, &old, null);
            }
            self.signal_handler_installed = false;
        }
        resize_wake_write_fd.store(-1, .release);
    }

    pub fn queryLayout(self: TerminalState, footer_rows: u16) !Layout {
        return if (comptime builtin.target.os.tag == .wasi)
            wasm_terminal.queryLayout(footer_rows)
        else
            ui_terminal.queryLayout(self.stdin_fd, footer_rows);
    }

    pub fn queryCursorPosition(self: TerminalState) !CursorPosition {
        if (comptime builtin.target.os.tag == .wasi) {
            return .{ .row = 1, .col = 1 };
        }
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), "\x1b[6n");
        return self.readCursorPositionUntilDeadline(io_mod.milliTimestamp() + 100);
    }

    fn readCursorPositionUntilDeadline(self: TerminalState, deadline_ms: i64) !CursorPosition {
        var buf: [64]u8 = undefined;
        var len: usize = 0;

        while (len < buf.len) {
            const now_ms = io_mod.milliTimestamp();
            const remaining_ms: i32 = if (now_ms >= deadline_ms) 0 else @intCast(deadline_ms - now_ms);
            const poll = try self.pollInput(remaining_ms);
            if (poll.closed()) break;
            if (!poll.readable) {
                if (remaining_ms == 0) break;
                continue;
            }

            const n = try self.read(buf[len .. len + 1]);
            if (n == 0) break;
            len += n;
            if (cursor_probe.findPositionResponse(buf[0..len]) != null) break;
        }

        return cursor_probe.parsePositionResponse(buf[0..len]);
    }

    pub fn clearTmuxScreenAndHistory(_: *TerminalState, alloc: Allocator) void {
        if (comptime builtin.is_test) return;
        if (io_mod.getenv("TMUX") == null) return;
        const pane = io_mod.getenv("TMUX_PANE") orelse return;

        var stdout_file = std.Io.File.stdout();
        stdout_file.writeStreamingAll(io_mod.getIo(), "\x1b[0m\x1b[2J\x1b[3J\x1b[H") catch |err| {
            debug_trace.logf("resize", "tmux_clear_screen_failed pane={s} err={s}", .{ pane, @errorName(err) });
            return;
        };
        waitForTmuxScreenClear(alloc, pane);
        clearTmuxHistoryForPane(alloc, pane);
    }

    pub fn requestResizeCursorPosition(
        _: TerminalState,
        protocol: cursor_probe.Protocol,
    ) !void {
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), cursor_probe.queryBytes(protocol));
    }

    pub fn enableBracketedPaste(self: TerminalState, paste_events_enabled: bool) !void {
        const seq = ui_terminal.bracketedPasteRearmSequence(
            io_mod.getenv("TMUX"),
            paste_events_enabled,
        );
        if (comptime builtin.is_test) {
            if (self.test_write_sink) |sink| {
                try sink.writeAll(seq);
                return;
            }
        }
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), seq);
    }

    pub fn enableThemeNotifications(_: TerminalState) !void {
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_notification_enable_sequence);
    }

    pub fn requestThemeColorScheme(_: TerminalState) !void {
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_color_scheme_query);
    }

    pub fn requestThemeResponseFence(_: TerminalState) !void {
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_response_fence_query);
    }

    pub fn requestThemeBackground(_: TerminalState) !void {
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_background_query_with_fence);
    }

    pub fn requestClipboardImage(self: TerminalState) !void {
        if (comptime builtin.is_test) {
            if (self.test_write_sink) |sink| {
                try sink.writeAll(clipboard_protocol.image_read_request);
                return;
            }
        }
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), clipboard_protocol.image_read_request);
    }

    pub fn requestClipboardPasteRead(self: TerminalState, request_bytes: []const u8) !void {
        if (comptime builtin.is_test) {
            if (self.test_write_sink) |sink| {
                try sink.writeAll(request_bytes);
                return;
            }
        }
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), request_bytes);
    }

    pub fn disablePasteEvents(self: TerminalState) !void {
        if (comptime builtin.is_test) {
            if (self.test_write_sink) |sink| {
                try sink.writeAll(ui_terminal.paste_events_disable_sequence);
                return;
            }
        }
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.paste_events_disable_sequence);
    }

    pub fn read(self: TerminalState, out: []u8) !usize {
        if (comptime builtin.target.os.tag == .wasi) {
            return std.Io.File.stdin().readStreaming(io_mod.getIo(), &.{out});
        }
        return std.posix.read(self.stdin_fd, out) catch |err| {
            if (terminal_hangup.terminalGone(self.stdin_fd, err)) return 0;
            return err;
        };
    }

    pub fn inputWaiting(self: TerminalState) bool {
        const state = self.peekInput() catch return false;
        return state.readable;
    }

    pub fn peekInput(self: TerminalState) !PollResult {
        if (comptime builtin.target.os.tag == .wasi) return wasmPollResult(0);
        return self.pollStdin(0);
    }

    pub fn pollInput(self: TerminalState, timeout_ms: i32) !PollResult {
        if (comptime builtin.target.os.tag == .wasi) return wasmPollResult(timeout_ms);
        const wake_fd = self.resize_wake_pipe[0];
        if (wake_fd < 0) return self.pollStdin(timeout_ms);

        var fds = [_]std.posix.pollfd{
            .{
                .fd = self.stdin_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = wake_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
        };
        if (try poll_once.pollOnce(&fds, timeout_ms) == .interrupted) return .{};
        if ((fds[1].revents & std.posix.POLL.IN) != 0) {
            drainNonblockingPipe(wake_fd);
        }
        return pollResultFromRevents(fds[0].revents);
    }

    pub fn pollInputOrWritable(self: TerminalState, timeout_ms: i32, output: std.posix.fd_t) !PollResult {
        if (comptime builtin.target.os.tag == .wasi) return wasmPollResult(timeout_ms);
        const wake_fd = self.resize_wake_pipe[0];
        var fds = [_]std.posix.pollfd{
            .{ .fd = self.stdin_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = output, .events = std.posix.POLL.OUT, .revents = 0 },
        };
        if (try poll_once.pollOnce(&fds, timeout_ms) == .interrupted) return .{};
        if (wake_fd >= 0 and (fds[1].revents & std.posix.POLL.IN) != 0) {
            drainNonblockingPipe(wake_fd);
        }
        var result = pollResultFromRevents(fds[0].revents);
        result.writable = fds[2].revents != 0;
        return result;
    }

    fn pollStdin(self: TerminalState, timeout_ms: i32) !PollResult {
        var fds = [_]std.posix.pollfd{.{
            .fd = self.stdin_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try poll_once.pollOnce(&fds, timeout_ms) == .interrupted) return .{};
        return pollResultFromRevents(fds[0].revents);
    }

    fn wasmPollResult(timeout_ms: i32) PollResult {
        return switch (wasm_terminal.pollInput(timeout_ms)) {
            1 => .{ .readable = true },
            -1 => .{ .hung_up = true },
            else => .{},
        };
    }
};

fn clearTmuxHistoryForPane(alloc: Allocator, pane: []const u8) void {
    runTmuxHistoryClear(alloc, pane) catch |err| {
        debug_trace.logf(
            "resize",
            "tmux_clear_history_failed pane={s} err={s}",
            .{ pane, @errorName(err) },
        );
        return;
    };
    debug_trace.logf("resize", "tmux_clear_history_complete pane={s}", .{pane});
}

fn waitForTmuxScreenClear(alloc: Allocator, pane: []const u8) void {
    for (0..5) |attempt| {
        const clear = tmuxScreenIsClear(alloc, pane) catch |err| {
            debug_trace.logf("resize", "tmux_clear_screen_check_failed pane={s} err={s}", .{ pane, @errorName(err) });
            return;
        };
        if (clear) return;
        if (attempt + 1 < 5) io_mod.sleep(5 * std.time.ns_per_ms);
    }
    debug_trace.logf("resize", "tmux_clear_screen_timeout pane={s}", .{pane});
}

fn tmuxScreenIsClear(alloc: Allocator, pane: []const u8) !bool {
    const result = try tmux_command.run(alloc, &.{ "capture-pane", "-p", "-t", pane });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.TmuxCapturePaneFailed;
    return std.mem.trim(u8, result.stdout, " \t\r\n").len == 0;
}

fn runTmuxHistoryClear(alloc: Allocator, pane: []const u8) !void {
    const args = [_][]const u8{
        "run-shell",                                     "-C", "-t", pane,
        "#{?pane_in_mode,,clear-history -t #{pane_id}}",
    };
    const result = try tmux_command.run(alloc, &args);
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.TmuxClearHistoryFailed;
}

pub fn detectSyncUpdatesEnabled(_: Allocator) bool {
    return syncUpdatesEnabledForValues(io_mod.getenv("FX_SYNC_UPDATES"), io_mod.getenv("TERM"));
}

pub fn detectHistoryResetUsesRis(_: Allocator) bool {
    return historyResetUsesRisForValues(
        io_mod.getenv("TERM_PROGRAM"),
        io_mod.getenv("TMUX"),
    );
}

pub fn applyToolLifecycle(
    alloc: Allocator,
    shell: anytype,
    event: types.ToolLifecycleEvent,
) !?types.ToolActivityKind {
    return shell.applyToolLifecycle(alloc, event);
}

pub fn applyToolLifecyclePreservingNormalBufferAnchor(
    alloc: Allocator,
    shell: anytype,
    event: types.ToolLifecycleEvent,
) !?types.ToolActivityKind {
    const Shell = @TypeOf(shell.*);
    if (comptime @hasDecl(Shell, "applyToolLifecyclePreservingNormalBufferAnchor")) {
        return shell.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event);
    }
    return shell.applyToolLifecycle(alloc, event);
}

pub fn finishLifecycleBatch(
    alloc: Allocator,
    shell: anytype,
) !void {
    return shell.finishLifecycleBatch(alloc);
}

pub fn activityProjection(
    shell: anytype,
) activity_runtime.ActivityProjection {
    return shell.activityProjection();
}

pub fn focusedToolEntryId(shell: anytype) ?u32 {
    return shell.focusedToolEntryId();
}

pub fn focusedToolActivityKind(
    shell: anytype,
) ?types.ToolActivityKind {
    return shell.focusedToolActivityKind();
}

pub fn activeToolActivityCount(shell: anytype) usize {
    return shell.activeToolActivityCount();
}

pub fn presentActiveToolCancellation(
    alloc: Allocator,
    shell: anytype,
) !bool {
    const Shell = @TypeOf(shell.*);
    if (comptime !@hasDecl(Shell, "presentActiveToolCancellation")) {
        return false;
    }
    return shell.presentActiveToolCancellation(alloc);
}

pub fn writeTurnCancellation(
    alloc: Allocator,
    shell: anytype,
    metrics: *Metrics,
    record: bool,
) !void {
    const Shell = @TypeOf(shell.*);
    if (comptime !@hasDecl(Shell, "writeTurnCancellation")) return;
    try shell.writeTurnCancellation(alloc, metrics, record);
}

pub fn requestRedraw(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    mode: RedrawMode,
) !void {
    return resize_runtime.requestRedraw(shell, metrics, mode);
}

pub fn collectResizeFacts(
    terminal: TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    probe: *cursor_probe.Parser,
    resize_interlock: *ResizeApprovalInterlock,
    footer_rows: u16,
    debounce_ms: i64,
    cursor_probe_allowed: bool,
) !void {
    return resize_runtime.collectResizeFacts(
        terminal,
        shell,
        metrics,
        probe,
        resize_interlock,
        footer_rows,
        debounce_ms,
        cursor_probe_allowed,
    );
}

pub fn admitResizeSignal(
    shell: *TranscriptRuntime,
    resize_interlock: *ResizeApprovalInterlock,
    now_ms: i64,
    debounce_ms: i64,
    source: []const u8,
) bool {
    return resize_runtime.admitResizeSignal(
        shell,
        resize_interlock,
        now_ms,
        debounce_ms,
        source,
    );
}

pub fn resizeLifecycleIdle(shell: anytype) bool {
    return resize_runtime.lifecycleIdle(shell);
}

pub fn resizeBlocksFrameCommit(shell: anytype) bool {
    return resize_runtime.blocksFrameCommit(shell);
}

pub const ResizeFrameCommit = resize_runtime.FrameCommit;

pub fn pendingResizeFrameCommit(shell: anytype, resize_reason: bool) ResizeFrameCommit {
    return resize_runtime.pendingFrameCommit(shell, resize_reason);
}

pub fn acknowledgeResizeFrameCommit(shell: anytype, commit: ResizeFrameCommit) void {
    resize_runtime.acknowledgeFrameCommit(shell, commit);
}

pub fn completeResizeCursorProbe(
    shell: *TranscriptRuntime,
    position: CursorPosition,
) void {
    resize_runtime.completeResizeCursorProbe(shell, position);
}

pub fn suspendResizeCursorProbeForPaste(probe: *cursor_probe.Parser) void {
    return resize_runtime.suspendResizeCursorProbeForPaste(probe);
}

pub fn resumeResizeCursorProbeAfterPaste(probe: *cursor_probe.Parser, now_ms: i64) void {
    return resize_runtime.resumeResizeCursorProbeAfterPaste(probe, now_ms);
}

pub fn applyResizeWithLayout(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    new_layout: Layout,
    settled: bool,
) !void {
    return resize_runtime.applyResizeWithLayout(shell, metrics, new_layout, settled);
}

pub fn normalizeStartCursor(layout: Layout, position: CursorPosition) CursorPosition {
    if (layout.rows == 0) return .{ .row = 1, .col = 1 };
    var row = @min(@max(position.row, 1), layout.rows);
    const col = if (layout.cols == 0) 1 else @min(@max(position.col, 1), layout.cols);
    if (col > 1 and row < layout.rows) row += 1;
    return .{ .row = row, .col = 1 };
}

fn syncUpdatesEnabledForValues(override: ?[]const u8, term: ?[]const u8) bool {
    if (override) |value| {
        if (std.ascii.eqlIgnoreCase(value, "0") or
            std.ascii.eqlIgnoreCase(value, "false") or
            std.ascii.eqlIgnoreCase(value, "off"))
        {
            return false;
        }
        if (std.ascii.eqlIgnoreCase(value, "1") or
            std.ascii.eqlIgnoreCase(value, "true") or
            std.ascii.eqlIgnoreCase(value, "on"))
        {
            return true;
        }
    }

    if (term) |value| {
        if (std.mem.eql(u8, value, "dumb")) return false;
    }

    return true;
}

fn historyResetUsesRisForValues(term_program: ?[]const u8, tmux: ?[]const u8) bool {
    return tmux == null and
        term_program != null and
        std.mem.eql(u8, term_program.?, "Apple_Terminal");
}

fn vminIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 6,
        .macos, .ios, .tvos, .watchos, .visionos => 16,
        .freebsd, .netbsd, .dragonfly, .openbsd => 16,
        else => 16,
    };
}

fn vtimeIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 5,
        .macos, .ios, .tvos, .watchos, .visionos => 17,
        .freebsd, .netbsd, .dragonfly, .openbsd => 17,
        else => 17,
    };
}

pub const test_winch = if (builtin.is_test) struct {
    pub const poll_timeout_ms: i32 = 5_000;
    pub const peer_wait_ms: i64 = 2_000;

    var handled: std.atomic.Value(u32) = .init(0);

    pub fn handler(_: std.posix.SIG) callconv(.c) void {
        notifyResizeWakePipe();
        _ = handled.fetchAdd(1, .release);
    }

    pub fn count() u32 {
        return handled.load(.acquire);
    }

    pub fn awaitHandled(seen: u32, timeout_ms: i64) bool {
        const deadline_ms = io_mod.milliTimestamp() + timeout_ms;
        while (count() <= seen) {
            if (io_mod.milliTimestamp() >= deadline_ms) return false;
            std.Thread.yield() catch {};
        }
        return true;
    }

    pub fn awaitWakeDrained(wake_fd: std.posix.fd_t, timeout_ms: i64) bool {
        const deadline_ms = io_mod.milliTimestamp() + timeout_ms;
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = wake_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 0) catch return false;
            if (ready == 0) return true;
            if (io_mod.milliTimestamp() >= deadline_ms) return false;
            std.Thread.yield() catch {};
        }
    }
} else struct {};
