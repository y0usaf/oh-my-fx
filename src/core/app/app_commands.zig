const std = @import("std");
const profile_paths = @import("../shared/profile_paths.zig");
const agents = @import("../agents/agents.zig");
const activity_status = @import("../output/activity_status.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const app_hook_gate_runtime = @import("app_hook_gate_runtime.zig");
const app_hook_job_runtime = @import("app_hook_job_runtime.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const app_bootstrap_runtime = @import("app_bootstrap_runtime.zig");
const io_mod = @import("../shared/io.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const credentials = @import("../auth/credentials.zig");
const credits_lookup = @import("../gateway/credits_lookup.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const token_pass_runtime = @import("token_pass_runtime.zig");
const update_target = @import("../upgrade/update_target.zig");
const host = @import("../hosts/host.zig");
const change_tracker_mod = @import("../workspace/change_tracker.zig");
const command_router = @import("../slash_commands/command_router.zig");
const shared_theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const copy_targets = @import("copy_targets.zig");
const picker_state = @import("../input/picker_state.zig");
const config_runtime = @import("../config/config_runtime.zig");
const runner = @import("../runner/runner.zig");
const host_target = @import("../hosts/target.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const core_input_runtime = @import("../input/runtime.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const setting_change = @import("../config/setting_change.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const pasted_blocks = @import("../input/pasted_blocks.zig");
const feedback_runtime = @import("../feedback/runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const image_commands = @import("../images/image_commands.zig");
const app_folder_trust_runtime = @import("app_folder_trust_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const skill_commands = @import("../skills/skill_commands.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const trace_report = @import("trace_report.zig");
const session_commands = @import("../session/session_commands.zig");
const onOffText = setting_change.onOffText;
const previousOnOff = setting_change.previousOnOff;
const holdOnOffSetting = app_agent_runtime.holdOnOffSetting;
const info_panel = @import("../input/info_panel.zig");
const usage = @import("../../usage/usage.zig");
const usage_host = @import("usage_host.zig");
const types = @import("../shared/types.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const ui_render = @import("../../ui/render.zig");
const app_render_runtime = @import("app_render_runtime.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const test_builtin_skills = if (@import("builtin").is_test)
    @import("../../builtins/skills.zig")
else
    struct {};

const mcp_unavailable_notice = "MCP servers are unavailable in this host; the embedding app provides MCP tools.";

fn finish_trace_notice(app: anytype, entry_id: u32, tone: types.NoticeTone, body: []const u8) !void {
    const notice: types.SemanticNotice = .{
        .topic = "",
        .tone = tone,
        .body = body,
    };
    if (!try app.replaceDomainNotice(entry_id, notice)) {
        _ = try app.appendDomainNotice(notice);
    }
    app.shell.render_requests.request(.transcript);
}

const TraceReportDisposition = union(enum) {
    copied_file: []const u8,
    copy_failed: []const u8,
    saved: []const u8,
    unavailable,
};

fn format_trace_notice(
    alloc: std.mem.Allocator,
    disposition: TraceReportDisposition,
    crash: ?trace_report.IncludedCrash,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    switch (disposition) {
        .copied_file => try out.writer.writeAll("Trace copied to clipboard. Review and redact it before sharing."),
        .copy_failed => |path| try out.writer.print("Clipboard copy failed. Trace saved at {s}. Review and redact it before sharing.", .{path}),
        .saved => |path| try out.writer.print("Trace saved at {s}. Review and redact it before sharing.", .{path}),
        .unavailable => try out.writer.writeAll("Could not create trace."),
    }
    if (crash) |included| if (disposition != .unavailable) try writeIncludedCrash(&out.writer, included);
    return out.toOwnedSlice();
}

fn writeIncludedCrash(writer: *std.Io.Writer, included: trace_report.IncludedCrash) !void {
    var time_buf: [32]u8 = undefined;
    try writer.print(" Includes the crash report from {s}.", .{try trace_report.formatUtcMinute(&time_buf, included.at_ms)});
}

fn persistUserPreferences(
    app: anytype,
    label: []const u8,
    patch: config_runtime.UserSettingsPatch,
    runtime_changed: bool,
) !void {
    var attempt = config_runtime.attemptUserPreferences(app.alloc, patch);
    defer attempt.deinit(app.alloc);
    switch (attempt) {
        .failure => |failure| try session_commands.reportUserSettingsFailure(
            app,
            label,
            failure.err,
            failure.cleanup,
            runtime_changed,
        ),
        .outcome => |outcome| _ = try session_commands.reportUserSettingsCommit(
            app,
            label,
            patch,
            outcome,
            null,
            true,
        ),
    }
}

fn clearSessionForClearCommand(app: anytype) !void {
    try app.clearSession(agents.screenAgentOf(app));
}

noinline fn parseWorkspaceCommand(rest: []const u8) !?workspace_commands.Action {
    const trimmed = std.mem.trim(u8, rest, " \t");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "list")) return null;
    if (std.mem.eql(u8, trimmed, "clear")) return .clear;
    if (std.mem.startsWith(u8, trimmed, "add") and trimmed.len > "add".len and
        std.ascii.isWhitespace(trimmed["add".len]))
    {
        const path = std.mem.trim(u8, trimmed["add".len..], " \t");
        if (path.len == 0) return error.InvalidWorkspaceCommand;
        return .{ .add = path };
    }
    if (std.mem.startsWith(u8, trimmed, "remove") and trimmed.len > "remove".len and
        std.ascii.isWhitespace(trimmed["remove".len]))
    {
        const path = std.mem.trim(u8, trimmed["remove".len..], " \t");
        if (path.len == 0) return error.InvalidWorkspaceCommand;
        return .{ .remove = path };
    }
    return error.InvalidWorkspaceCommand;
}

noinline fn tryBeginWorkspaceMutation(app: anytype) bool {
    if (agents.screenAgentOf(app).stream.active) return false;
    return agents.screenAgentOf(app).worker.tryHoldTurnStart();
}

fn refreshWorkspaceAvailabilityForList(app: anytype) !void {
    if (!tryBeginWorkspaceMutation(app)) return;
    defer agents.screenAgentOf(app).worker.releaseTurnStartHold();
    if (comptime @hasDecl(@TypeOf(app.*), "refreshWorkspaceAccess")) {
        _ = try app.refreshWorkspaceAccess();
    }
}

fn handleShellCommand(app: anytype, rest: []const u8) !void {
    if (!std.mem.eql(u8, std.mem.trim(u8, rest, " \t"), "reload")) {
        try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = "usage: /shell reload" }, true);
        return;
    }
    shell_snapshot.processOwner().markDirty(.user_reload);
    try app.writeDomainNotice(.{
        .topic = "shell",
        .tone = .neutral,
        .body = "The next command reloads your shell startup files. Remembered command approvals were reset.",
    }, true);
}

fn handleSandboxCommand(app: anytype, rest: []const u8) !void {
    if (!std.mem.eql(u8, std.mem.trim(u8, rest, " \t"), "setup")) {
        try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = "usage: /sandbox setup" }, true);
        return;
    }
    if (comptime host_target.is_wasm) {
        try app.writeDomainNotice(.{ .topic = "sandbox", .tone = .neutral, .body = "Remote commands are not available in this build of fx." }, true);
        return;
    }
    const App = @TypeOf(app.*);
    var settings = (if (comptime @hasField(App, "home_dir"))
        config_runtime.loadProfileSettingsFromHome(app.alloc, app.home_dir, app.workspace_root)
    else
        config_runtime.loadProfileSettings(app.alloc, app.workspace_root)) catch {
        try app.writeDomainNotice(.{
            .topic = "sandbox",
            .tone = .@"error",
            .body = "fx could not read its settings, so /sandbox setup did not run.",
        }, true);
        return;
    };
    defer settings.deinit(app.alloc);
    if (!(settings.experimental_sandbox_execution orelse false)) {
        try app.writeDomainNotice(.{
            .topic = "sandbox",
            .tone = .neutral,
            .body = "Remote commands are off. Turn them on with `fx config set experimental.sandbox_execution true`.",
        }, true);
        return;
    }
    var arena = std.heap.ArenaAllocator.init(app.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const home = if (comptime @hasField(App, "home_dir")) app.home_dir else (io_mod.homeDir() orelse "");
    const fx_home: ?[]const u8 = if (comptime @hasField(App, "sandbox_policy"))
        (if (app.sandbox_policy) |p| p.fx_home else try profile_paths.activeRoot(a, if (home.len > 0) home else null))
    else if (comptime @hasField(App, "home_dir"))
        try std.Io.Dir.path.join(a, &.{ app.home_dir, profile_paths.root_dir_name })
    else
        try profile_paths.activeRoot(a, io_mod.homeDir());
    const last_destination = if (fx_home) |dir|
        try runner.readLastRemote(a, dir, home)
    else
        null;
    const fx_bin = if (comptime @hasField(App, "fx_bin")) app.fx_bin else runner.runningBinaryPath(a);
    const prompt = try runner.setupPrompt(a, .{
        .fx_bin = fx_bin,
        .sandbox_team = settings.sandbox_team,
        .sandbox_project = settings.sandbox_project,
        .last_destination = last_destination,
    });
    try app.submitUserPrompt(prompt);
}

fn handleWorkspaceCommand(app: anytype, rest: []const u8) !void {
    const maybe_action = parseWorkspaceCommand(rest) catch {
        try app.writeDomainNotice(.{
            .topic = "",
            .tone = .@"error",
            .body = "usage: /workspace [add PATH|remove PATH|clear]",
        }, true);
        return;
    };
    const action = maybe_action orelse {
        refreshWorkspaceAvailabilityForList(app) catch |err| {
            const reason = output_contracts.workspaceErrorMessage(err) orelse "workspace refresh failed";
            const message = try app.alloc.print("Workspace refresh rejected: {s}", .{reason});
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{
                .topic = "workspace",
                .tone = .@"error",
                .body = message,
            }, true);
            return;
        };
        return writeWorkspaceSnapshot(app, null);
    };

    if (!tryBeginWorkspaceMutation(app)) {
        try app.writeDomainNotice(.{
            .topic = "workspace",
            .tone = .neutral,
            .body = "Workspace changes are unavailable until the active and queued work finishes.",
        }, true);
        return;
    }
    defer agents.screenAgentOf(app).worker.releaseTurnStartHold();

    var failure_phase: workspace_commands.FailurePhase = .stage;
    var result = workspace_commands.execute(
        app.alloc,
        app.workspace_root,
        app.workspaceAccess(),
        action,
        &failure_phase,
    ) catch |err| {
        const reason = output_contracts.workspaceErrorMessage(err) orelse "workspace update failed";
        const prefix: []const u8 = switch (failure_phase) {
            .stage => "Workspace update rejected",
            .commit => "Workspace settings were not changed",
            .reconcile => "Workspace settings are uncertain and could not be reloaded",
        };
        const message = try app.alloc.print("{s}: {s}", .{ prefix, reason });
        defer app.alloc.free(message);
        try app.writeDomainNotice(.{
            .topic = "workspace",
            .tone = .@"error",
            .body = message,
        }, true);
        return;
    };
    defer result.deinit(app.alloc);

    switch (result) {
        .updated => |*updated| {
            _ = app.installWorkspaceAccess(&updated.access);
            try writeWorkspaceSnapshot(app, updated.mutation);
        },
        .indeterminate => |*reconciliation| {
            const message: []const u8 = switch (reconciliation.*) {
                .intended => |*reconciled| blk: {
                    _ = app.installWorkspaceAccess(reconciled);
                    break :blk "Workspace settings durability is uncertain; reloaded settings match the requested update.";
                },
                .previous => |*reconciled| blk: {
                    _ = app.installWorkspaceAccess(reconciled);
                    break :blk "Workspace settings durability is uncertain; reloaded settings match the previous state, so the update is not active.";
                },
                .unconfirmed => "Workspace settings durability is uncertain; reloaded settings match neither the requested nor previous state, so runtime access is unchanged.",
            };
            try app.writeDomainNotice(.{
                .topic = "workspace",
                .tone = .warning,
                .body = message,
            }, true);
        },
    }
}

fn writeWorkspaceSnapshot(
    app: anytype,
    mutation: ?workspace_commands.Mutation,
) !void {
    var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(app.workspace_root, app.workspaceAccess());
    snapshot.mutation = mutation;
    const body = try snapshot.renderInteractiveBody(app.alloc);
    defer app.alloc.free(body);
    try app.writeDomainNotice(.{
        .topic = "workspace",
        .tone = .neutral,
        .body = body,
    }, true);
}

fn requestResumeExit(app: anytype) void {
    const App = @TypeOf(app.*);
    app_session_runtime.Runtime(App).requestResumeHandoff(agents.screenAgentOf(app));
    app.should_exit = true;
}

pub fn Handlers(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn route(app: *App, cmd: []const u8) !void {
            const handlers = commandHandlers(app);
            try command_router.route(app.slashRegistry(), &handlers, cmd);
        }

        pub fn commandHandlers(app: *App) command_router.CommandHandlers {
            return .{
                .ctx = @ptrCast(app),
                .quit = commandQuit,
                .clear_screen = commandClearScreen,
                .new_session = commandNewSession,
                .launch_instance = commandLaunchInstance,
                .close_instance = commandCloseInstance,
                .show_agents = commandShowAgents,
                .reset_session = commandResetSession,
                .resume_session = commandResumeSession,
                .fork_session = commandForkSession,

                .show_help = commandShowHelp,
                .login = commandLogin,
                .logout = commandLogout,
                .provider = commandProvider,
                .show_status = commandShowStatus,
                .attach_image = commandAttachImage,
                .manage_images = commandManageImages,
                .handle_model = commandHandleModel,
                .handle_effort = commandHandleEffort,
                .handle_permissions = commandHandlePermissions,
                .handle_allowlist = commandHandleAllowlist,
                .show_stats = commandShowStats,
                .show_usage = commandShowUsage,
                .undo_last = commandUndoLast,
                .handle_mcp = commandHandleMcp,
                .handle_hook = commandHandleHook,
                .trust = commandTrustFolder,
                .handle_mods = commandHandleMods,
                .handle_skills = commandHandleSkills,
                .copy_last = commandCopyLast,
                .submit_feedback = commandSubmitFeedback,
                .create_trace = commandCreateTrace,
                .compact_history = commandCompactHistory,
                .handle_settings = commandHandleSettings,
                .show_credits = commandShowCredits,
                .paste_clipboard = commandPasteClipboard,
                .handle_fast = commandHandleFast,
                .handle_ultrafast = commandHandleUltrafast,
                .handle_statusline = commandHandleStatusline,
                .rename_session = commandRenameSession,
                .handle_notifications = commandHandleNotifications,
                .handle_theme = commandHandleTheme,
                .handle_workspace = commandHandleWorkspace,
                .handle_shell = commandHandleShell,
                .handle_sandbox = commandHandleSandbox,
                .show_version = commandShowVersion,
                .unknown = commandUnknown,
            };
        }

        pub fn collectHookGateFacts(app: *App) !void {
            if (comptime !@hasField(App, "hook_gate")) return;
            var taken = app.hook_gate.take() orelse return;
            defer taken.deinit();
            switch (taken.change) {
                .permission_mode => try app_permission_runtime.Runtime(App).finishGatedChange(app, &taken),
                .setting => try finishGatedSetting(app, &taken),
                .model => try session_commands.Commands(App).finishGatedModelChange(app, &taken),
                .model_switched => session_commands.Commands(App).finishObservedSwitch(app, &taken),
            }
            app.shell.render_requests.request(.footer);
        }

        pub fn collectHookVerbFacts(app: *App) !void {
            if (comptime !@hasField(App, "hook_job")) return;
            const output = app.hook_job.finished() orelse return;
            defer app.hook_job.finish();
            if (!output.cancelled) try writeHookNotices(app, output.out, .neutral);
            try writeHookNotices(app, output.err, .warning);
            if (output.cancelled) {
                try app.writeDomainNotice(.{ .topic = "hook", .tone = .warning, .body = "/hook test was cancelled. Its hooks were stopped." }, true);
            }
            app.shell.render_requests.request(.footer);
        }

        pub fn collectFolderTrustFacts(app: *App) !void {
            if (comptime !@hasField(App, "folder_trust")) return;
            if (try app_folder_trust_runtime.collect(app, &app.folder_trust)) app.shell.render_requests.request(.footer);
        }

        pub fn collectMcpHostFacts(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasDecl(App, "takeMcpHostNotices")) return;
            app.applyMcpHostReload(agent);
            if (comptime runtime_profile.allows(App, .mcp) and @hasDecl(App, "takeStartupTrustNotice")) {
                if (try app.takeStartupTrustNotice()) |notice| {
                    try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = notice }, true);
                }
            }
            const notices = app.takeMcpHostNotices();
            defer {
                for (notices) |n| std.heap.c_allocator.free(n.text);
                std.heap.c_allocator.free(notices);
            }
            for (notices) |n| try app.writeDomainNotice(.{ .topic = "mcp", .tone = if (n.warning) .warning else .neutral, .body = n.text }, true);
            app.refreshMcpCompletion();
            app.refreshMcpHostMenu();
            app.refreshMcpHostStatus();
        }

        pub fn collectModFacts(app: *App) !void {
            if (comptime !@hasDecl(App, "takeModNotices")) return;
            const notices = app.takeModNotices();
            defer {
                for (notices) |n| std.heap.c_allocator.free(n.text);
                std.heap.c_allocator.free(notices);
            }
            for (notices) |n| try app.writeDomainNotice(.{ .topic = "mods", .tone = if (n.warning) .warning else .neutral, .body = n.text }, true);
            if (comptime @hasDecl(App, "takeModSkillsRefresh") and @hasDecl(App, "requestSkillsRefresh")) {
                if (app.takeModSkillsRefresh()) {
                    _ = app.requestSkillsRefresh() catch |err| {
                        debug_trace.logf("mods", "skills_refresh_failed err={s}", .{@errorName(err)});
                    };
                }
            }
            if (comptime @hasDecl(App, "takeModMcpReload") and @hasDecl(App, "requestMcpHostReload")) {
                if (app.takeModMcpReload()) {
                    app.requestMcpHostReload();
                }
            }
        }

        pub fn collectShellSnapshotFacts(app: *App) !void {
            var buffer: [shell_snapshot.max_notice_bytes]u8 = undefined;
            const notice = shell_snapshot.processOwner().takeUiNotice(&buffer) orelse return;
            try app.writeDomainNotice(.{ .topic = "shell", .tone = .warning, .body = notice }, true);
        }

        fn handleFeedback(app: *App) !void {
            try app.flushBeforeBlockingExternalWork();
            const opened = if (comptime @hasDecl(App, "urlOpener"))
                app.urlOpener().open(app.alloc, feedback_runtime.url) catch false
            else
                false;
            if (opened) {
                try app.writeDomainNotice(.{
                    .topic = "",
                    .tone = .neutral,
                    .body = "Opened https://fx.sh/feedback.",
                }, true);
                return;
            }
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "Could not open https://fx.sh/feedback. Open it manually.",
            }, true);
        }

        fn handleTraceReport(app: *App) !void {
            const progress_entry_id = try app.appendReplaceableDomainNotice(.{
                .topic = "",
                .tone = .neutral,
                .body = "Preparing trace...",
            });
            app.shell.render_requests.request(.transcript);
            try app.flushBeforeBlockingExternalWork();

            const built = trace_report.build(app) catch {
                try finish_trace_notice(app, progress_entry_id, .@"error", "Failed to build trace.");
                return;
            };
            defer app.alloc.free(built.bytes);

            const builtin = @import("builtin");
            const report_path: ?[]u8 = trace_report.writeFile(app.alloc, built.bytes) catch null;
            defer if (report_path) |path| app.alloc.free(path);
            const disposition: TraceReportDisposition = if (report_path) |path| blk: {
                const copied = if (comptime @hasDecl(App, "clipboard"))
                    app.clipboard().copy_file(app.alloc, path) catch false
                else
                    false;
                if (copied) break :blk .{ .copied_file = path };
                if (builtin.target.os.tag == .macos) break :blk .{ .copy_failed = path };
                break :blk .{ .saved = path };
            } else blk: {
                break :blk .unavailable;
            };
            const body = try format_trace_notice(app.alloc, disposition, built.crash);
            defer app.alloc.free(body);
            const tone: types.NoticeTone = switch (disposition) {
                .copied_file, .saved => .neutral,
                .copy_failed, .unavailable => .@"error",
            };
            try finish_trace_notice(app, progress_entry_id, tone, body);
        }

        fn commandQuit(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            requestResumeExit(app);
        }

        fn commandClearScreen(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try clearSessionForClearCommand(app);
        }

        fn commandResetSession(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try app.resetSession(agents.screenAgentOf(app));
        }

        fn commandNewSession(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try app.newSession(agents.screenAgentOf(app));
        }

        fn commandLaunchInstance(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(App, "launchInstance")) return;
            const name = std.mem.trim(u8, rest, " \t\r\n");
            try app.launchInstance(if (name.len == 0) null else name);
        }

        fn commandCloseInstance(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(App, "closeInstanceOnScreen")) return;
            try app.closeInstanceOnScreen();
        }

        fn commandShowAgents(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(App, "openAgentsMenu")) return;
            try app.openAgentsMenu();
        }

        fn commandResumeSession(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                try app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .warning,
                    .body = "Session resume is owned by the embedding SDK for this host.",
                }, true);
                return;
            }
            closeFooterMenus(app);
            try app_session_runtime.Runtime(App).openSessionPicker(app, agents.screenAgentOf(app));
        }

        fn commandForkSession(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                try app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .warning,
                    .body = "Session forking is owned by the embedding SDK for this host.",
                }, true);
                return;
            }
            closeFooterMenus(app);
            try app_session_runtime.Runtime(App).openForkMenu(app, agents.screenAgentOf(app));
        }

        fn commandRenameSession(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleRenameCommand(app, rest);
        }

        fn commandShowHelp(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            closeFooterMenus(app);
            if (comptime @hasDecl(@TypeOf(app.input_runtime), "openHelpMenu")) {
                app.input_runtime.openHelpMenu();
            } else {
                app.input_runtime.help_menu.open();
            }
            app.shell.render_requests.request(.footer);
        }

        fn commandLogin(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasDecl(App, "runLoginCommand")) {
                try app.runLoginCommand(agents.screenAgentOf(app));
            } else {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "login is not available in this runtime",
                }, true);
            }
        }

        fn commandLogout(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasDecl(App, "runLogoutCommand")) {
                try app.runLogoutCommand(agents.screenAgentOf(app), rest);
            } else {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "logout is not available in this runtime",
                }, true);
            }
        }

        fn commandProvider(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasDecl(App, "runProviderCommand")) {
                try app.runProviderCommand(agents.screenAgentOf(app));
            } else {
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = "provider selection is not available in this runtime",
                }, true);
            }
        }

        fn commandShowStatus(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            openInfoPanel(app, try session_commands.Commands(App).openStatusSnapshot(app, agents.screenAgentOf(app)));
        }

        fn openInfoPanel(app: *App, snapshot: info_panel.Snapshot) void {
            closeFooterMenus(app);
            app.input_runtime.info_panel.open(snapshot);
            app.shell.render_requests.request(.footer);
        }

        pub fn collectHeldModelQueryFacts(app: *App, agent: *AppAgent) !bool {
            if (!app.model_cache.holdsModelQuery()) return false;
            if (app.model_cache.heldModelQueryIsStale()) {
                const query = app.model_cache.takeHeldModelQuery() orelse return false;
                defer app.alloc.free(query);
                try session_commands.Commands(App).dropStaleHeldModelQuery(app, query);
                return true;
            }
            if (app.isModelCacheLoading()) return false;
            const query = app.model_cache.takeHeldModelQuery() orelse return false;
            defer app.alloc.free(query);
            try session_commands.Commands(App).applyHeldModelQuery(app, agent, query);
            return true;
        }

        pub fn collectInfoPanelFacts(app: *App) !bool {
            const panel = &app.input_runtime.info_panel;
            if (!panel.active) return false;
            const shown = if (panel.snapshot) |*snapshot| snapshot else return false;
            const agent = agents.screenAgentOf(app);
            const next = (switch (shown.kind()) {
                .status => try session_commands.Commands(App).refreshedStatusSnapshot(app, agent, shown),
                .permissions => try session_commands.Commands(App).refreshedPermissionsSnapshot(app, agent, shown),
            }) orelse return false;
            panel.replace(next);
            return true;
        }

        fn commandAttachImage(ctx: *anyopaque, path: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try image_commands.Commands(App).attachPath(app, path);
        }

        fn commandManageImages(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try image_commands.Commands(App).managePending(app, agents.screenAgentOf(app), rest);
        }

        fn commandHandleModel(ctx: *anyopaque, query: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try session_commands.Commands(App).handleModel(app, agents.screenAgentOf(app), query);
        }

        fn commandHandleEffort(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            const agent = agents.screenAgentOf(app);
            switch (try session_commands.Commands(App).handleEffort(app, agent, rest)) {
                .done => {},
                .open_menu => |capabilities| {
                    closeFooterMenus(app);
                    try app.input_runtime.openEffortMenu(app.alloc, provider_runtime.modelOf(app, agent), capabilities, agent.effort);
                    app.shell.render_requests.request(.footer);
                },
            }
        }

        fn commandHandlePermissions(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            const agent = agents.screenAgentOf(app);
            if (std.mem.trim(u8, rest, " \t").len == 0) {
                openInfoPanel(app, try session_commands.Commands(App).openPermissionsSnapshot(app, agent));
                return;
            }
            if (try handlePermissionRuleManagement(app, agent, rest)) return;
            try session_commands.Commands(App).handlePermissions(app, agent, rest);
        }

        fn handlePermissionRuleManagement(app: *App, agent: *AppAgent, rest: []const u8) !bool {
            if (comptime !agents.hasAgentField(App, "approval_prompt") or
                !agents.hasAgentField(App, "session_persistence") or
                !@hasDecl(App, "preparePermissionStateAction"))
            {
                return false;
            } else {
                const trimmed = std.mem.trim(u8, rest, " \t");
                const action = splitPermissionWord(trimmed) orelse return false;
                const remember = std.ascii.eqlIgnoreCase(action.word, "remember");
                const revoke = std.ascii.eqlIgnoreCase(action.word, "revoke");
                if (!remember and !revoke) return false;
                debug_trace.logf("permission", "event=rule_management_begin action={s}", .{action.word});
                if (app_session_runtime.Runtime(App).activeSessionId(agent) == null) {
                    try writePermissionManagementNotice(
                        app,
                        .@"error",
                        "saved-session permission rules require an active saved session",
                    );
                    return true;
                }
                debug_trace.logf("permission", "event=rule_management_session_ready", .{});
                if (agent.approval_prompt.isActive()) {
                    try writePermissionManagementNotice(
                        app,
                        .warning,
                        "finish the active permission prompt before managing saved-session rules",
                    );
                    return true;
                }

                debug_trace.logf("permission", "event=rule_management_snapshot_start", .{});
                var snapshot = try agent.session.snapshotPermissionState(app.alloc);
                defer snapshot.deinit(app.alloc);
                debug_trace.logf("permission", "event=rule_management_snapshot_done rules={d}", .{snapshot.rules.items.len});
                if (remember) {
                    const decision_word = splitPermissionWord(action.rest) orelse {
                        try writePermissionManagementUsage(app);
                        return true;
                    };
                    const decision: session_permission_state.Decision =
                        if (std.ascii.eqlIgnoreCase(decision_word.word, "allow"))
                            .allow
                        else if (std.ascii.eqlIgnoreCase(decision_word.word, "deny"))
                            .deny
                        else {
                            try writePermissionManagementUsage(app);
                            return true;
                        };
                    const tool_word = splitPermissionWord(decision_word.rest) orelse {
                        try writePermissionManagementUsage(app);
                        return true;
                    };
                    if (tool_word.rest.len == 0) {
                        try writePermissionManagementUsage(app);
                        return true;
                    }
                    var arena_state = std.heap.ArenaAllocator.init(app.alloc);
                    defer arena_state.deinit();
                    debug_trace.logf("permission", "event=rule_management_prepare_start tool={s}", .{tool_word.word});
                    const prepared = app.preparePermissionStateAction(
                        agent,
                        arena_state.allocator(),
                        .{
                            .id = "permission-rule-management",
                            .name = tool_word.word,
                            .arguments_json = tool_word.rest,
                        },
                    ) catch {
                        try writePermissionManagementNotice(
                            app,
                            .@"error",
                            "could not prepare that exact permission action without executing it",
                        );
                        return true;
                    };
                    debug_trace.logf("permission", "event=rule_management_prepare_done kind={s}", .{@tagName(prepared.key.kind)});
                    const existing = session_permission_state.ruleForKey(
                        snapshot,
                        prepared.key,
                    );
                    try agent.approval_prompt.syncRuleManagement(
                        app.alloc,
                        .{
                            .id = debug_trace.nextStepId(),
                            .label = if (decision == .allow)
                                "Remember allow for this saved session"
                            else
                                "Remember deny for this saved session",
                            .explanation = if (existing == null)
                                "Confirm this exact saved-session permission rule. The action will not run."
                            else
                                "Confirm replacement of the existing exact saved-session rule. The action will not run.",
                            .command = prepared.display_identity,
                            .amendment_allowed = false,
                            .confirmation_only = true,
                        },
                        .{ .set = .{
                            .key = prepared.key,
                            .display_identity = prepared.display_identity,
                            .decision = decision,
                            .expected_generation = if (existing) |rule|
                                rule.generation
                            else
                                null,
                        } },
                    );
                    debug_trace.logf("permission", "event=rule_management_prompt_published", .{});
                    app.shell.render_requests.request(.footer);
                    return true;
                }

                const id_word = splitPermissionWord(action.rest) orelse {
                    try writePermissionManagementUsage(app);
                    return true;
                };
                if (id_word.rest.len != 0) {
                    try writePermissionManagementUsage(app);
                    return true;
                }
                const raw_id = std.fmt.parseUnsigned(u64, id_word.word, 10) catch {
                    try writePermissionManagementUsage(app);
                    return true;
                };
                const rule = session_permission_state.ruleForId(
                    snapshot,
                    .{ .value = raw_id },
                ) orelse {
                    try writePermissionManagementNotice(
                        app,
                        .warning,
                        "saved-session permission rule not found",
                    );
                    return true;
                };
                try agent.approval_prompt.syncRuleManagement(
                    app.alloc,
                    .{
                        .id = debug_trace.nextStepId(),
                        .label = "Revoke saved-session permission rule",
                        .explanation = "Confirm revocation of this stored rule. No current action will be prepared or run.",
                        .command = rule.display_identity,
                        .amendment_allowed = false,
                        .confirmation_only = true,
                    },
                    .{ .revoke = .{
                        .id = rule.id,
                        .expected_generation = rule.generation,
                    } },
                );
                app.shell.render_requests.request(.footer);
                return true;
            }
        }

        const PermissionWord = struct {
            word: []const u8,
            rest: []const u8,
        };

        fn splitPermissionWord(value: []const u8) ?PermissionWord {
            const trimmed = std.mem.trim(u8, value, " \t");
            if (trimmed.len == 0) return null;
            const end = std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len;
            return .{
                .word = trimmed[0..end],
                .rest = std.mem.trim(u8, trimmed[end..], " \t"),
            };
        }

        fn writePermissionManagementUsage(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /permissions remember <allow|deny> <tool-name> <arguments-json>\n       /permissions revoke <rule-id>",
            }, true);
        }

        fn writePermissionManagementNotice(
            app: *App,
            tone: types.NoticeTone,
            body: []const u8,
        ) !void {
            try app.writeDomainNotice(.{
                .topic = "permissions",
                .tone = tone,
                .body = body,
            }, true);
        }

        fn commandHandleAllowlist(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try session_commands.Commands(App).handleAllowlist(app, agents.screenAgentOf(app), rest);
        }

        fn commandShowStats(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            var buf: [256]u8 = undefined;
            const body = try std.mem.print(
                &buf,
                "ansi_bytes={d}, redraws={d}, debounced_resizes={d}, footer_updates={d}, stream_chunks={d}",
                .{ app.metrics.ansi_bytes, app.metrics.full_redraws, app.metrics.debounced_resizes, app.metrics.footer_line_updates, app.metrics.stream_chunks },
            );
            try app.writeDomainNotice(.{
                .topic = "stats",
                .tone = .neutral,
                .body = body,
            }, true);
        }

        pub fn commandShowUsage(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasField(App, "usage_dashboard")) {
                try app.writeDomainNotice(.{
                    .topic = "usage",
                    .tone = .neutral,
                    .body = "Usage is not available in this host.",
                }, true);
                return;
            }
            const had_active_usage = app.input_runtime.usage_menu.active;
            if (had_active_usage) {
                app.shell.render_requests.request(.footer);
                return;
            }
            closeFooterMenus(app);
            if (comptime @hasDecl(@TypeOf(app.input_runtime), "stashUsageDraft")) {
                app.input_runtime.stashUsageDraft();
            }
            errdefer if (comptime @hasDecl(@TypeOf(app.input_runtime), "restoreUsageDraft")) {
                _ = app.input_runtime.restoreUsageDraft(app.alloc);
            };
            var label_buf: usage_host.LabelBuffer = undefined;
            if (usage_host.credential(&app.auth, &label_buf)) |credential| {
                app.usage_dashboard.open(credential);
            } else {
                app.usage_dashboard.openUnavailable(usage_host.missingReason(&app.auth));
            }
            try installUsageSnapshot(app);
        }

        pub fn refreshUsageMenu(app: *App, period: usage.Period) !void {
            if (comptime !@hasField(App, "usage_dashboard")) return;
            if (app.input_runtime.usage_menu.setPeriod(period)) app.shell.render_requests.request(.footer);
        }

        pub fn reloadUsageMenu(app: *App, period: usage.Period) !void {
            if (comptime !@hasField(App, "usage_dashboard")) return;
            _ = period;
            _ = app.usage_dashboard.refresh();
            try installUsageSnapshot(app);
        }

        pub fn collectUsageDashboardFacts(app: *App) !bool {
            if (comptime !@hasField(App, "usage_dashboard")) return false;
            const menu = &app.input_runtime.usage_menu;
            if (!menu.active) return false;
            app.usage_dashboard.tick();
            const changed = app.usage_dashboard.generationCount() != menu.generation;
            const shown_minute = if (menu.snapshot) |*s| @divFloor(s.now_ms, std.time.ms_per_min) else 0;
            const minute_turned = @divFloor(app.usage_dashboard.nowMs(), std.time.ms_per_min) != shown_minute;
            if (!changed and !minute_turned) return false;
            try installUsageSnapshot(app);
            return true;
        }

        pub fn closeUsageMenu(app: *App, reason: []const u8) void {
            const closed = if (comptime @hasDecl(@TypeOf(app.input_runtime), "closeUsageMenuClearingQuery"))
                app.input_runtime.closeUsageMenuClearingQuery(app.alloc, reason)
            else blk: {
                const was_active = app.input_runtime.usage_menu.active;
                app.input_runtime.usage_menu.close();
                break :blk was_active;
            };
            if (!closed) return;
            if (comptime @hasField(App, "usage_dashboard")) app.usage_dashboard.close();
            app.shell.render_requests.request(.footer);
        }

        fn installUsageSnapshot(app: *App) !void {
            const generation = app.usage_dashboard.generationCount();
            const snapshot = try app.usage_dashboard.snapshot(app.alloc);
            const menu = &app.input_runtime.usage_menu;
            const query = if (comptime @hasField(@TypeOf(app.input_runtime), "edit_state"))
                app.input_runtime.edit_state.input.items
            else
                "";
            if (menu.active) menu.replace(snapshot, generation, query) else menu.open(snapshot, generation);
            app.shell.render_requests.request(.footer);
        }

        fn commandUndoLast(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            const result = agents.screenAgentOf(app).change_tracker.undoLast(std.heap.c_allocator);
            const msg = switch (result) {
                .restored => |path| blk: {
                    var display_path = try text_utils.encodeTerminalSafe(
                        app.alloc,
                        path,
                        std.Io.Dir.max_path_bytes,
                    );
                    defer display_path.deinit(app.alloc);
                    break :blk try app.alloc.print("Restored {s}", .{display_path.bytes});
                },
                .deleted => |path| blk: {
                    var display_path = try text_utils.encodeTerminalSafe(
                        app.alloc,
                        path,
                        std.Io.Dir.max_path_bytes,
                    );
                    defer display_path.deinit(app.alloc);
                    break :blk try app.alloc.print("Deleted {s} (was newly created)", .{display_path.bytes});
                },
                .unavailable => |path| blk: {
                    var display_path = try text_utils.encodeTerminalSafe(
                        app.alloc,
                        path,
                        std.Io.Dir.max_path_bytes,
                    );
                    defer display_path.deinit(app.alloc);
                    break :blk try app.alloc.print(
                        "Could not undo {s}",
                        .{display_path.bytes},
                    );
                },
                .empty => try app.alloc.dupe(u8, "Nothing to undo."),
            };
            defer app.alloc.free(msg);
            switch (result) {
                .restored => |path| std.heap.c_allocator.free(path),
                .deleted => |path| std.heap.c_allocator.free(path),
                .unavailable => |path| std.heap.c_allocator.free(path),
                .empty => {},
            }
            try app.writeDomainNotice(.{
                .topic = "undo",
                .tone = .neutral,
                .body = msg,
            }, true);
        }

        fn commandHandleHook(ctx: *anyopaque, rest: []const u8) !void {
            if (comptime !@hasField(App, "user_hooks")) return;
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .hooks)) {
                try app.writeDomainNotice(.{
                    .topic = "hook",
                    .tone = .warning,
                    .body = "Hooks are unavailable in this host.",
                }, true);
                return;
            }
            try runHookVerbs(app, rest);
        }

        fn runHookVerbs(app: *App, rest: []const u8) !void {
            const alloc = app.alloc;
            var argv = command_lex.tokenize_argv(alloc, rest) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    try app.writeDomainNotice(.{
                        .topic = "hook",
                        .tone = .warning,
                        .body = "/hook: that command line has an unmatched quote or a character fx doesn't take here.",
                    }, true);
                    return;
                },
            };
            defer argv.deinit(alloc);
            const words = try alloc.alloc([:0]const u8, argv.tokens.len);
            defer alloc.free(words);
            var copied: usize = 0;
            defer for (words[0..copied]) |word| alloc.free(word);
            for (argv.tokens, words) |token, *word| {
                const copy = try alloc.allocSentinel(u8, token.value.len, 0);
                @memcpy(copy, token.value);
                word.* = copy;
                copied += 1;
            }
            const list_words = [_][:0]const u8{"list"};
            const run_words: []const [:0]const u8 = if (words.len == 0) &list_words else words;

            if (app.hook_job.running()) {
                const body = if (app.hook_job.cancelable())
                    "/hook test is still running. Press Esc twice to stop it."
                else
                    "A /hook command is still running. Wait for it to finish.";
                try app.writeDomainNotice(.{ .topic = "hook", .tone = .warning, .body = body }, true);
                return;
            }
            try app.hook_job.start(io_mod.homeDir(), app.workspace_root, hooksEnabled(app), run_words);
            app.shell.render_requests.request(.footer);
        }

        fn hooksEnabled(app: *App) bool {
            if (app.user_hooks) |*hooks_runtime| return hooks_runtime.enabled;
            return false;
        }

        fn writeHookNotices(app: *App, text: []const u8, tone: types.NoticeTone) !void {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                try app.writeDomainNotice(.{ .topic = "hook", .tone = tone, .body = line }, true);
            }
        }

        fn commandHandleMcp(ctx: *anyopaque, rest: []const u8) !void {
            if (comptime !@hasDecl(App, "runMcpVerbs")) return;
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .mcp)) {
                try app.writeDomainNotice(.{
                    .topic = "mcp",
                    .tone = .warning,
                    .body = mcp_unavailable_notice,
                }, true);
                return;
            }
            if (rest.len > 0) return app.runMcpVerbs(rest);
            closeFooterMenus(app);
            app.openMcpHostMenu();
            app.shell.render_requests.request(.footer);
        }

        fn commandTrustFolder(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .mcp)) {
                try app.writeDomainNotice(.{
                    .topic = "mcp",
                    .tone = .warning,
                    .body = mcp_unavailable_notice,
                }, true);
                return;
            }
            if (comptime !@hasField(App, "mcp")) return;
            if (comptime !@hasField(App, "folder_trust")) return;
            try app_folder_trust_runtime.run(app, &app.folder_trust, rest, hooksEnabled(app));
            app.shell.render_requests.request(.footer);
        }

        fn commandHandleMods(ctx: *anyopaque, rest: []const u8) !void {
            if (comptime !@hasDecl(App, "runModVerbs")) return;
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .mods)) {
                try app.writeDomainNotice(.{
                    .topic = "mods",
                    .tone = .warning,
                    .body = "Mods are unavailable in this host because filesystem access is not provided.",
                }, true);
                return;
            }
            return app.runModVerbs(rest);
        }

        noinline fn commandHandleSkills(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !runtime_profile.allows(App, .skills)) {
                try app.writeDomainNotice(.{
                    .topic = "skills",
                    .tone = .warning,
                    .body = "Skills are unavailable in this host because filesystem access is not provided.",
                }, true);
                return;
            }
            const provider = app.skillsCommandProvider();
            const command = provider.parseCommand(rest);

            if (comptime @hasDecl(App, "requestSkillsRefresh")) switch (command) {
                .list => {
                    const generation = try app.requestSkillsRefresh();
                    try app.skills.queueRefreshAction(app.alloc, generation, .list);
                    try collectSkillsRefreshFacts(app, agents.screenAgentOf(app));
                    return;
                },
                .show => |name| {
                    const generation = try app.requestSkillsRefresh();
                    try app.skills.queueRefreshAction(
                        app.alloc,
                        generation,
                        .{ .show = name },
                    );
                    try collectSkillsRefreshFacts(app, agents.screenAgentOf(app));
                    return;
                },
                .install, .create, .remove, .path, .usage => {},
            };
            try executeSkillsCommand(app, agents.screenAgentOf(app), provider, command);
            try collectSkillsRefreshFacts(app, agents.screenAgentOf(app));
        }

        pub fn collectSkillsRefreshFacts(app: *App, agent: *AppAgent) !void {
            var ready = app.skills.takeReadyRefreshAction() orelse return;
            defer ready.deinit(app.alloc);
            if (!ready.succeeded) {
                try app.writeDomainNotice(.{
                    .topic = "skills",
                    .tone = .@"error",
                    .body = if (ready.action == .startup_notice)
                        "Skills could not be loaded. Run /skills to try again."
                    else
                        "Skills could not be refreshed. The previous catalog was not shown as current.",
                }, true);
                return;
            }
            switch (ready.action) {
                .startup_notice => try app_bootstrap_runtime.Runtime(App).writeSkillDiagnosticsNotice(app, agent),
                .list => try executeSkillsCommand(
                    app,
                    agent,
                    app.skillsCommandProvider(),
                    .list,
                ),
                .show => |name| try executeSkillsCommand(
                    app,
                    agent,
                    app.skillsCommandProvider(),
                    .{ .show = name },
                ),
                .notice => |body| try app.writeDomainNotice(.{
                    .topic = noticeTopicForBody("skills", body),
                    .tone = .neutral,
                    .body = body,
                }, true),
            }
        }

        fn executeSkillsCommand(
            app: *App,
            agent: *AppAgent,
            provider: skill_commands.Provider,
            command: skill_commands.Command,
        ) !void {
            try writeSkillDiagnosticNotice(app, agent);

            switch (command) {
                .install => |install| {
                    const install_notice = try app.alloc.print("Installing from {s}...", .{install.source});
                    defer app.alloc.free(install_notice);
                    try app.writeDomainNotice(.{
                        .topic = "skills",
                        .tone = .neutral,
                        .body = install_notice,
                    }, true);
                },
                .show => |name| switch (skill_runtime.resolveSkill(app.skills.items, name, null)) {
                    .ambiguous_name => {
                        closeFooterMenus(app);
                        try app.input_runtime.textReplacementState().replace(app.alloc, name);
                        app.skills.openMenuWithQuery(.command, null, name);
                        app.shell.render_requests.request(.footer);
                        return;
                    },
                    .found, .not_found, .name_location_mismatch => {},
                },
                else => {},
            }

            var result = try provider.executeCommand(app.alloc, command, .{
                .skills_dir = app.skills.dir,
                .find_ctx = @ptrCast(app),
                .find_skill = findSkillForProvider,
            });
            defer result.deinit(app.alloc);

            try applySkillsCommandResult(app, &result);
        }

        fn noticeTopicForBody(comptime default: []const u8, body: []const u8) []const u8 {
            return if (std.mem.startsWith(u8, body, "usage:")) "" else default;
        }

        fn findSkillForProvider(ctx: *anyopaque, name: []const u8) ?skill_commands.SkillInfo {
            const app: *App = @ptrCast(@alignCast(ctx));
            var fallback: ?skill_runtime.Skill = null;
            for (app.skills.items) |skill| {
                if (!std.mem.eql(u8, skill.name, name)) continue;
                if (skill_runtime.isManagedInstallSkill(skill)) return skillInfoForProvider(skill);
                if (fallback == null) fallback = skill;
            }
            const skill = fallback orelse return null;
            return skillInfoForProvider(skill);
        }

        fn skillInfoForProvider(skill: skill_runtime.Skill) skill_commands.SkillInfo {
            return .{
                .path = skill.path,
                .source_label = skill.mod_label orelse skill_runtime.skillSourceLabel(skill.source),
                .managed_install = skill_runtime.isManagedInstallSkill(skill),
            };
        }

        fn writeSkillDiagnosticNotice(app: *App, agent: *AppAgent) !void {
            if (app.skills.diagnostics.len == 0) return;

            var out: std.Io.Writer.Allocating = .init(app.alloc);
            defer out.deinit();
            try skill_runtime.writeDiagnosticSummary(app.alloc, &out.writer, app.skills.diagnostics);
            const body = try out.toOwnedSlice();
            defer app.alloc.free(body);
            if (comptime agents.hasAgentField(App, "session") and @hasDecl(@TypeOf(agent.session), "claimContextNotice")) {
                _ = try agent.session.claimContextNotice(app.alloc, body);
            }
            try app.writeDomainNotice(.{
                .topic = "skills",
                .tone = .warning,
                .body = body,
                .visibility = .full_only,
            }, true);
        }

        fn applySkillsCommandResult(app: *App, result: *const skill_commands.CommandResult) !void {
            switch (result.*) {
                .open_menu => {
                    closeFooterMenus(app);
                    app.skills.openMenu();
                    app.shell.render_requests.request(.footer);
                },
                .focus_menu => |name| {
                    closeFooterMenus(app);
                    if (app.skills.openMenuFocusedByName(name)) {
                        app.shell.render_requests.request(.footer);
                    }
                },
                .notice => |notice| {
                    if (notice.reload and comptime @hasDecl(App, "requestSkillsRefresh")) {
                        try queueSkillsNoticeAfterRefresh(app, notice.text);
                    } else {
                        try app.writeDomainNotice(.{
                            .topic = noticeTopicForBody("skills", notice.text),
                            .tone = .neutral,
                            .body = notice.text,
                        }, true);
                    }
                },
                .installed => |install_result| {
                    var installed_notice: std.Io.Writer.Allocating = .init(app.alloc);
                    defer installed_notice.deinit();

                    for (install_result.installed.items) |name| {
                        try installed_notice.writer.print("Installed: {s}\n", .{name});
                    }

                    const msg = try installed_notice.toOwnedSlice();
                    defer app.alloc.free(msg);
                    if (comptime @hasDecl(App, "requestSkillsRefresh")) {
                        try queueSkillsNoticeAfterRefresh(
                            app,
                            std.mem.trimEnd(u8, msg, "\n"),
                        );
                    } else {
                        try app.writeDomainNotice(.{
                            .topic = "skills",
                            .tone = .neutral,
                            .body = std.mem.trimEnd(u8, msg, "\n"),
                        }, true);
                    }
                },
            }
        }

        fn queueSkillsNoticeAfterRefresh(app: *App, body: []const u8) !void {
            const generation = try app.requestSkillsRefresh();
            try app.skills.queueRefreshAction(
                app.alloc,
                generation,
                .{ .notice = body },
            );
        }

        noinline fn closeHelpMenuIfPresent(app: *App) void {
            if (comptime @hasField(App, "input_runtime")) {
                if (comptime @hasDecl(@TypeOf(app.input_runtime), "closeHelpMenu")) {
                    _ = app.input_runtime.closeHelpMenu(app.alloc, "menu_replaced");
                } else if (comptime @hasField(@TypeOf(app.input_runtime), "help_menu")) {
                    app.input_runtime.help_menu.close();
                }
            }
        }

        pub fn closeFooterMenus(app: *App) void {
            const agent = if (comptime agents.hasAgentField(App, "session_persistence")) agents.screenAgentOf(app) else {};
            _ = closeQueryMenus(app, agent, "menu_replaced");
            if (comptime @hasField(App, "skills")) app.skills.closeMenu();
            closeHelpMenuIfPresent(app);
            closeInlineCommandMenusIfPresent(app);
        }

        fn giveBackModelPickerDraft(app: *App, reason: []const u8) bool {
            if (comptime !@hasField(App, "input_runtime") or
                !@hasField(@TypeOf(app.input_runtime), "model_picker_draft")) return false;
            const picker = app.input_runtime.modelPickerHoldingDraft() orelse return false;
            const query_bytes = app.input_runtime.edit_state.input.items.len;
            if (query_bytes > 0) {
                debug_trace.logf("input", "model picker closed and its query cleared reason={s} picker={t} query_bytes={d}", .{ reason, picker, query_bytes });
            }
            if (comptime @hasField(App, "model_choice_target")) {
                if (picker == .agent_choice) app.model_choice_target = null;
            }
            return app.input_runtime.giveBackModelPickerDraft(app.alloc);
        }

        const QueryMenu = enum { settings, model, mcp, skills, sessions };

        pub fn closeQueryMenus(app: *App, agent: anytype, reason: []const u8) bool {
            var closed: [std.enums.values(QueryMenu).len]QueryMenu = undefined;
            var closed_count: usize = 0;
            if (comptime @hasField(App, "input_runtime") and @hasField(@TypeOf(app.input_runtime), "settings_menu")) {
                if (app.input_runtime.settings_menu.active) {
                    app.input_runtime.settings_menu.close();
                    closed[closed_count] = .settings;
                    closed_count += 1;
                }
            }
            if (comptime @hasField(App, "model_cache")) {
                if (app.model_cache.menu.active) {
                    app.model_cache.closeMenu();
                    closed[closed_count] = .model;
                    closed_count += 1;
                }
            }
            if (comptime @hasField(App, "mcp") and
                @hasDecl(@TypeOf(app.mcp), "hostMenuActive") and
                @hasDecl(@TypeOf(app.mcp), "closeHostMenu"))
            {
                if (app.mcp.hostMenuActive()) {
                    app.mcp.closeHostMenu();
                    closed[closed_count] = .mcp;
                    closed_count += 1;
                }
            }
            if (comptime @hasField(App, "skills")) {
                if (app.skills.menu.active and !app.skills.menu.origin.isMention()) {
                    app.skills.closeMenu();
                    closed[closed_count] = .skills;
                    closed_count += 1;
                }
            }
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (agent.session_persistence.session_picker.active) {
                    app_session_runtime.Runtime(App).cancelSessionPickerToComposer(app, agent);
                    closed[closed_count] = .sessions;
                    closed_count += 1;
                }
            }
            if (closed_count > 0) {
                var names: [query_menu_names_max_len]u8 = undefined;
                var len: usize = 0;
                for (closed[0..closed_count], 0..) |menu, index| {
                    const name = @tagName(menu);
                    if (index > 0) {
                        names[len] = ',';
                        len += 1;
                    }
                    @memcpy(names[len..][0..name.len], name);
                    len += name.len;
                }
                clearClosedMenuQuery(app, reason, names[0..len]);
            }
            const gave_back = giveBackModelPickerDraft(app, reason);
            return closed_count > 0 or gave_back;
        }

        const query_menu_names_max_len = blk: {
            const menus = std.enums.values(QueryMenu);
            var total: usize = menus.len - 1;
            for (menus) |menu| total += @tagName(menu).len;
            break :blk total;
        };

        fn clearClosedMenuQuery(app: *App, reason: []const u8, menu: []const u8) void {
            debug_trace.logf("input", "menu closed and its query cleared reason={s} menu={s} query_bytes={d}", .{ reason, menu, app.input_runtime.edit_state.input.items.len });
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            pasted_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
        }

        fn closeInlineCommandMenusIfPresent(app: *App) void {
            if (comptime @hasDecl(App, "closeAgentsMenu")) app.closeAgentsMenu();
            if (comptime !@hasField(App, "input_runtime")) return;
            const InputRuntime = @TypeOf(app.input_runtime);
            if (comptime @hasField(InputRuntime, "statusline_menu")) app.input_runtime.statusline_menu.close();
            if (comptime @hasField(InputRuntime, "info_panel")) app.input_runtime.info_panel.close();
            if (comptime @hasField(InputRuntime, "usage_menu")) closeUsageMenu(app, "command_menu_opened");
            if (comptime @hasField(InputRuntime, "workspace_menu")) app.input_runtime.workspace_menu.close();
            if (comptime @hasDecl(InputRuntime, "cancelEffortMenu")) _ = app.input_runtime.cancelEffortMenu(app.alloc, "command_menu_opened");
        }

        fn commandCopyLast(ctx: *anyopaque, target: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            var buffer: [picker_state.max_copy_replies][]const u8 = undefined;
            const replies = agents.screenAgentOf(app).session.copyReplies(&buffer);
            if (replies.len == 0) {
                try app.writeDomainNotice(.{
                    .topic = "clipboard",
                    .tone = .neutral,
                    .body = "No assistant reply to copy.",
                }, true);
                return;
            }
            const copied = if (target.len == 0 or std.mem.eql(u8, target, "all"))
                app.clipboard().copy(replies[0]) catch false
            else blk: {
                const targets = try copy_targets.collect(app.alloc, replies);
                defer copy_targets.free(app.alloc, targets);
                for (targets) |candidate| {
                    if (std.mem.eql(u8, candidate.name, target)) {
                        break :blk app.clipboard().copy(candidate.text) catch false;
                    }
                }
                try app.writeDomainNotice(.{
                    .topic = "clipboard",
                    .tone = .@"error",
                    .body = "Copy target not found. Type /copy followed by a space to see targets.",
                }, true);
                return;
            };
            if (!copied) {
                try app.writeDomainNotice(.{
                    .topic = "clipboard",
                    .tone = .@"error",
                    .body = "Failed to copy to clipboard.",
                }, true);
                return;
            }
            try app.writeDomainNotice(.{
                .topic = "clipboard",
                .tone = .neutral,
                .body = "Copied to clipboard.",
            }, true);
        }

        fn commandSubmitFeedback(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleFeedback(app);
        }

        fn commandCreateTrace(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleTraceReport(app);
        }

        fn commandCompactHistory(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasDecl(App, "request_context_compaction")) {
                return app.request_context_compaction(agents.screenAgentOf(app));
            }
            try app.writeDomainNotice(.{
                .topic = "context",
                .tone = .neutral,
                .body = activity_status.compactionFeedbackLabel(.{ .outcome = .no_op }),
            }, true);
        }

        fn commandHandleSettings(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (std.mem.trim(u8, rest, " \t").len == 0) {
                var settings = config_runtime.loadMergedSettings(app.alloc, app.workspace_root) catch {
                    try session_commands.Commands(App).handleSettings(app, rest);
                    return;
                };
                settings.deinit(app.alloc);
                closeFooterMenus(app);
                app.input_runtime.settings_menu.open();
                app.shell.render_requests.request(.footer);
                return;
            }
            try session_commands.Commands(App).handleSettings(app, rest);
        }

        fn commandShowCredits(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime @hasField(App, "credits_lookup") and !@import("builtin").single_threaded) {
                return startCreditsLookup(app);
            }
            const input: gateway_provider.CreditsLookupInput = .{
                .credential = app.auth.apiKey(),
                .credential_source = if (comptime @hasDecl(@TypeOf(app.auth), "credentialSource"))
                    app.auth.credentialSource()
                else
                    null,
                .tenant = app.auth.gatewayTeam(),
            };
            var snapshot = app.creditsProvider().fetch(app.alloc, input);
            defer snapshot.deinit(app.alloc);
            try writeCreditsNotice(app, snapshot, .current_credential);
        }

        const CreditsLookupArgs = struct {
            input: gateway_provider.CreditsLookupInput,
            renewal: ?credits_lookup.Renewal,
        };

        fn creditsLookupArgs(app: *App) CreditsLookupArgs {
            const queued = app.auth.queuedPromptCredential();
            const source = app.auth.credentialSource();
            const renewal: ?credits_lookup.Renewal = if (source) |active|
                if (credentials.sourceRefreshable(active) and app.auth.credentialNeedsRefresh())
                    .{ .transport = app.auth.oauthTransport(), .source = active, .account_id = app.auth.accountId() }
                else
                    null
            else
                null;
            return .{
                .input = .{
                    .credential = if (queued) |credential| credential.api_key else null,
                    .credential_source = source,
                    .tenant = if (queued) |credential| credential.gateway_team else null,
                },
                .renewal = renewal,
            };
        }

        fn startCreditsLookup(app: *App) !void {
            const args = creditsLookupArgs(app);
            const started = app.credits_lookup.start(app.creditsProvider(), args.input, args.renewal, tokenPassEpoch(app)) catch |err| {
                if (err == error.OutOfMemory) return err;
                debug_trace.logf("credits", "lookup start failed err={s}", .{@errorName(err)});
                return app.writeDomainNotice(.{
                    .topic = "credits",
                    .tone = .@"error",
                    .body = "fx could not start a background task to check credits. Try again.",
                }, true);
            };
            try app.writeDomainNotice(.{
                .topic = "credits",
                .tone = .neutral,
                .body = switch (started) {
                    .started => "Checking credits…",
                    .busy => "Credits are still loading.",
                },
            }, true);
        }

        pub fn collectCreditsFacts(app: *App) !void {
            if (comptime !@hasField(App, "credits_lookup")) return;
            var result = app.credits_lookup.take() orelse return;
            defer result.deinit();
            if (result.renewed) |*renewed| try app.adoptRenewedCredential(renewed);
            const current = result.epoch == tokenPassEpoch(app);
            if (!current) debug_trace.logf("credits", "token pass reply ignored reason=credential_changed", .{});
            try writeCreditsNotice(app, result.snapshot, if (current) .current_credential else .earlier_credential);
        }

        fn tokenPassEpoch(app: *App) u32 {
            if (comptime !@hasField(App, "model_cache")) return 0;
            return app.model_cache.token_pass_epoch;
        }

        const ReplyFor = enum {
            current_credential,
            earlier_credential,
        };

        fn writeCreditsNotice(app: *App, snapshot: output_contracts.CreditsSnapshot, reply_for: ReplyFor) !void {
            const text = snapshot.renderInteractiveBody(app.alloc) catch {
                try app.writeDomainNotice(.{
                    .topic = "credits",
                    .tone = .@"error",
                    .body = "Failed to render credits.",
                }, true);
                return;
            };
            defer app.alloc.free(text);
            try app.writeDomainNotice(.{
                .topic = "credits",
                .tone = if (snapshot.err_message == null) .neutral else .@"error",
                .body = text,
            }, true);
            if (reply_for == .earlier_credential) return;
            if (comptime @hasField(App, "model_cache")) {
                if (snapshot.err_message == null) {
                    if (token_pass_check.answerOf(snapshot)) |answer| {
                        token_pass_runtime.Runtime(App).record(app, answer, "credits");
                    } else if (app.model_cache.tokenPassStatus() == .active) {
                        try app.writeDomainNotice(.{
                            .topic = "credits",
                            .tone = .neutral,
                            .body = "Token Pass credit is a separate balance. See it in the Token Pass tab: " ++ token_pass.dashboard_url,
                        }, true);
                    }
                }
            }
        }

        fn commandPasteClipboard(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try image_commands.Commands(App).attachClipboard(app);
        }

        fn commandHandleFast(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try session_commands.Commands(App).handleFast(app, agents.screenAgentOf(app), rest);
        }

        fn commandHandleUltrafast(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try session_commands.Commands(App).handleUltrafast(app, agents.screenAgentOf(app), rest);
        }

        fn commandHandleStatusline(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (std.mem.trim(u8, rest, " \t").len == 0) {
                closeFooterMenus(app);
                app.input_runtime.statusline_menu.open();
                app.shell.render_requests.request(.footer);
                return;
            }
            try handleStatuslineCommand(app, rest);
        }

        fn commandHandleNotifications(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleNotificationsCommand(app, rest);
        }

        fn commandHandleTheme(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleThemeCommand(app, rest);
        }

        fn commandHandleShell(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleShellCommand(app, rest);
        }

        fn commandHandleSandbox(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try handleSandboxCommand(app, rest);
        }

        fn commandHandleWorkspace(ctx: *anyopaque, rest: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(App, "workspaceAccess")) {
                try app.writeDomainNotice(.{
                    .topic = "workspace",
                    .tone = .@"error",
                    .body = "Workspace access is unavailable in this runtime.",
                }, true);
                return;
            }
            if (std.mem.trim(u8, rest, " \t").len == 0) {
                refreshWorkspaceAvailabilityForList(app) catch |err| {
                    const reason = output_contracts.workspaceErrorMessage(err) orelse "workspace refresh failed";
                    const message = try app.alloc.print("Workspace refresh rejected: {s}", .{reason});
                    defer app.alloc.free(message);
                    try app.writeDomainNotice(.{
                        .topic = "workspace",
                        .tone = .@"error",
                        .body = message,
                    }, true);
                    return;
                };
                closeFooterMenus(app);
                app.input_runtime.workspace_menu.open();
                app.shell.render_requests.request(.footer);
                return;
            }
            try handleWorkspaceCommand(app, rest);
        }

        fn commandShowVersion(ctx: *anyopaque) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            var label_buf: [update_target.max_version_label_bytes]u8 = undefined;
            const build: update_target.CurrentBuild = .{
                .channel = if (@hasDecl(App, "build_update_channel")) App.build_update_channel else .stable,
                .version = App.app_version,
                .revision = if (@hasDecl(App, "build_revision")) App.build_revision else "",
            };
            const label = try build.writeVersionLabel(&label_buf);
            try app.writeDomainNotice(.{
                .topic = "version",
                .tone = .neutral,
                .body = label,
            }, true);
        }

        fn commandUnknown(ctx: *anyopaque, cmd: []const u8) !void {
            const app: *App = @ptrCast(@alignCast(ctx));
            try app.writeDomainNotice(.{
                .topic = "command",
                .tone = .@"error",
                .body = command_router.removedSlashNotice(cmd) orelse "Unknown command. Try /help.",
            }, true);
        }
    };
}

