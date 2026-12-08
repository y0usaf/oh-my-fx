const std = @import("std");
const profile_paths = @import("../shared/profile_paths.zig");
const agents = @import("../agents/agents.zig");
const builtin = @import("builtin");
const app_process_runtime = @import("app_process_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const auto_upgrade = @import("../upgrade/auto_upgrade.zig");
const acp_runner = @import("../cli/acp_runner.zig");
const cli_surface = @import("../cli/cli_surface.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");
const config_runtime = @import("../config/config_runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const credentials = @import("../auth/credentials.zig");
const process_provider = @import("../execution/process_provider.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const provider_set = @import("../gateway/provider_set.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const crash_panic = @import("crash_panic.zig");
const trace_report = @import("trace_report.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const vt_emulator = @import("../terminal/engine.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const context_contract = @import("../workspace/context_contract.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const mcp_host = @import("../mcp_host/host.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const update_target = @import("../upgrade/update_target.zig");

const Allocator = std.mem.Allocator;

const GracefulExitSigintGuard = if (host_target.is_wasm) struct {
    fn install(_: bool) @This() {
        return .{};
    }

    fn deinit(_: *@This()) void {}
} else struct {
    saved_action: ?std.posix.Sigaction = null,

    fn install(enabled: bool) @This() {
        if (!enabled) return .{};

        const ignore_action: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var saved_action: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.INT, &ignore_action, &saved_action);
        return .{ .saved_action = saved_action };
    }

    fn deinit(self: *@This()) void {
        const saved_action = self.saved_action orelse return;
        std.posix.sigaction(std.posix.SIG.INT, &saved_action, null);
        self.saved_action = null;
    }
};

pub const Config = struct {
    version: []const u8 = "",
    revision: []const u8 = "",
    build_number: u32 = 0,
    build_channel: update_target.Channel = .stable,
    auth_mode: credentials.AuthMode = .local,
    command_catalog: command_specs.TopLevelRegistry,
    default_model: []const u8,
    default_agent_step_limit: usize,
    models_path: []const u8,
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_provider: gateway_provider.Provider,
    provider_set: provider_set.Set,
    process_provider: process_provider.Provider = process_provider.unavailable_provider,
    url_opener: host.UrlOpener,
    secret_store: host.SecretStore,
    prompt_policy: prompt_policy.Policy,
    skill_root_policy: skill_contract.RootPolicy,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize,
    max_history_turns: usize,
    context_registry: context_contract.Registry,
    mode_registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    inspect_mcp_profile_config: mcp_contract.InspectProfileConfigFn,
    inspect_mcp_local_config: mcp_health.InspectLocalConfigFn =
        mcp_health.inspectLocalConfigUnavailable,
    load_mcp_host: ?mcp_host.LoadFn = null,
    acp_runner: acp_runner.Runner,
};

pub const RunOutcome = union(enum) {
    returned,
    exit: u8,
};

pub const BeforeInteractiveResult = union(enum) {
    interactive: cli_surface.InteractiveLaunch,
    returned,
    exit: u8,
};

const RunIfRequestedFn = *const fn (?*anyopaque, Allocator, []const [:0]const u8, cli_surface.Config) anyerror!cli_surface.RunResult;
const GetenvFn = *const fn (?*anyopaque, []const u8) ?[]const u8;
const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const FormatUnexpectedErrorFn = *const fn ([]u8, anyerror) anyerror![]const u8;
const StartWorkerThreadFn = *const fn (?*anyopaque, *anyopaque) anyerror!void;
const ReplaceProcessFn = *const fn (
    ?*anyopaque,
    std.Io,
    std.process.ReplaceOptions,
) std.process.ReplaceError;
const RunDeps = struct {
    cli_ctx: ?*anyopaque = null,
    run_if_requested: RunIfRequestedFn = if (host_target.is_wasm)
        unavailableCliDispatch
    else
        runIfRequestedDefault,
    env_ctx: ?*anyopaque = null,
    getenv: GetenvFn = getenvDefault,
    stderr_ctx: ?*anyopaque = null,
    write_stderr: WriteFn = writeRealStderr,
    stdout_ctx: ?*anyopaque = null,
    write_stdout: WriteFn = writeRealStdout,
    format_unexpected_error: FormatUnexpectedErrorFn = formatUnexpectedError,
    worker_ctx: ?*anyopaque = null,
    start_worker_thread: ?StartWorkerThreadFn = null,
    replace_ctx: ?*anyopaque = null,
    replace_process: ReplaceProcessFn = replaceProcessDefault,
};

pub fn armCrashRecord(cfg: Config, args: []const [:0]const u8) void {
    if (!cli_surface.isInteractiveInvocation(cfg.command_catalog, args)) return;
    if (io_mod.homeDir()) |home| crash_panic.prepare(home);
}

pub fn runBeforeInteractive(alloc: Allocator, args: []const [:0]const u8, cfg: Config) !BeforeInteractiveResult {
    const run_result = cli_surface.runIfRequested(alloc, args, cliSurfaceConfig(cfg)) catch |err| switch (err) {
        error.UnknownCliCommand => return .{ .exit = output_contracts.usage_exit_code },
        else => return commandFailure(.{}, err),
    };

    return beforeInteractiveResultFromRunResult(alloc, run_result, benchEnabled());
}

fn beforeInteractiveResultFromRunResult(alloc: Allocator, run_result: cli_surface.RunResult, bench: bool) BeforeInteractiveResult {
    switch (run_result) {
        .interactive => |launch| {
            if (bench) {
                var mutable_launch = launch;
                mutable_launch.deinit(alloc);
                return .returned;
            }
            return .{ .interactive = launch };
        },
        .handled_success => return .returned,
        .handled_failure => return .{ .exit = 1 },
        .handled_exit => |code| return if (code == 0) .returned else .{ .exit = code },
    }
}

fn benchEnabled() bool {
    if (comptime builtin.link_libc) {
        return std.c.getenv("FX_BENCH") != null;
    }
    return io_mod.getenv("FX_BENCH") != null;
}

pub fn runInteractive(comptime App: type, app: *App, alloc: Allocator, launch: *cli_surface.InteractiveLaunch, auth_mode: credentials.AuthMode) !RunOutcome {
    return runInteractiveWithDeps(App, false, app, alloc, launch, auth_mode, .{});
}

pub fn runInteractiveCooperative(comptime App: type, alloc: Allocator, launch: *cli_surface.InteractiveLaunch, auth_mode: credentials.AuthMode) !RunOutcome {
    var app: App = undefined;
    return runInteractiveWithDeps(App, true, &app, alloc, launch, auth_mode, .{});
}

fn unavailableCliDispatch(_: ?*anyopaque, _: Allocator, _: []const [:0]const u8, _: cli_surface.Config) anyerror!cli_surface.RunResult {
    return error.UnknownCliCommand;
}

fn initFailure(deps: RunDeps, launch: *cli_surface.InteractiveLaunch, alloc: Allocator, err: anyerror) anyerror!RunOutcome {
    agents.markLoopThread();
    if (isTerminalHangUp(err)) return .returned;
    switch (err) {
        error.NotATerminal => {
            writeStderr(deps, "fx requires an interactive terminal (TTY).\n");
            return .{ .exit = 1 };
        },
        error.DumbTerminal => {
            writeStderr(deps, "fx: TERM=dumb can't show the interactive session; use fx ask, or run fx in a terminal that supports cursor movement\n");
            return .{ .exit = 1 };
        },
        error.TerminalTooSmall => {
            writeStderr(deps, "fx needs at least 5 terminal rows.\n");
            return .returned;
        },
        error.RecordingStartFailed,
        error.RecordingDiskFull,
        error.RecordingFileTooBig,
        error.RecordingAccessDenied,
        error.RecordingReadOnly,
        error.RecordingPathUnsafe,
        => {
            writeStderr(deps, recordingStartMessage(err));
            return .{ .exit = 1 };
        },
        error.NoRememberedSession => {
            writeStderr(deps, "fx: no remembered session for this workspace; choose one with fx -r or fx --resume <id>\n");
            return .{ .exit = 1 };
        },
        error.RememberedSessionUnavailable => {
            writeStderr(deps, "fx: the remembered session ID could not be read; choose one with fx -r or fx --resume <id>\n");
            return .{ .exit = 1 };
        },
        error.NoSavedSessions => {
            writeStderr(deps, "fx: no saved sessions for this workspace.\n");
            return .{ .exit = 1 };
        },
        error.NoReadableSessions => {
            writeStderr(deps, "fx: no readable saved sessions for this workspace, and some saved sessions are unreadable; run `fx doctor` for recovery guidance.\n");
            return .{ .exit = 1 };
        },
        error.SessionNotFound => {
            writeStderr(deps, "fx: saved session not found.\n");
            return .{ .exit = 1 };
        },
        error.SessionBusy => {
            writeStderr(deps, "fx: another fx process may be using this session (running or suspended); check other terminals or run jobs, then use fg or quit that process\n");
            return .{ .exit = 1 };
        },
        error.SessionLockUnsupported => {
            writeStderr(deps, "fx: the filesystem cannot provide the required session lock\n");
            return .{ .exit = 1 };
        },
        error.SessionAuthorityBoundaryUnavailable,
        error.SessionCommitBoundaryUnavailable,
        => {
            writeStderr(deps, "fx: a saved session has an unfinished update that could not be recovered; run `fx doctor` to identify the affected session\n");
            return .{ .exit = 1 };
        },
        error.OneOffSessionNotResumable => {
            writeStderr(deps, "fx: subagent child sessions cannot be resumed directly; message the named agent from its parent session\n");
            return .{ .exit = 1 };
        },
        error.InvalidSessionFormat => {
            if (launch.resume_refusal) |reason| {
                const message = alloc.print("fx: this session can't be converted (InvalidSessionFormat): {s}\n", .{reason}) catch null;
                defer if (message) |text| alloc.free(text);
                writeStderr(deps, message orelse "fx: this session can't be converted (InvalidSessionFormat)\n");
            } else writeStderr(deps, "fx: saved session is unreadable. Run `fx doctor`; if it is recoverable, use `fx session recover <id>`.\n");
            return .{ .exit = 1 };
        },
        error.UnsupportedSessionSchema => {
            writeStderr(deps, "fx: saved session uses an unsupported version and cannot be resumed by this fx build.\n");
            return .{ .exit = 1 };
        },
        else => {
            if (v2StorageFaultMessage(err)) |message| {
                writeStderr(deps, message);
                return .{ .exit = 1 };
            }
            reportUnexpectedInteractiveError(deps, err);
            return err;
        },
    }
}

fn runInteractiveWithDeps(comptime App: type, comptime cooperative: bool, app: *App, alloc: Allocator, launch: *cli_surface.InteractiveLaunch, auth_mode: credentials.AuthMode, deps: RunDeps) !RunOutcome {
    var resume_requested = launch.requested_resume != null;
    if (terminal_env.noColor()) vt_emulator.colors_enabled = false;
    app.* = App.init(alloc, launch, auth_mode) catch |first_err| fresh: {
        if (first_err == error.SessionNotFound and launch.upgrade_relaunch != null) {
            debug_trace.logf("session", "event=upgrade_relaunch_fresh_session reason=SessionNotFound", .{});
            if (launch.requested_resume) |*target| target.deinit(alloc);
            launch.requested_resume = null;
            resume_requested = false;
            if (App.init(alloc, launch, auth_mode)) |started| break :fresh started else |err| return initFailure(deps, launch, alloc, err);
        }
        return initFailure(deps, launch, alloc, first_err);
    };
    if (@hasDecl(App, "rebindAfterInit")) app.rebindAfterInit(&app.main_agent);
    var app_needs_deinit = true;
    defer if (app_needs_deinit) {
        if (comptime cooperative) {
            app.deinit();
        } else {
            var shutdown = app.shutdownForProcessExit();
            defer shutdown.deinit(alloc);
            if (shutdown.failure) |err| reportShutdownFailure(deps, err);
        }
    };
    if (comptime !cooperative) {
        if (resume_requested) app.startResumedSessionWarmup();
        if (@hasDecl(App, "configureNotifications")) try app.configureNotifications(&app.main_agent);
        if (@hasDecl(App, "playStartupSound") and launch.upgrade_relaunch == null) app.playStartupSound();
        if (@hasDecl(App, "startAutoUpgrade")) app.startAutoUpgrade();
        if (@hasDecl(App, "startFileIndex")) app.startFileIndex();
        startWorkerThread(App, app, deps) catch |err| {
            const report: CrashReportOutcome = if (comptime @hasDecl(App, "writeCrashReport")) saveCrashReport(App, app, err) else .skipped;
            defer report.deinit(app.alloc);
            app.releaseTerminal();
            reportUnexpectedInteractiveError(deps, err);
            reportCrashReport(deps, report);
            return err;
        };
        if (@hasDecl(App, "launchStartupInstances")) app.launchStartupInstances();
        app.startModelCacheWarmup();
        if (resume_requested and @hasDecl(App, "startPendingResume")) app.startPendingResume(&app.main_agent);
    }
    if (comptime cooperative) {
        if (resume_requested and @hasDecl(App, "startPendingResume")) app.startPendingResume(&app.main_agent);
    }

    app.run() catch |err| {
        const hung_up = isTerminalHangUp(err);
        if (err == error.TerminalHungUp) {
            debug_trace.logf("core", "interactive run ended: the terminal hung up during a frame write", .{});
        }
        if (comptime !cooperative and @hasDecl(App, "closeOnHangup")) {
            if (hung_up) app.closeOnHangup();
        }
        const report: CrashReportOutcome = if (comptime !cooperative and @hasDecl(App, "writeCrashReport")) saveCrashReport(App, app, err) else .skipped;
        defer report.deinit(app.alloc);
        app.releaseTerminal();
        if (hung_up) {
            app_needs_deinit = false;
            if (comptime cooperative) {
                app.deinit();
            } else {
                var shutdown = app.shutdownForProcessExit();
                defer shutdown.deinit(alloc);
                if (shutdown.failure) |failure| {
                    reportShutdownFailure(deps, failure);
                    return .{ .exit = 1 };
                }
            }
            return .returned;
        }
        reportUnexpectedInteractiveError(deps, err);
        reportCrashReport(deps, report);
        return err;
    };
    const relaunch_request: ?auto_upgrade.RelaunchRequest = if (comptime cooperative)
        null
    else if (comptime @hasDecl(App, "takeUpgradeRelaunchRequest"))
        app.takeUpgradeRelaunchRequest()
    else
        null;
    if (comptime !cooperative and @hasDecl(App, "clearProgramResume")) {
        if (relaunch_request == null) app.clearProgramResume();
    }
    if (comptime !cooperative and @hasDecl(App, "clearMonitorRecord")) {
        if (relaunch_request == null) app.clearMonitorRecord();
    }
    var graceful_exit_sigint_guard = GracefulExitSigintGuard.install(
        !cooperative and relaunch_request == null,
    );
    defer graceful_exit_sigint_guard.deinit();
    app_needs_deinit = false;
    const shutdown: app_session_runtime.ShutdownOutcome = if (comptime cooperative) blk: {
        app.deinit();
        break :blk .{};
    } else app.shutdownForProcessExit();
    const handoff_value = shutdown.handoff;
    if (shutdown.failure) |err| {
        if (handoff_value) |value| {
            var handoff = value;
            handoff.deinit(alloc);
        }
        reportShutdownFailure(deps, err);
        return .{ .exit = 1 };
    }
    if (relaunch_request) |request| {
        if (handoff_value) |value| {
            var handoff = value;
            defer handoff.deinit(alloc);
            var argv: [5][]const u8 = undefined;
            var argc: usize = 0;
            argv[argc] = request.executablePath();
            argc += 1;
            for ([_][]const u8{ "resume", handoff.session_id, cli_surface.upgrade_relaunch_arg }) |arg| {
                argv[argc] = arg;
                argc += 1;
            }
            if (request.previousRevision()) |revision| {
                argv[argc] = revision;
                argc += 1;
            }
            const argv_slice = argv[0..argc];
            var relaunch_environ: ?std.process.Environ.Map = if (comptime @hasDecl(App, "putProgramResumeToken"))
                relaunchEnvironWithResumeToken(App, alloc)
            else
                null;
            defer if (relaunch_environ) |*environ| environ.deinit();
            const replace_err = deps.replace_process(
                deps.replace_ctx,
                io_mod.getIo(),
                .{
                    .argv = argv_slice,
                    .environ_map = if (relaunch_environ) |*environ| environ else null,
                },
            );
            writeUpgradeRelaunchFailure(deps, replace_err, handoff.session_id);
        } else {
            writeStderr(
                deps,
                "fx: update installed, but no validated resume handoff was available. Your conversation remains on disk; run `fx doctor`.\n",
            );
        }
        return .{ .exit = 1 };
    }
    if (handoff_value) |value| {
        var handoff = value;
        defer handoff.deinit(alloc);
        var message_buffer: [512]u8 = undefined;
        const message = (if (comptime @hasDecl(App, "formatResumeHandoff"))
            App.formatResumeHandoff(&message_buffer, handoff.session_id)
        else
            formatResumeHandoff(&message_buffer, handoff.session_id)) catch return .returned;
        deps.write_stdout(deps.stdout_ctx, message) catch {};
    }
    return .returned;
}

fn reportShutdownFailure(deps: RunDeps, err: anyerror) void {
    var buffer: [256]u8 = undefined;
    var plain_buf: [96]u8 = undefined;
    const text = std.mem.print(&buffer, "fx: couldn't save the session: {s}\n", .{types.plainErrorText(@errorName(err), &plain_buf)}) catch
        "fx: couldn't save the session\n";
    writeStderr(deps, text);
}

fn markFdsCloseOnExec() void {
    if (comptime builtin.target.os.tag != .linux) return;
    const linux = std.os.linux;
    const rc = linux.close_range(3, @bitCast(@as(u32, std.math.maxInt(u32))), .{ .UNSHARE = false, .CLOEXEC = true });
    const err = linux.errno(rc);
    if (err != .SUCCESS) debug_trace.logf("upgrade", "event=relaunch_cloexec_failed errno={s}", .{@tagName(err)});
}

fn replaceProcessDefault(
    _: ?*anyopaque,
    zio: std.Io,
    options: std.process.ReplaceOptions,
) std.process.ReplaceError {
    markFdsCloseOnExec();
    return std.process.replace(zio, options);
}

fn writeUpgradeRelaunchFailure(
    deps: RunDeps,
    err: std.process.ReplaceError,
    session_id: []const u8,
) void {
    debug_trace.logf("core", "upgrade relaunch failed err={s}", .{@errorName(err)});
    var buffer: [768]u8 = undefined;
    var words: [128]u8 = undefined;
    const message = std.mem.print(
        &buffer,
        "fx: update installed, but relaunch failed: {s}\nResume this session with:\nfx --resume {s}\n",
        .{ types.plainErrorText(@errorName(err), &words), session_id },
    ) catch "fx: update installed, but relaunch failed; run `fx doctor`.\n";
    writeStderr(deps, message);
}

fn relaunchEnvironWithResumeToken(comptime App: type, alloc: Allocator) ?std.process.Environ.Map {
    if (comptime @hasDecl(App, "hasProgramResumeToken")) {
        if (!App.hasProgramResumeToken()) return null;
    }
    var environ = io_mod.cloneEnvironMap(alloc) catch |err| {
        traceResumeTokenDropped(err);
        return null;
    };
    const put = App.putProgramResumeToken(&environ) catch |err| {
        environ.deinit();
        traceResumeTokenDropped(err);
        return null;
    };
    if (!put) {
        environ.deinit();
        return null;
    }
    return environ;
}

fn traceResumeTokenDropped(err: anyerror) void {
    debug_trace.logf("core", "upgrade relaunch keeps no program resume token err={s}", .{@errorName(err)});
}

fn cliSurfaceConfig(cfg: Config) cli_surface.Config {
    return .{
        .version = cfg.version,
        .revision = cfg.revision,
        .build_number = cfg.build_number,
        .build_channel = cfg.build_channel,
        .auth_mode = cfg.auth_mode,
        .command_catalog = cfg.command_catalog,
        .default_model = cfg.default_model,
        .default_agent_step_limit = cfg.default_agent_step_limit,
        .models_path = cfg.models_path,
        .gateway_retry_count = cfg.gateway_retry_count,
        .gateway_chat_url = cfg.gateway_chat_url,
        .gateway_provider = cfg.gateway_provider,
        .provider_set = cfg.provider_set,
        .process_provider = cfg.process_provider,
        .url_opener = cfg.url_opener,
        .secret_store = cfg.secret_store,
        .prompt_policy = cfg.prompt_policy,
        .skill_root_policy = cfg.skill_root_policy,
        .ignored_list_entries = cfg.ignored_list_entries,
        .max_list_entries = cfg.max_list_entries,
        .max_read_file_bytes = cfg.max_read_file_bytes,
        .max_read_file_lines = cfg.max_read_file_lines,
        .max_read_file_line_len = cfg.max_read_file_line_len,
        .max_command_output_bytes = cfg.max_command_output_bytes,
        .max_tool_result_bytes = cfg.max_tool_result_bytes,
        .max_history_turns = cfg.max_history_turns,
        .context_registry = cfg.context_registry,
        .mode_registry = cfg.mode_registry,
        .tool_set = cfg.tool_set,
        .inspect_mcp_profile_config = cfg.inspect_mcp_profile_config,
        .inspect_mcp_local_config = cfg.inspect_mcp_local_config,
        .load_mcp_host = cfg.load_mcp_host,
        .acp_runner = cfg.acp_runner,
    };
}

fn startWorkerThread(comptime App: type, app: *App, deps: RunDeps) !void {
    if (!agents.hasAgentField(App, "worker_thread")) {
        const start = deps.start_worker_thread orelse return error.MissingWorkerThreadDependency;
        return start(deps.worker_ctx, @ptrCast(app));
    }
    if (deps.start_worker_thread) |start| {
        return start(deps.worker_ctx, @ptrCast(app));
    }
    try app_process_runtime.Runtime(App).startWorkerThread(app, &app.main_agent);
}

fn runIfRequestedDefault(_: ?*anyopaque, alloc: Allocator, args: []const [:0]const u8, cfg: cli_surface.Config) !cli_surface.RunResult {
    return cli_surface.runIfRequested(alloc, args, cfg);
}

fn getenvDefault(_: ?*anyopaque, key: []const u8) ?[]const u8 {
    return io_mod.getenv(key);
}

fn writeRealStderr(_: ?*anyopaque, text: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn writeRealStdout(_: ?*anyopaque, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

fn formatResumeHandoff(buffer: []u8, session_id: []const u8) ![]const u8 {
    return std.mem.print(buffer, "Resume this session with:\nfx --resume {s}\n", .{session_id});
}

fn formatUnexpectedError(buffer: []u8, err: anyerror) ![]const u8 {
    const alloc = std.heap.c_allocator;
    if (config_runtime.configuredProviderMessage(alloc, err) catch null) |message| {
        defer alloc.free(message);
        return std.mem.print(buffer, "fx: {s}\n", .{message});
    }
    var words: [128]u8 = undefined;
    const message = terminalWriteMessage(err) orelse
        config_runtime.modelNotSelectedMessage(err) orelse
        mcp_verbs.profileConfigNotice(err) orelse
        types.plainErrorText(@errorName(err), &words);
    return std.mem.print(buffer, "fx: {s}\n", .{message});
}

fn terminalWriteMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.TerminalRedrawCut => "the terminal was too busy to take a full redraw, so fx stopped",
        else => null,
    };
}

fn v2StorageFaultMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.AccessDenied => profile_paths.displayText("fx: this session cannot be opened for writing: permission denied. Check the permissions under ~/.fx/sessions/v2, then resume again.\n"),
        error.ReadOnlyFileSystem => "fx: this session cannot be opened for writing: the disk is read-only.\n",
        error.NoSpaceLeft => "fx: this session cannot be saved: the disk is full. Free some space, then resume again.\n",
        error.FileTooBig => "fx: this session cannot be saved: a file-size limit was reached.\n",
        else => null,
    };
}

fn recordingStartMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.RecordingDiskFull => "fx: unable to start terminal recording: the disk is full. Free some space, or unset FX_DEBUG_RECORD.\n",
        error.RecordingFileTooBig => "fx: unable to start terminal recording: a file-size limit was reached.\n",
        error.RecordingAccessDenied => "fx: unable to start terminal recording: permission denied.\n",
        error.RecordingReadOnly => "fx: unable to start terminal recording: the disk is read-only.\n",
        error.RecordingPathUnsafe => "fx: unable to start terminal recording: FX_RECORD must name a regular file, not a FIFO, device, or folder. Unset FX_RECORD, or name a regular file.\n",
        else => "fx: unable to start terminal recording.\n",
    };
}