fn handleRenameCommand(app: anytype, rest: []const u8) !void {
    const App = @TypeOf(app.*);
    const SessionRuntime = app_session_runtime.Runtime(App);
    const agent = agents.screenAgentOf(app);
    const previous_title: ?[]u8 = if (SessionRuntime.cachedSessionTitle(agent)) |title|
        try app.alloc.dupe(u8, title)
    else
        null;
    defer if (previous_title) |title| app.alloc.free(title);
    SessionRuntime.renameActiveSession(app, agent, rest) catch |err| {
        if (err == error.EmptyTitle) {
            try app.writeDomainNotice(
                .{ .topic = "", .tone = .@"error", .body = "usage: /rename <title>" },
                true,
            );
            return;
        }
        const body: []const u8 = switch (err) {
            error.EmptyTitle => unreachable,
            error.TitleTooLong => std.fmt.comptimePrint(
                "title is too long (at most {d} bytes)",
                .{session_display_metadata.max_title_bytes},
            ),
            error.MultilineTitle => "title must be one line",
            error.InvalidTitle => "title must be printable text",
            error.NoActiveSession => "no active session to rename",
            else => {
                const notice = try app.alloc.print(
                    "renamed for this process but not saved ({s})",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try app.writeDomainNotice(
                    .{ .topic = "session", .tone = .warning, .body = notice },
                    true,
                );
                app.shell.render_requests.request(.footer);
                return;
            },
        };
        try app.writeDomainNotice(
            .{ .topic = "session", .tone = .@"error", .body = body },
            true,
        );
        return;
    };

    app.shell.render_requests.request(.footer);
    const title = SessionRuntime.cachedSessionTitle(agent) orelse "";
    const unchanged = if (previous_title) |previous| std.mem.eql(u8, previous, title) else false;
    const msg = if (unchanged)
        try app.alloc.print("already named \"{s}\"", .{title})
    else
        try app.alloc.print("renamed to \"{s}\"", .{title});
    defer app.alloc.free(msg);
    try app.writeDomainNotice(.{ .topic = "session", .tone = .neutral, .body = msg }, true);
}

const StatuslineFeedback = enum { announce, silent };

fn parseStatuslineItem(raw: []const u8) ?config_runtime.StatuslineItem {
    const trimmed = std.mem.trim(u8, raw, " \t");
    const statusline_item_info = @typeInfo(config_runtime.StatuslineItem).@"enum";
    inline for (statusline_item_info.field_names, statusline_item_info.field_values) |field_name, field_value| {
        if (std.mem.eql(u8, trimmed, field_name)) return @fromBackingInt(@intCast(field_value));
    }
    return null;
}

fn statuslineItemForSetting(setting: settings_catalog.SettingId) ?config_runtime.StatuslineItem {
    return switch (setting) {
        .statusline_context => .context,
        .statusline_session => .session,
        .statusline_workspace => .workspace,
        else => null,
    };
}

fn statuslineSetting(item: config_runtime.StatuslineItem) settings_catalog.SettingId {
    return switch (item) {
        .context => .statusline_context,
        .session => .statusline_session,
        .workspace => .statusline_workspace,
    };
}

fn statuslineItemEnabled(app: anytype, item: config_runtime.StatuslineItem) bool {
    const App = @TypeOf(app.*);
    return switch (item) {
        .context => app.statusline_context,
        .session => app.statusline_session,
        .workspace => if (comptime @hasField(App, "workspace_identity"))
            app.workspace_identity.enabled
        else
            false,
    };
}

fn assignStatuslineItem(app: anytype, item: config_runtime.StatuslineItem, enabled: bool) bool {
    const App = @TypeOf(app.*);
    const current = statuslineItemEnabled(app, item);
    switch (item) {
        .context => app.statusline_context = enabled,
        .session => app.statusline_session = enabled,
        .workspace => if (comptime @hasField(App, "workspace_identity")) {
            app.workspace_identity.enabled = enabled;
        },
    }
    return current != enabled;
}

fn applyStatuslineItem(
    app: anytype,
    item: config_runtime.StatuslineItem,
    enabled: bool,
    feedback: StatuslineFeedback,
) !void {
    if (enabled != statuslineItemEnabled(app, item)) {
        const text = onOffText(enabled);
        if (try app_agent_runtime.holdScreenConfigChange(app, .{
            .setting = statuslineSetting(item),
            .source = "settings",
            .old_value = previousOnOff(enabled),
            .new_value = text,
            .value = text,
            .feedback = if (feedback == .silent) .silent else .announce,
        })) return;
    }
    try applyStatuslineItemNow(app, item, enabled, feedback);
}

fn applyStatuslineItemNow(app: anytype, item: config_runtime.StatuslineItem, enabled: bool, feedback: StatuslineFeedback) !void {
    const runtime_changed = assignStatuslineItem(app, item, enabled);
    const patch: config_runtime.UserSettingsPatch = .{
        .statusline_item = .{ .item = item, .enabled = enabled },
    };
    switch (feedback) {
        .announce => {
            try persistUserPreferences(app, "statusline", patch, runtime_changed);
            const message = try app.alloc.print(
                "{s}: {s}",
                .{ @tagName(item), if (enabled) "on" else "off" },
            );
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{ .topic = "statusline", .tone = .neutral, .body = message }, true);
        },
        .silent => try persistUserPreferencesSilently(app, "statusline", patch, runtime_changed),
    }
    app.shell.render_requests.request(.footer);
}

fn handleStatuslineCommand(app: anytype, rest: []const u8) !void {
    const item = parseStatuslineItem(rest) orelse {
        try app.writeDomainNotice(.{
            .topic = "",
            .tone = .@"error",
            .body = "usage: /statusline [context|session|workspace]",
        }, true);
        return;
    };
    try applyStatuslineItem(app, item, !statuslineItemEnabled(app, item), .announce);
}

const SoundLevel = enum {
    off,
    on,
    max,

    fn label(self: SoundLevel) []const u8 {
        return @tagName(self);
    }
};

const ParsedSoundCommand = union(enum) {
    toggle,
    set: SoundLevel,
    invalid,
};

noinline fn parseSoundCommand(rest: []const u8) ParsedSoundCommand {
    var tokens = std.mem.tokenizeAny(u8, rest, " \t");
    const first = tokens.next() orelse return .toggle;
    const level = parseSoundLevel(first) orelse return .invalid;
    if (tokens.next() != null) return .invalid;
    return .{ .set = level };
}

fn parseSoundLevel(value: []const u8) ?SoundLevel {
    if (std.mem.eql(u8, value, "off")) return .off;
    if (std.mem.eql(u8, value, "on")) return .on;
    if (std.mem.eql(u8, value, "max")) return .max;
    return null;
}