fn reportUnexpectedInteractiveError(deps: RunDeps, err: anyerror) void {
    debug_trace.logf("core", "interactive error err={s}", .{@errorName(err)});
    var buffer: [1024]u8 = undefined;
    const message = deps.format_unexpected_error(&buffer, err) catch return;
    deps.write_stderr(deps.stderr_ctx, message) catch {};
}

fn isTerminalHangUp(err: anyerror) bool {
    return err == error.TerminalInputClosed or err == error.TerminalHungUp;
}

const CrashReportOutcome = union(enum) {
    skipped,
    saved: trace_report.SavedCrashReport,
    not_saved: anyerror,

    fn deinit(self: CrashReportOutcome, alloc: Allocator) void {
        if (self == .saved) alloc.free(self.saved.path);
    }
};

fn saveCrashReport(comptime App: type, app: *App, err: anyerror) CrashReportOutcome {
    if (isTerminalHangUp(err)) return .skipped;
    const saved: ?trace_report.SavedCrashReport = app.writeCrashReport(err) catch |save_err| return .{ .not_saved = save_err };
    const report = saved orelse return .skipped;
    crash_panic.noteReportSaved();
    return .{ .saved = report };
}

fn reportCrashReport(deps: RunDeps, outcome: CrashReportOutcome) void {
    switch (outcome) {
        .skipped => {},
        .saved => |saved| reportCrashReportSaved(deps, saved),
        .not_saved => |err| {
            var buffer: [512]u8 = undefined;
            writeStderr(deps, crashReportNotSavedText(&buffer, err));
        },
    }
}