fn handleNotificationsCommand(app: anytype, rest: []const u8) !void {
    const current = app.notificationPreferences();
    const level: SoundLevel = switch (parseSoundCommand(rest)) {
        .toggle => if (current.turn_end) .off else .on,
        .set => |value| value,
        .invalid => {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /sound [on|off|max]",
            }, true);
            return;
        },
    };

    const sound_on = level != .off;
    const max = level == .max;
    const runtime_changed = sound_on != current.turn_end or
        sound_on != current.attention_required or
        max != current.max;
    const previous: SoundLevel = if (!current.turn_end) .off else if (current.max) .max else .on;
    if (runtime_changed and try app_agent_runtime.holdScreenConfigChange(app, .{
        .setting = .sound_level,
        .source = "settings",
        .old_value = @tagName(previous),
        .new_value = @tagName(level),
        .value = @tagName(level),
    })) return;
    try applySoundLevelNow(app, level);
}

fn applySoundLevelNow(app: anytype, level: SoundLevel) !void {
    const sound_on = level != .off;
    const max = level == .max;
    const current = app.notificationPreferences();
    const runtime_changed = sound_on != current.turn_end or sound_on != current.attention_required or max != current.max;
    app.setNotificationPreferences(sound_on, sound_on, max);

    const patch: config_runtime.UserSettingsPatch = .{
        .notification_turn_end = sound_on,
        .notification_attention_required = sound_on,
        .notification_max = max,
    };
    var attempt = config_runtime.attemptUserPreferences(app.alloc, patch);
    defer attempt.deinit(app.alloc);
    switch (attempt) {
        .failure => |failure| try session_commands.reportUserSettingsFailure(
            app,
            "sound",
            failure.err,
            failure.cleanup,
            runtime_changed,
        ),
        .outcome => |outcome| _ = try session_commands.reportUserSettingsCommit(
            app,
            "sound",
            patch,
            outcome,
            null,
            false,
        ),
    }

    try app.writeDomainNotice(.{
        .topic = "sound",
        .tone = .neutral,
        .body = level.label(),
    }, true);
}