fn crashReportNotSavedText(buffer: []u8, err: anyerror) []const u8 {
    if (crashReportSaveFaultMessage(err)) |message| return message;
    return std.mem.print(buffer, "fx: crash report not saved ({s})\n", .{@errorName(err)}) catch "fx: crash report not saved\n";
}

fn crashReportSaveFaultMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.AccessDenied => profile_paths.displayText("fx: crash report not saved: permission denied. Check the permissions under ~/.fx/diagnostics, then reproduce the error.\n"),
        error.ReadOnlyFileSystem => "fx: crash report not saved: the disk is read-only. Make it writable, then reproduce the error.\n",
        error.PrivateStatePermissionsUnsupported => "fx: crash report not saved: the disk is read-only, or does not keep private file permissions. Make it writable if it is read-only, then reproduce the error.\n",
        error.NoSpaceLeft, error.DiskQuota => "fx: crash report not saved: the disk is full. Free some space, then reproduce the error.\n",
        error.CrashRootUnsafe => profile_paths.displayText("fx: crash report not saved: ~/.fx is a link or is not a folder. fx saves only in a real ~/.fx folder, so make it one, then reproduce the error.\n"),
        error.CrashDiagnosticsUnsafe => profile_paths.displayText("fx: crash report not saved: ~/.fx/diagnostics is a link or is not a folder. Make it a folder, then reproduce the error.\n"),
        error.CrashReportFileUnsafe => profile_paths.displayText("fx: crash report not saved: ~/.fx/diagnostics/last-crash.jsonl is a link or is not a file. Remove that file, then reproduce the error.\n"),
        error.NoHomeDir => "fx: crash report not saved: HOME is not set, or is not a full path. Set HOME, then reproduce the error.\n",
        else => null,
    };
}