fn themeCatalog(app: anytype, held: *?themes.Catalog) !*const themes.Catalog {
    if (comptime @hasField(@TypeOf(app.*), "theme_catalog")) return app.theme_catalog.current(app.alloc);
    held.* = try themes.builtinCatalog(app.alloc);
    return &held.*.?;
}

fn handleThemeCommand(app: anytype, rest: []const u8) !void {
    const App = @TypeOf(app.*);
    const value = std.mem.trim(u8, rest, " \t");
    const parsed = themes.parseValue(value) orelse {
        var held: ?themes.Catalog = null;
        defer if (held) |*list| list.deinit();
        var body: std.Io.Writer.Allocating = .init(app.alloc);
        defer body.deinit();
        const active = themes.activeValue();
        if (try themes.shownValue(app.alloc, ui_render.themeModeLight()) == null) {
            try body.writer.print("{f} does not load, so fx uses its own colors · choose ", .{text_utils.terminalSafe(active)});
        } else {
            try body.writer.print("{f}{s} · choose ", .{ text_utils.terminalSafe(active), if (std.mem.eql(u8, active, "fx")) " (follows the terminal)" else "" });
        }
        try themes.writeChoices(&body.writer, try themeCatalog(app, &held));
        if (terminal_env.noColor()) try body.writer.writeAll(" · NO_COLOR is set, so fx shows no colors");
        try app.writeDomainNotice(.{ .topic = "theme", .tone = .neutral, .body = body.written() }, true);
        return;
    };
    if (parsed == .named) {
        const result = try themes.check(app.alloc, parsed.named, ui_render.themeModeLight());
        if (result != .loads) {
            var held: ?themes.Catalog = null;
            defer if (held) |*list| list.deinit();
            const list = try themeCatalog(app, &held);
            const broken: ?themes.Broken = switch (result) {
                .broken => |found| found,
                else => if (list.find(parsed.named)) |entry| themes.brokenOf(entry) else null,
            };
            var body: std.Io.Writer.Allocating = .init(app.alloc);
            defer body.deinit();
            if (broken) |*found| {
                try themes.writeBroken(&body.writer, found);
                try body.writer.writeAll(", so ");
                try themes.writeOutcome(&body.writer, try themes.shownValue(app.alloc, ui_render.themeModeLight()));
                try body.writer.writeAll(" · fix the file, or pick another with /theme");
            } else {
                try body.writer.print("no theme named {f}; choose ", .{text_utils.terminalSafe(parsed.named)});
                try themes.writeChoices(&body.writer, list);
            }
            try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = body.written() }, true);
            return;
        }
    }
    if (comptime !@hasDecl(App, "applyThemeSetting")) return;

    const named_applied = try app.applyThemeSetting(parsed.text());
    if (comptime !runtime_profile.allows(App, .js_host_config)) {
        const patch: config_runtime.UserSettingsPatch = .{ .theme = parsed.text() };
        var attempt = config_runtime.attemptUserPreferences(app.alloc, patch);
        defer attempt.deinit(app.alloc);
        switch (attempt) {
            .failure => |failure| try session_commands.reportUserSettingsFailure(app, "theme", failure.err, failure.cleanup, true),
            .outcome => |outcome| _ = try session_commands.reportUserSettingsCommit(app, "theme", patch, outcome, null, false),
        }
    }

    if (terminal_env.noColor()) {
        try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = "NO_COLOR is set, so fx shows no colors until it is unset" }, true);
    }

    if (io_mod.getenv("FX_THEME")) |env_theme| if (env_theme.len > 0) {
        const env_body = try app.alloc.print("FX_THEME={f} is set, so fx starts with it instead of this setting", .{text_utils.terminalSafe(env_theme)});
        defer app.alloc.free(env_body);
        try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = env_body }, true);
    };

    if (parsed == .named and !named_applied) {
        const mode = if (shared_theme.current().light) "light" else "dark";
        const body = try app.alloc.print("{f} · not a {s} theme, so fx shows its own colors in this {s} terminal", .{ text_utils.terminalSafe(value), mode, mode });
        defer app.alloc.free(body);
        try app.writeDomainNotice(.{ .topic = "theme", .tone = .warning, .body = body }, true);
        return;
    }
    const applied_body = try app.alloc.print("{f}", .{text_utils.terminalSafe(parsed.text())});
    defer app.alloc.free(applied_body);
    try app.writeDomainNotice(.{ .topic = "theme", .tone = .neutral, .body = applied_body }, true);
}

pub fn settingsCatalogSnapshot(app: anytype) settings_catalog.Snapshot {
    return settingsCatalogSnapshotFrom(app, null);
}

pub fn settingsCatalogSnapshotFrom(app: anytype, screen_capabilities: ?model_capabilities.Capabilities) settings_catalog.Snapshot {
    const App = @TypeOf(app.*);
    var snapshot: settings_catalog.Snapshot = .{};
    if (comptime provider_runtime.supported(App)) snapshot.model = provider_runtime.model(app);
    if (comptime @hasField(App, "fast_mode")) snapshot.fast_mode = session_commands.Commands(App).fastModeOf(app, agents.screenAgentOf(app));
    if (comptime agents.hasAgentField(App, "worker") and
        @hasField(@TypeOf(agents.screenAgentOf(app).worker), "agent_turn_settings"))
    {
        snapshot.ultrafast_mode = agents.screenAgentOf(app).worker.agent_turn_settings.ultrafast_mode;
    }
    if (comptime @hasDecl(App, "resolvedModelCapabilities") and provider_runtime.supported(App)) {
        const capabilities = screen_capabilities orelse app.resolvedModelCapabilities(provider_runtime.model(app));
        snapshot.reasoning_efforts = capabilities.reasoning_efforts;
        if (comptime agents.hasAgentField(App, "effort")) {
            const runs_at = model_capabilities.effectiveEffortLabel(capabilities, &agents.screenAgentOf(app).effort);
            snapshot.effort = if (runs_at.len == 0) "default" else runs_at;
        }
        snapshot.supports_fast_mode = capabilities.supports_fast_mode;
        snapshot.supports_ultrafast_mode = capabilities.supports_ultrafast_mode;
    }
    if (comptime @hasField(App, "permission_engine")) snapshot.permission_mode = @tagName(app_permission_runtime.Runtime(App).viewOf(app, agents.screenAgentOf(app)).mode);
    if (comptime @hasField(App, "input_runtime")) {
        if (comptime @hasField(@TypeOf(app.input_runtime), "slash_menu_categories")) {
            snapshot.slash_menu_categories = app.input_runtime.slash_menu_categories;
        }
    }
    if (comptime @hasField(App, "shell") and @hasField(@TypeOf(app.shell), "collapse_tool_calls")) {
        snapshot.collapse_tool_calls = app.shell.collapse_tool_calls;
    }
    snapshot.message_background = ui_render.messageBackgroundEnabled();
    if (comptime @hasField(App, "statusline_context")) snapshot.statusline_context = app.statusline_context;
    if (comptime @hasField(App, "statusline_session")) snapshot.statusline_session = app.statusline_session;
    if (comptime @hasField(App, "session_title_generation")) snapshot.session_titles = app.session_title_generation;
    if (comptime @hasField(App, "rex_session_rename_enabled")) snapshot.rex_session_rename = app.rex_session_rename_enabled;
    if (comptime @hasField(App, "workspace_identity")) snapshot.statusline_workspace = app.workspace_identity.enabled;
    if (comptime @hasField(App, "prompt_history")) snapshot.prompt_history = app.prompt_history.enabled;
    if (comptime @hasDecl(App, "notificationPreferences")) {
        const notifications = app.notificationPreferences();
        snapshot.sound_level = settings_catalog.notificationLevel(
            notifications.turn_end,
            notifications.attention_required,
            notifications.max,
        );
    }
    return snapshot;
}