fn syncNote(synced: bool) []const u8 {
    return if (synced) "" else " (not synced to disk)";
}

fn reportCrashReportSaved(deps: RunDeps, saved: trace_report.SavedCrashReport) void {
    var buffer: [1024]u8 = undefined;
    const message = std.mem.print(&buffer, "fx: crash report saved to {s}{s}\n", .{ saved.path, syncNote(saved.synced) }) catch {
        debug_trace.logf("core", "crash report path not shown: {d} bytes do not fit the message buffer", .{saved.path.len});
        writeStderr(deps, if (saved.synced)
            profile_paths.displayText("fx: crash report saved under ~/.fx/diagnostics\n")
        else
            profile_paths.displayText("fx: crash report saved under ~/.fx/diagnostics (not synced to disk)\n"));
        return;
    };
    deps.write_stderr(deps.stderr_ctx, message) catch {};
}

fn writeStderr(deps: RunDeps, text: []const u8) void {
    deps.write_stderr(deps.stderr_ctx, text) catch {};
}

const output_reader_gone_exit_code: u8 = 141;

fn commandFailure(deps: RunDeps, err: anyerror) BeforeInteractiveResult {
    if (isTerminalHangUp(err)) {
        debug_trace.logf("core", "command ended after its terminal hung up err={t}", .{err});
        return .{ .exit = output_contracts.terminal_hung_up_exit_code };
    }
    if (err == error.OutputReaderGone) {
        debug_trace.logf("core", "command ended after its output reader went away", .{});
        return .{ .exit = output_reader_gone_exit_code };
    }
    tryWriteErrorMessage(deps, err);
    return .{ .exit = 1 };
}