pub fn applySettingsCatalogMenuChange(app: anytype, change: settings_catalog.Change) !void {
    switch (change.setting) {
        .statusline_context, .statusline_session, .statusline_workspace => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            try applyStatuslineItem(
                app,
                statuslineItemForSetting(change.setting).?,
                enabled,
                .silent,
            );
        },
        else => try applySettingsCatalogChange(app, change),
    }
    app.shell.render_requests.request(.footer);
}

fn persistUserPreferencesSilently(
    app: anytype,
    label: []const u8,
    patch: config_runtime.UserSettingsPatch,
    runtime_changed: bool,
) !void {
    var attempt = config_runtime.attemptUserPreferences(app.alloc, patch);
    defer attempt.deinit(app.alloc);
    switch (attempt) {
        .failure => |failure| try session_commands.reportUserSettingsFailure(
            app,
            label,
            failure.err,
            failure.cleanup,
            runtime_changed,
        ),
        .outcome => {},
    }
}

fn effortUnavailableText(alloc: std.mem.Allocator, effort: types.ReasoningEffort, model: []const u8) ![]u8 {
    return alloc.print("{s} is not available for {f}", .{ effort.displayLabel(), text_utils.terminalSafe(model) });
}

pub fn applySettingsCatalogChange(app: anytype, change: settings_catalog.Change) !void {
    switch (change.setting) {
        .model => unreachable,
        .statusline_context, .statusline_session, .statusline_workspace => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            const item = statuslineItemForSetting(change.setting).?;
            if (enabled != statuslineItemEnabled(app, item)) {
                try applyStatuslineItem(app, item, enabled, .announce);
            }
        },
        .collapse_tool_calls => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != app.shell.collapse_tool_calls and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applyCollapseToolCallsNow(app, enabled);
        },
        .message_background => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != ui_render.messageBackgroundEnabled() and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applyMessageBackgroundNow(app, enabled);
        },
        .slash_menu_categories => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != app.input_runtime.slash_menu_categories and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applySlashMenuCategoriesNow(app, enabled);
        },
        .session_titles => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != sessionTitlesEnabled(app) and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applySessionTitlesNow(app, enabled);
        },
        .effort => {
            const effort = types.ReasoningEffort.parseDisplayLabel(change.value) orelse
                return error.InvalidSettingsCatalogValue;
            const capabilities = app.resolvedModelCapabilities(provider_runtime.model(app));
            if (!model_capabilities.reasoningEffortSupported(capabilities, effort)) {
                const message = try effortUnavailableText(app.alloc, effort, provider_runtime.model(app));
                defer app.alloc.free(message);
                try app.writeDomainNotice(.{ .topic = "effort", .tone = .neutral, .body = message }, true);
                return;
            }
            try session_commands.Commands(@TypeOf(app.*)).selectEffortFromSettings(app, agents.screenAgentOf(app), effort);
        },
        .fast_mode => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            try session_commands.Commands(@TypeOf(app.*)).setFastMode(app, agents.screenAgentOf(app), enabled);
        },
        .ultrafast_mode => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            try session_commands.Commands(@TypeOf(app.*)).setUltrafastMode(app, agents.screenAgentOf(app), enabled);
        },
        .permission_mode => try session_commands.Commands(@TypeOf(app.*)).handlePermissions(app, agents.screenAgentOf(app), change.value),
        .sound_level => try handleNotificationsCommand(app, change.value),
        .prompt_history => try session_commands.Commands(@TypeOf(app.*)).handleHistory(app, change.value),
        .rex_session_rename => {
            const enabled = parseOnOff(change.value) orelse return error.InvalidSettingsCatalogValue;
            if (enabled != rexSessionRenameEnabled(app) and try holdOnOffSetting(app, change.setting, enabled)) return;
            try applyRexSessionRenameNow(app, enabled);
        },
    }
}

fn rexSessionRenameEnabled(app: anytype) bool {
    if (comptime @hasField(@TypeOf(app.*), "rex_session_rename_enabled")) return app.rex_session_rename_enabled;
    return true;
}

fn applyRexSessionRenameNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != rexSessionRenameEnabled(app);
    if (comptime @hasField(@TypeOf(app.*), "rex_session_rename_enabled")) {
        if (runtime_changed) app.rex_session_rename_enabled = enabled;
    }
    try persistUserPreferences(app, "Rex session names", .{ .rex_session_rename = enabled }, runtime_changed);
}

fn onOffValue(value: []const u8) !bool {
    return parseOnOff(value) orelse error.InvalidSettingsCatalogValue;
}

fn applyCollapseToolCallsNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != app.shell.collapse_tool_calls;
    if (runtime_changed) {
        app.shell.collapse_tool_calls = enabled;
        app.shell.markTranscriptStructureDirty();
        app.shell.render_requests.request(.transcript);
    }
    try persistUserPreferences(app, "collapse tool calls", .{ .collapse_tool_calls = enabled }, runtime_changed);
}

fn applyMessageBackgroundNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != ui_render.messageBackgroundEnabled();
    if (runtime_changed) {
        ui_render.setMessageBackground(enabled);
        try app_render_runtime.Runtime(@TypeOf(app.*)).redrawTranscriptsInNewStyles(app, "message_background_changed");
    }
    try persistUserPreferences(app, "message background", .{ .message_background = enabled }, runtime_changed);
}

fn applySlashMenuCategoriesNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != app.input_runtime.slash_menu_categories;
    if (runtime_changed) {
        app.input_runtime.slash_menu_categories = enabled;
        app.shell.render_requests.request(.footer);
    }
    try persistUserPreferences(app, "slash menu categories", .{ .slash_menu_categories = enabled }, runtime_changed);
}

fn sessionTitlesEnabled(app: anytype) bool {
    if (comptime @hasField(@TypeOf(app.*), "session_title_generation")) return app.session_title_generation;
    return true;
}

fn applySessionTitlesNow(app: anytype, enabled: bool) !void {
    const runtime_changed = enabled != sessionTitlesEnabled(app);
    if (comptime @hasField(@TypeOf(app.*), "session_title_generation")) {
        if (runtime_changed) app.session_title_generation = enabled;
    }
    try persistUserPreferences(app, "session titles", .{ .session_titles = enabled }, runtime_changed);
}

fn applyFastSettingNow(app: anytype, enabled: bool) !void {
    if (enabled != session_commands.Commands(@TypeOf(app.*)).fastModeOf(app, agents.screenAgentOf(app))) try session_commands.Commands(@TypeOf(app.*)).applyFastChange(app, agents.screenAgentOf(app), enabled);
}

fn applyUltrafastSettingNow(app: anytype, enabled: bool) !void {
    if (enabled != agents.screenAgentOf(app).worker.agent_turn_settings.ultrafast_mode) {
        try session_commands.Commands(@TypeOf(app.*)).applyUltrafastChange(app, agents.screenAgentOf(app), enabled);
    }
}

pub fn finishGatedSetting(app: anytype, taken: *app_hook_gate_runtime.Taken) !void {
    const Notices = app_permission_runtime.Runtime(@TypeOf(app.*));
    const target = switch (app_agent_runtime.gatedTarget(app, taken)) {
        .agent => |agent| agent,
        .dropped => |reach| {
            debug_trace.logf("hooks", "dropped the setting change: reason={t}", .{reach});
            Notices.writeChangeNotice(app, reach.droppedNotice("setting change"));
            return;
        },
    };
    switch (taken.result.outcome) {
        .allowed => {},
        .refused => Notices.writeChangeNotice(app, taken.result.refusal orelse "A hook refused this setting change."),
        .cancelled => Notices.writeChangeNotice(app, "The setting change was cancelled. Its hooks were stopped."),
    }
    app_agent_runtime.showHookNotices(app, taken.result.notices, "ConfigChange");
    if (taken.result.outcome != .allowed) return;
    const change = taken.change.setting;
    if (change.picked) |pick| {
        const effort = change.effort orelse return error.MissingPickedEffort;
        if (change.setting == .effort) {
            return session_commands.Commands(@TypeOf(app.*)).continuePickedModel(app, target, pick, effort, null);
        }
        return session_commands.Commands(@TypeOf(app.*)).startPickedModel(app, target, pick, effort, null);
    }
    try applySettingFromGate(app, change);
}

fn applySettingFromGate(app: anytype, change: setting_change.SettingChange) !void {
    switch (change.setting) {
        .statusline_context, .statusline_session, .statusline_workspace => try applyStatuslineItemNow(
            app,
            statuslineItemForSetting(change.setting).?,
            try onOffValue(change.value),
            if (change.feedback == .silent) .silent else .announce,
        ),
        .sound_level => try applySoundLevelNow(app, parseSoundLevel(change.value) orelse return error.InvalidSettingsCatalogValue),
        .collapse_tool_calls => try applyCollapseToolCallsNow(app, try onOffValue(change.value)),
        .message_background => try applyMessageBackgroundNow(app, try onOffValue(change.value)),
        .slash_menu_categories => try applySlashMenuCategoriesNow(app, try onOffValue(change.value)),
        .session_titles => try applySessionTitlesNow(app, try onOffValue(change.value)),
        .rex_session_rename => try applyRexSessionRenameNow(app, try onOffValue(change.value)),
        .fast_mode => try applyFastSettingNow(app, try onOffValue(change.value)),
        .ultrafast_mode => try applyUltrafastSettingNow(app, try onOffValue(change.value)),
        .prompt_history => try session_commands.Commands(@TypeOf(app.*)).applyHistoryNow(app, try onOffValue(change.value)),
        .effort => try session_commands.Commands(@TypeOf(app.*)).applyEffortChange(
            app,
            agents.screenAgentOf(app),
            change.effort orelse return error.MissingEffort,
            change.feedback,
        ),
        .permission_mode, .model => unreachable,
    }
}

fn parseOnOff(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "on")) return true;
    if (std.mem.eql(u8, value, "off")) return false;
    return null;
}

const CreditsCommandFakeApp = struct {
    const FakeAuth = struct {
        fn apiKey(_: *const FakeAuth) ?[]const u8 {
            return "credential";
        }

        fn gatewayTeam(_: *const FakeAuth) ?[]const u8 {
            return "tenant";
        }
    };

    alloc: std.mem.Allocator,
    auth: FakeAuth = .{},
    calls: usize = 0,
    saw_expected_input: bool = false,
    notice_body: std.ArrayList(u8) = .empty,
    notice_topic: ?[]const u8 = null,
    notice_tone: ?types.NoticeTone = null,

    fn deinit(self: *CreditsCommandFakeApp) void {
        self.notice_body.deinit(self.alloc);
    }

    fn creditsProvider(self: *CreditsCommandFakeApp) gateway_provider.CreditsProvider {
        return .{
            .context = self,
            .fetch_fn = fetchCredits,
        };
    }

    fn fetchCredits(
        raw: ?*anyopaque,
        alloc: std.mem.Allocator,
        input: gateway_provider.CreditsLookupInput,
    ) output_contracts.CreditsSnapshot {
        const self: *CreditsCommandFakeApp = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        self.saw_expected_input =
            std.mem.eql(u8, input.credential orelse "", "credential") and
            std.mem.eql(u8, input.tenant orelse "", "tenant");
        return .{ .balance = alloc.dupe(u8, "10") catch null };
    }

    noinline fn writeDomainNotice(
        self: *CreditsCommandFakeApp,
        notice: types.SemanticNotice,
        _: bool,
    ) !void {
        self.notice_topic = notice.topic;
        self.notice_tone = notice.tone;
        try self.notice_body.appendSlice(self.alloc, notice.body);
    }
};

const ClearCommandFakeApp = struct {
    main_agent: struct {} = .{},
    clear_count: usize = 0,
    new_count: usize = 0,
    reset_count: usize = 0,

    fn clearSession(self: *ClearCommandFakeApp, _: anytype) !void {
        self.clear_count += 1;
    }

    fn newSession(self: *ClearCommandFakeApp) !void {
        self.new_count += 1;
    }

    fn resetSession(self: *ClearCommandFakeApp) !void {
        self.reset_count += 1;
    }
    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const HookJobFakeApp = struct {
    alloc: std.mem.Allocator,
    hook_job: app_hook_job_runtime.State = .{},
    shell: struct { render_requests: RenderRequestsFake = .{} } = .{},
    shown: std.ArrayList(u8) = .empty,

    const RenderRequestsFake = struct {
        fn request(_: *RenderRequestsFake, _: anytype) void {}
    };

    noinline fn writeDomainNotice(self: *HookJobFakeApp, notice: types.SemanticNotice, _: bool) !void {
        try self.shown.appendSlice(self.alloc, notice.body);
        try self.shown.append(self.alloc, '\n');
    }

    fn deinit(self: *HookJobFakeApp) void {
        self.hook_job.deinit();
        self.shown.deinit(self.alloc);
    }
};

const ClipboardCommandFakeApp = struct {
    const CopyOutcome = enum {
        copied,
        unavailable,
        failed,
    };

    const Session = struct {
        replies: []const []const u8 = &.{},

        fn copyReplies(self: *const Session, buffer: [][]const u8) []const []const u8 {
            var count: usize = 0;
            var i = self.replies.len;
            while (i > 0 and count < buffer.len) {
                i -= 1;
                if (self.replies[i].len == 0) continue;
                buffer[count] = self.replies[i];
                count += 1;
            }
            return buffer[0..count];
        }
    };

    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: struct {
        session: Session = .{},
    } = .{},
    copy_outcome: CopyOutcome = .copied,
    copy_calls: usize = 0,
    copied_text: ?[]u8 = null,
    last_topic: ?[]const u8 = null,
    last_tone: ?types.NoticeTone = null,
    last_body: ?[]const u8 = null,

    pub fn clipboard(self: *ClipboardCommandFakeApp) host.Clipboard {
        return .{
            .context = self,
            .copy_fn = copy,
        };
    }

    fn copy(raw_context: ?*anyopaque, text: []const u8) host.ClipboardError!bool {
        const self: *ClipboardCommandFakeApp = @ptrCast(@alignCast(raw_context.?));
        self.copy_calls += 1;
        switch (self.copy_outcome) {
            .copied => {
                const copied = self.alloc.dupe(u8, text) catch return error.CopyFailed;
                if (self.copied_text) |previous| self.alloc.free(previous);
                self.copied_text = copied;
                return true;
            },
            .unavailable => return false,
            .failed => return error.CopyFailed,
        }
    }

    fn deinit(self: *ClipboardCommandFakeApp) void {
        if (self.copied_text) |text| self.alloc.free(text);
    }

    noinline fn writeDomainNotice(
        self: *ClipboardCommandFakeApp,
        notice: types.SemanticNotice,
        _: bool,
    ) !void {
        self.last_topic = notice.topic;
        self.last_tone = notice.tone;
        self.last_body = notice.body;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const SkillsInstallReplayApp = struct {
    main_agent: struct {} = .{},
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    skills: skill_runtime.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    write_count: usize = 0,
    reload_count: usize = 0,
    last_tone: ?types.NoticeTone = null,

    fn skillsCommandProvider(_: *const SkillsInstallReplayApp) skill_commands.Provider {
        return test_builtin_skills.command_provider;
    }

    fn deinit(self: *SkillsInstallReplayApp) void {
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
    }

    pub fn requestSkillsRefresh(self: *SkillsInstallReplayApp) !u64 {
        self.reload_count += 1;
        self.skills.fresh_through_generation = self.reload_count;
        return self.reload_count;
    }

    pub noinline fn writeDomainNotice(self: *SkillsInstallReplayApp, notice: types.SemanticNotice, _: bool) !void {
        self.write_count += 1;
        self.last_tone = notice.tone;
        _ = try self.shell.appendSemanticNotice(self.alloc, notice);
    }
    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const ChangeCommandFakeApp = struct {
    alloc: std.mem.Allocator,
    main_agent: struct {
        change_tracker: change_tracker_mod.ChangeTracker = .{},
    } = .{},
    transcript: std.ArrayList(u8) = .empty,

    fn deinit(self: *ChangeCommandFakeApp) void {
        self.change_tracker.deinit(std.heap.c_allocator);
        self.transcript.deinit(self.alloc);
    }

    noinline fn writeDomainNotice(
        self: *ChangeCommandFakeApp,
        notice: types.SemanticNotice,
        _: bool,
    ) !void {
        try self.transcript.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const TokenPassReplyFakeApp = struct {
    const FakeModelCache = struct {
        token_pass_epoch: u32 = 0,
        status: token_pass.Status = .unknown,

        fn tokenPassStatus(self: *const FakeModelCache) token_pass.Status {
            return self.status;
        }

        pub fn observeTokenPassAnswer(self: *FakeModelCache, answer: token_pass.Answer, _: []const u8) void {
            self.status = if (answer == .has_pass) .active else .unknown;
        }
    };

    alloc: std.mem.Allocator,
    credits_lookup: credits_lookup.Lookup = .{},
    model_cache: FakeModelCache = .{},
    fetches: std.atomic.Value(usize) = .init(0),
    notices: usize = 0,

    fn deinit(self: *TokenPassReplyFakeApp) void {
        self.credits_lookup.deinit();
    }

    fn creditsProvider(self: *TokenPassReplyFakeApp) gateway_provider.CreditsProvider {
        return .{ .context = self, .fetch_fn = fetchCredits };
    }

    fn fetchCredits(
        raw: ?*anyopaque,
        alloc: std.mem.Allocator,
        _: gateway_provider.CreditsLookupInput,
    ) output_contracts.CreditsSnapshot {
        const self: *TokenPassReplyFakeApp = @ptrCast(@alignCast(raw.?));
        _ = self.fetches.fetchAdd(1, .seq_cst);
        return .{
            .balance = alloc.dupe(u8, "10") catch null,
            .token_pass = .{ .remaining = alloc.dupe(u8, "79.9") catch "" },
        };
    }

    fn adoptRenewedCredential(_: *TokenPassReplyFakeApp, _: *const credentials.Credential) !void {}

    fn writeDomainNotice(self: *TokenPassReplyFakeApp, _: types.SemanticNotice, _: bool) !void {
        self.notices += 1;
    }

    fn startLookup(self: *TokenPassReplyFakeApp) !void {
        try std.testing.expectEqual(credits_lookup.Start.started, try self.credits_lookup.start(
            self.creditsProvider(),
            .{ .credential = null, .tenant = null },
            null,
            self.model_cache.token_pass_epoch,
        ));
    }

    fn collectReply(self: *TokenPassReplyFakeApp) !void {
        while (self.credits_lookup.task != null) {
            try Handlers(TokenPassReplyFakeApp).collectCreditsFacts(self);
            std.Thread.yield() catch {};
        }
    }
};

const ThemeCommandTestApp = struct {
    pub const host_profile = runtime_profile.wasm;

    alloc: std.mem.Allocator,
    notices: std.ArrayList(u8) = .empty,

    fn deinit(self: *ThemeCommandTestApp) void {
        self.notices.deinit(self.alloc);
    }

    pub fn applyThemeSetting(_: *ThemeCommandTestApp, _: ?[]const u8) !bool {
        return true;
    }

    fn writeDomainNotice(self: *ThemeCommandTestApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.appendSlice(self.alloc, notice.body);
        try self.notices.append(self.alloc, '\n');
    }
};