fn tryWriteErrorMessage(deps: RunDeps, err: anyerror) void {
    debug_trace.logf("core", "command error err={t}", .{err});
    const alloc = std.heap.c_allocator;
    if (config_runtime.configuredProviderMessage(alloc, err) catch null) |message| {
        defer alloc.free(message);
        writeStderr(deps, "fx: ");
        writeStderr(deps, message);
        writeStderr(deps, "\n");
        return;
    }
    var words: [128]u8 = undefined;
    writeStderr(deps, "fx: ");
    writeStderr(deps, config_runtime.modelNotSelectedMessage(err) orelse types.plainErrorText(@errorName(err), &words));
    writeStderr(deps, "\n");
}

var test_events: [16][]const u8 = undefined;
var test_event_count: usize = 0;
var test_init_event_buf: [128]u8 = undefined;
var active_capture: ?*TestCapture = null;

fn resetTestEvents() void {
    test_event_count = 0;
}

fn appendTestEvent(text: []const u8) void {
    test_events[test_event_count] = text;
    test_event_count += 1;
}

fn appendInitEvent(launch: *const cli_surface.InteractiveLaunch) void {
    if (launch.requested_resume) |target| {
        switch (target) {
            .pick => appendTestEvent("init:pick"),
            .last => appendTestEvent("init:last"),
            .remembered => appendTestEvent("init:remembered"),
            .id => |id| appendTestEvent(std.mem.print(&test_init_event_buf, "init:{s}", .{id}) catch "init:<invalid>"),
            .folder => appendTestEvent("init:folder"),
        }
    } else {
        appendTestEvent("init:none");
    }
}

const TestCapture = struct {
    run_result: cli_surface.RunResult,
    cli_error: ?anyerror = null,
    cli_calls: usize = 0,
    seen_config: ?cli_surface.Config = null,
    stderr: std.Io.Writer.Allocating,
    stdout: std.Io.Writer.Allocating,
    bench_value: ?[]const u8 = null,
    init_error: ?anyerror = null,
    init_error_once: bool = false,
    worker_error: ?anyerror = null,
    run_error: ?anyerror = null,
    stderr_error: ?anyerror = null,
    stdout_error: ?anyerror = null,
    stderr_calls: usize = 0,
    stdout_calls: usize = 0,
    record_stderr_event: bool = false,
    record_stdout_event: bool = false,
    crash_report_path: ?[]const u8 = null,
    crash_report_error: ?anyerror = null,
    crash_report_synced: bool = true,
    resume_handoff_id: ?[]const u8 = null,
    shutdown_failure: ?anyerror = null,
    raise_sigint_during_deinit: bool = false,
    upgrade_relaunch_path: ?[]const u8 = null,
    upgrade_previous_revision: ?[]const u8 = null,
    resume_token_kept: bool = true,
    program_resume_clears: usize = 0,
    startup_sound_calls: usize = 0,
    replace_error: std.process.ReplaceError = error.InvalidExe,
    replace_calls: usize = 0,
    replace_arg_count: usize = 0,
    replace_arg_bufs: [5][128]u8 = undefined,
    replace_arg_lens: [5]usize = .{ 0, 0, 0, 0, 0 },
    replace_has_environ: bool = false,
    replace_token_buf: [128]u8 = undefined,
    replace_token_len: ?usize = null,
    fail_unexpected_format: bool = false,

    fn init(run_result: cli_surface.RunResult) TestCapture {
        resetTestEvents();
        return .{
            .run_result = run_result,
            .stderr = .init(std.testing.allocator),
            .stdout = .init(std.testing.allocator),
        };
    }

    fn deinit(self: *TestCapture) void {
        active_capture = null;
        self.stderr.deinit();
        self.stdout.deinit();
    }

    fn deps(self: *TestCapture) RunDeps {
        active_capture = self;
        return .{
            .cli_ctx = self,
            .run_if_requested = runIfRequestedForTest,
            .env_ctx = self,
            .getenv = getenvForTest,
            .stderr_ctx = self,
            .write_stderr = writeStderrForTest,
            .stdout_ctx = self,
            .write_stdout = writeStdoutForTest,
            .format_unexpected_error = if (self.fail_unexpected_format)
                failUnexpectedErrorFormatForTest
            else
                formatUnexpectedError,
            .worker_ctx = self,
            .start_worker_thread = startWorkerThreadForTest,
            .replace_ctx = self,
            .replace_process = replaceProcessForTest,
        };
    }

    fn replaceArg(self: *const TestCapture, index: usize) []const u8 {
        return self.replace_arg_bufs[index][0..self.replace_arg_lens[index]];
    }

    fn replaceToken(self: *const TestCapture) ?[]const u8 {
        const len = self.replace_token_len orelse return null;
        return self.replace_token_buf[0..len];
    }
};

fn runIfRequestedForTest(ctx: ?*anyopaque, _: Allocator, _: []const [:0]const u8, cfg: cli_surface.Config) !cli_surface.RunResult {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    capture.cli_calls += 1;
    capture.seen_config = cfg;
    if (capture.cli_error) |err| return err;
    return capture.run_result;
}

fn getenvForTest(ctx: ?*anyopaque, key: []const u8) ?[]const u8 {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    if (std.mem.eql(u8, key, "FX_BENCH")) return capture.bench_value;
    return null;
}

fn writeStderrForTest(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    capture.stderr_calls += 1;
    if (capture.record_stderr_event) appendTestEvent("stderr-attempt");
    if (capture.stderr_error) |err| return err;
    try capture.stderr.writer.writeAll(text);
}

fn writeStdoutForTest(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    capture.stdout_calls += 1;
    if (capture.record_stdout_event) appendTestEvent("stdout-attempt");
    if (capture.stdout_error) |err| return err;
    try capture.stdout.writer.writeAll(text);
}

fn replaceProcessForTest(
    ctx: ?*anyopaque,
    _: std.Io,
    options: std.process.ReplaceOptions,
) std.process.ReplaceError {
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    capture.replace_calls += 1;
    capture.replace_arg_count = options.argv.len;
    const count = @min(options.argv.len, capture.replace_arg_bufs.len);
    for (options.argv[0..count], 0..) |arg, index| {
        if (arg.len > capture.replace_arg_bufs[index].len) {
            return error.SystemResources;
        }
        @memcpy(capture.replace_arg_bufs[index][0..arg.len], arg);
        capture.replace_arg_lens[index] = arg.len;
    }
    capture.replace_has_environ = options.environ_map != null;
    capture.replace_token_len = null;
    if (options.environ_map) |environ| {
        if (environ.get("OSC7577_TOKEN")) |value| {
            if (value.len > capture.replace_token_buf.len) return error.SystemResources;
            @memcpy(capture.replace_token_buf[0..value.len], value);
            capture.replace_token_len = value.len;
        }
    }
    return capture.replace_error;
}

fn failUnexpectedErrorFormatForTest(_: []u8, _: anyerror) ![]const u8 {
    return error.TestUnexpectedErrorFormatFailed;
}

fn startWorkerThreadForTest(ctx: ?*anyopaque, _: *anyopaque) !void {
    appendTestEvent("worker-thread");
    const capture: *TestCapture = @ptrCast(@alignCast(ctx.?));
    if (capture.worker_error) |err| return err;
}

const TestApp = struct {
    alloc: Allocator = std.testing.allocator,
    main_agent: struct {} = .{},
    requested_resume: ?cli_surface.ResumeTarget = null,
    terminal_released: bool = false,

    fn init(_: Allocator, launch: *cli_surface.InteractiveLaunch, _: credentials.AuthMode) !TestApp {
        appendInitEvent(launch);
        if (active_capture.?.init_error) |err| {
            if (active_capture.?.init_error_once) active_capture.?.init_error = null;
            return err;
        }

        var app = TestApp{};
        if (launch.requested_resume) |target| {
            app.requested_resume = target;
            launch.requested_resume = null;
        }
        return app;
    }

    fn deinit(self: *TestApp) void {
        self.releaseTerminal();
        if (self.requested_resume) |*target| target.deinit(std.testing.allocator);
        appendTestEvent("deinit");
        self.* = undefined;
    }

    fn shutdownForProcessExit(self: *TestApp) app_session_runtime.ShutdownOutcome {
        const handoff: ?app_session_runtime.ResumeHandoff = if (active_capture.?.resume_handoff_id) |id| blk: {
            const session_id = std.testing.allocator.dupe(u8, id) catch {
                self.deinit();
                return .{ .failure = error.OutOfMemory };
            };
            break :blk .{ .session_id = session_id };
        } else null;
        if (active_capture.?.raise_sigint_during_deinit) {
            _ = std.c.raise(std.posix.SIG.INT);
        }
        self.deinit();
        return .{ .handoff = handoff, .failure = active_capture.?.shutdown_failure };
    }

    pub fn takeUpgradeRelaunchRequest(_: *TestApp) ?auto_upgrade.RelaunchRequest {
        const path = active_capture.?.upgrade_relaunch_path orelse return null;
        var request = auto_upgrade.RelaunchRequest{
            .executable_path_len = path.len,
        };
        @memcpy(request.executable_path_buf[0..path.len], path);
        if (active_capture.?.upgrade_previous_revision) |revision| {
            @memcpy(request.previous_revision_buf[0..revision.len], revision);
            request.previous_revision_len = @intCast(revision.len);
        }
        return request;
    }

    pub fn hasProgramResumeToken() bool {
        return active_capture.?.resume_token_kept;
    }

    pub fn putProgramResumeToken(environ: *std.process.Environ.Map) !bool {
        if (!active_capture.?.resume_token_kept) return false;
        try environ.put("OSC7577_TOKEN", "fake-token-for-relaunch-test");
        return true;
    }

    pub fn clearProgramResume(_: *TestApp) void {
        active_capture.?.program_resume_clears += 1;
    }

    pub fn closeOnHangup(_: *TestApp) void {
        appendTestEvent("hangup-close");
    }

    pub fn writeCrashReport(self: *TestApp, _: anyerror) anyerror!?trace_report.SavedCrashReport {
        const capture = active_capture.?;
        if (capture.crash_report_error) |save_error| {
            appendTestEvent("crash-report");
            return save_error;
        }
        const path = capture.crash_report_path orelse return null;
        appendTestEvent("crash-report");
        return .{ .path = try self.alloc.dupe(u8, path), .synced = capture.crash_report_synced };
    }

    fn releaseTerminal(self: *TestApp) void {
        if (self.terminal_released) return;
        self.terminal_released = true;
        appendTestEvent("terminal-release");
    }

    fn startResumedSessionWarmup(_: *TestApp) void {
        appendTestEvent("resume-reconciliation");
    }

    pub fn startAutoUpgrade(_: *TestApp) void {
        appendTestEvent("auto-upgrade");
    }

    pub fn playStartupSound(_: *TestApp) void {
        active_capture.?.startup_sound_calls += 1;
    }

    pub fn startFileIndex(_: *TestApp) void {
        appendTestEvent("file-index");
    }

    pub fn rebindAfterInit(_: *TestApp, _: anytype) void {
        appendTestEvent("rebind-after-init");
    }

    fn startModelCacheWarmup(_: *TestApp) void {
        appendTestEvent("model-cache");
    }

    fn run(_: *TestApp) !void {
        appendTestEvent("run");
        if (active_capture.?.run_error) |err| return err;
    }
    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};
