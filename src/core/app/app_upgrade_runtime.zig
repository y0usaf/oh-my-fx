const std = @import("std");
const agents = @import("../agents/agents.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_render_runtime = @import("app_render_runtime.zig");
const auto_upgrade = @import("../upgrade/auto_upgrade.zig");
const types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const upgrade_helpers = @import("../upgrade/upgrade_helpers.zig");
const composer_stash = @import("../input/composer_stash.zig");
const core_input_runtime = @import("../input/runtime.zig");
const ui_input_runtime = @import("../../ui/input/runtime.zig");

pub const ApplyOutcome = enum {
    not_ready,
    unavailable,
    relaunch_requested,
    waiting,
    restart_cancelled,
};

const CurrentExecutablePathFn = *const fn (
    ?*anyopaque,
    []u8,
) upgrade_helpers.ExecutablePathError![]const u8;

pub const Deps = struct {
    ctx: ?*anyopaque = null,
    current_executable_path: CurrentExecutablePathFn = currentExecutablePathDefault,
};

const restart_waits_notice = "update ready · restarts when the turn stops · ctrl+g cancel · esc esc stop turn · /quit skip";
const restart_cancelled_notice = "restart cancelled; Ctrl+G restarts for the update later";
const restart_releasing_notice = "fx is restarting for the update now";
const restart_held_submit_notice = "fx restarts for the update once the prompt is empty; clear it, or send it after the restart";
const restart_when_idle_notice = "update ready · restarts when idle · ctrl+g cancel · /quit skip";

pub const idle_restart_quiet_ms: i64 = 2000;
const idle_quiet_env_name = "FX_TEST_UPGRADE_IDLE_QUIET_MS";

fn idleRestartQuietMs() i64 {
    return parseIdleRestartQuietMs(io_mod.getenv(idle_quiet_env_name));
}

fn parseIdleRestartQuietMs(text: ?[]const u8) i64 {
    const value = text orelse return idle_restart_quiet_ms;
    const ms = std.fmt.parseInt(u32, value, 10) catch return idle_restart_quiet_ms;
    return if (ms > 0) @intCast(ms) else idle_restart_quiet_ms;
}

fn supportsYield(comptime App: type) bool {
    return runtime_profile.allows(App, .auto_upgrade) and @hasDecl(App, "anyTurnRunning") and @hasDecl(App, "requestTurnYields") and
        @hasDecl(App, "anyTurnUnheld") and @hasDecl(App, "releaseTurnYields") and @hasDecl(App, "cancelTurnYields") and
        @hasDecl(App, "cancelResumeHandoffForUpgrade") and
        @hasField(App, "upgrader") and @hasField(@FieldType(App, "upgrader"), "restart");
}

pub const PromptRestart = enum {
    go,
    go_release_held_turns,
    stay,
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn applyReadyUpgrade(app: *App, agent: *AppAgent) !void {
            _ = try applyReadyUpgradeWithDeps(app, agent, .{});
        }

        pub fn collectUpgradeFacts(app: *App) void {
            finishWaitingRestart(app);
            if (!autoUpgradeEnabled(app)) return;

            if (comptime @hasField(App, "upgrader")) {
                if (comptime @hasDecl(@TypeOf(app.upgrader), "takeRenderDirty")) {
                    if (app.upgrader.takeRenderDirty()) requestFooterRender(app);
                }
            }
            const now_ms = currentTimestampMs(app);
            syncReadySince(app, now_ms);
            _ = tryIdleAutoUpgrade(
                app,
                agents.screenAgentOf(app),
                now_ms,
                idleRestartQuietMs(),
                .{},
            );
        }

        fn syncReadySince(app: *App, now_ms: i64) void {
            if (comptime !(@hasField(App, "upgrader") and
                @hasField(@FieldType(App, "upgrader"), "ready_since_ms")))
            {
                return;
            }
            if (app.upgrader.getState() == auto_upgrade.State.ready) {
                if (app.upgrader.ready_since_ms == null) app.upgrader.ready_since_ms = now_ms;
            } else {
                app.upgrader.ready_since_ms = null;
            }
        }

        pub fn noteUserInput(app: *App, now_ms: i64) void {
            if (comptime @hasField(App, "upgrader") and
                @hasField(@FieldType(App, "upgrader"), "last_user_input_ms"))
            {
                app.upgrader.last_user_input_ms = now_ms;
            }
        }

        fn finishWaitingRestart(app: *App) void {
            if (comptime !supportsYield(App)) return;
            switch (app.upgrader.restart) {
                .none => return,
                .waiting => {
                    if (app.anyTurnUnheld() or draftPending(app)) return;
                    if (terminalInputWaiting(app)) {
                        debug_trace.logf("upgrade", "event=restart_release_waits_for_typed_input", .{});
                        return;
                    }
                    app.releaseTurnYields();
                    app.upgrader.restart = .releasing;
                    clearReleaseNotices(app);
                    debug_trace.logf("upgrade", "event=restart_releases_held_turns", .{});
                },
                .releasing => {},
                .when_idle => if (!idleForRestart(app)) return,
            }
            if (app.anyTurnRunning() or draftPending(app)) return;
            if (terminalInputWaiting(app)) {
                debug_trace.logf("upgrade", "event=restart_waits_for_typed_input", .{});
                return;
            }
            if (!handOffForIdleRestart(app)) return;
            app.upgrader.restart = .none;
            if (comptime @hasDecl(App, "logHeldWorkForRestart")) app.logHeldWorkForRestart();
            debug_trace.logf("upgrade", "event=restart_after_yield", .{});
            if (comptime @hasField(App, "should_exit")) app.should_exit = true;
            requestFooterRender(app);
        }

        pub fn restartWhenIdleForPrompt(app: *App) PromptRestart {
            switch (app.upgrader.restart) {
                .none, .when_idle => return .go,
                .releasing => return .stay,
                .waiting => {
                    app.upgrader.restart = .when_idle;
                    debug_trace.logf("upgrade", "event=restart_waits_for_idle reason=prompt_sent", .{});
                    requestFooterRender(app);
                    return .go_release_held_turns;
                },
            }
        }

        pub fn writeHeldPromptNotice(app: *App) !void {
            try writeOncePerRelease(app, "held_prompt_noted", restart_held_submit_notice);
        }

        fn writeOncePerRelease(app: *App, comptime field: []const u8, body: []const u8) !void {
            const tracked = comptime @hasField(@FieldType(App, "upgrader"), field);
            if (comptime tracked) {
                if (@field(app.upgrader, field)) return;
            }
            try writeUpgradeNotice(app, .neutral, body);
            if (comptime tracked) @field(app.upgrader, field) = true;
        }

        fn clearReleaseNotices(app: *App) void {
            inline for (.{ "held_prompt_noted", "releasing_noted" }) |field| {
                if (comptime @hasField(@FieldType(App, "upgrader"), field)) @field(app.upgrader, field) = false;
            }
        }

        fn terminalInputWaiting(app: *App) bool {
            if (comptime !@hasField(App, "terminal")) return false;
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (app.terminal_input_runtime.hasPendingTerminalInput()) return true;
            }
            const state = app.terminal.peekInput() catch |err| {
                debug_trace.logf("upgrade", "event=restart_input_poll_failed err={s}", .{@errorName(err)});
                return false;
            };
            return state.readable or state.closed();
        }

        fn idleForRestart(app: *App) bool {
            return nothingWaitsOnPerson(app, agents.screenAgentOf(app));
        }

        fn restartBlocked(app: *App, agent: *AppAgent) bool {
            return !nothingElseWaitsOnPerson(app, agent) or !queuedWorkSurvivesRestart(agent);
        }

        fn nothingWaitsOnPerson(app: *App, agent: *AppAgent) bool {
            return nothingElseWaitsOnPerson(app, agent) and queuedPromptsNotice(agent) == null;
        }

        fn nothingElseWaitsOnPerson(app: *App, agent: *AppAgent) bool {
            if (upgradeUnavailableNotice(app, agent) != null) return false;
            if (hasDeferredSessionInput(app)) return false;
            if (menuOrPickerActive(app, agent)) return false;
            var name_buf: [32]u8 = undefined;
            if (comptime @hasDecl(App, "needsUserElsewhere")) {
                if (app.needsUserElsewhere(&name_buf) != null) return false;
            }
            if (comptime @hasDecl(App, "queuedWorkElsewhere")) {
                if (app.queuedWorkElsewhere(&name_buf) != null) return false;
            }
            return true;
        }

        fn queuedWorkSurvivesRestart(agent: *AppAgent) bool {
            if (comptime agents.hasAgentField(App, "worker")) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "queuedWorkSurvivesRestart")) {
                    return agent.worker.queuedWorkSurvivesRestart();
                }
            }
            return queuedPromptsNotice(agent) == null;
        }

        fn queuedPromptsNotice(agent: *AppAgent) ?[]const u8 {
            if (comptime agents.hasAgentField(App, "worker")) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "queuedPromptCount")) {
                    if (agent.worker.queuedPromptCount() > 0) return "update is unavailable while prompts are queued";
                }
            }
            return null;
        }

        fn writeRefusal(app: *App, agent: *AppAgent) !bool {
            if (upgradeUnavailableNotice(app, agent) orelse queuedPromptsNotice(agent)) |notice| {
                try writeUpgradeNotice(app, .neutral, notice);
                return true;
            }
            if (comptime @hasDecl(App, "needsUserElsewhere")) {
                var name_buf: [32]u8 = undefined;
                if (app.needsUserElsewhere(&name_buf)) |busy| {
                    const notice = try app.alloc.print("update is unavailable while {s} {s}", .{ busy.name, busyPhrase(busy.doing) });
                    defer app.alloc.free(notice);
                    try writeUpgradeNotice(app, .neutral, notice);
                    return true;
                }
            }
            if (comptime @hasDecl(App, "queuedWorkElsewhere")) {
                var queue_name_buf: [32]u8 = undefined;
                if (app.queuedWorkElsewhere(&queue_name_buf)) |name| {
                    const notice = try app.alloc.print("update unavailable · {s} has queued prompts", .{name});
                    defer app.alloc.free(notice);
                    try writeUpgradeNotice(app, .neutral, notice);
                    return true;
                }
            }
            return false;
        }

        fn handOffForIdleRestart(app: *App) bool {
            if (anyAgentHoldsUpgradeHandoff(app)) return true;
            const agent = agents.screenAgentOf(app);
            app.prepareResumeHandoffForUpgrade(agent) catch |err| {
                app.upgrader.cancelRestart();
                debug_trace.logf("upgrade", "event=restart_cancelled reason=handoff_unavailable err={s}", .{@errorName(err)});
                const notice = app.alloc.print(
                    "restart for the update cancelled because this conversation is not safely resumable: {s}; press Ctrl+G to try again",
                    .{@errorName(err)},
                ) catch return false;
                defer app.alloc.free(notice);
                writeUpgradeNotice(app, .@"error", notice) catch |notice_err| {
                    debug_trace.logf("upgrade", "event=notice_unavailable err={s}", .{@errorName(notice_err)});
                };
                return false;
            };
            app.requestResumeHandoffForUpgrade(agent);
            return true;
        }

        fn anyAgentHoldsUpgradeHandoff(app: *App) bool {
            if (holdsUpgradeHandoff(&app.main_agent)) return true;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (holdsUpgradeHandoff(&child.agent)) return true;
                }
            }
            return false;
        }

        fn holdsUpgradeHandoff(agent: *const AppAgent) bool {
            if (comptime agents.hasAgentField(App, "upgrade_handoff")) return agent.upgrade_handoff;
            if (comptime agents.hasAgentField(App, "session_persistence") and
                @hasField(@FieldType(AppAgent, "session_persistence"), "resume_handoff_intent"))
            {
                return agent.session_persistence.resume_handoff_intent == .upgrade_requested;
            }
            return false;
        }

        fn draftNotice(app: *App, agent: *AppAgent) ?[]const u8 {
            const other_screen_draft_notice = "submit or clear the prompt on another screen before updating";
            if (comptime @hasField(App, "input_runtime")) {
                if (app.input_runtime.paste.active()) return "finish the paste before updating";
                if (app.input_runtime.composerHoldsInput()) return "submit or clear the current prompt before updating";
            }
            if (comptime agents.hasAgentField(App, "pending_images")) {
                if (pendingImagesAnyAgent(app) or agent.pending_images.items.len > 0) {
                    return "submit or clear pending images before updating";
                }
            }
            if (comptime @hasField(App, "input_runtime") and
                @hasDecl(@FieldType(App, "input_runtime"), "hasStashedDraft"))
            {
                if (app.input_runtime.hasStashedDraft()) return other_screen_draft_notice;
            }
            if (app_agents_runtime.Runtime(App).anyStashedDraft(app)) {
                return other_screen_draft_notice;
            }
            if (submissionPending(app)) return "update is unavailable while a sent prompt waits to go out";
            return null;
        }

        fn draftPending(app: *App) bool {
            return draftNotice(app, agents.screenAgentOf(app)) != null;
        }

        fn submissionPending(app: *const App) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            if (app.main_agent.submission.pending != null) return true;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.submission.pending != null) return true;
                }
            }
            return false;
        }

        fn pendingImagesAnyAgent(app: *const App) bool {
            if (comptime !agents.hasAgentField(App, "pending_images")) return false;
            if (app.main_agent.pending_images.items.len > 0) return true;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.pending_images.items.len > 0) return true;
                }
            }
            return false;
        }

        pub fn applyReadyUpgradeWithDeps(
            app: *App,
            agent: *AppAgent,
            deps: Deps,
        ) !ApplyOutcome {
            if (comptime !runtime_profile.allows(App, .auto_upgrade)) {
                try writeUpgradeNotice(app, .neutral, "auto-upgrade is disabled");
                return .not_ready;
            }
            if (comptime supportsYield(App)) {
                switch (app.upgrader.restart) {
                    .none => {},
                    .waiting, .when_idle => {
                        try cancelWaitingRestart(app);
                        return .restart_cancelled;
                    },
                    .releasing => {
                        try writeOncePerRelease(app, "releasing_noted", restart_releasing_notice);
                        return .waiting;
                    },
                }
            }
            if (comptime !supportsYield(App)) {
                if (try writeRefusal(app, agent)) return .unavailable;
            }

            if (!autoUpgradeEnabled(app)) {
                try writeUpgradeNotice(app, .neutral, "auto-upgrade is disabled");
                return .not_ready;
            }

            if (comptime @hasField(App, "upgrader")) {
                if (app.upgrader.getState() != auto_upgrade.State.ready) {
                    try writeUpgradeNotice(app, .neutral, "no installed update is ready");
                    return .not_ready;
                }
            }

            app.prepareResumeHandoffForUpgrade(agent) catch |err| {
                const notice = try app.alloc.print(
                    "update paused because this conversation is not safely resumable: {s}; run `fx doctor` for recovery guidance",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try writeUpgradeNotice(app, .@"error", notice);
                return .unavailable;
            };

            var executable_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const executable_path = deps.current_executable_path(
                deps.ctx,
                &executable_buf,
            ) catch |err| {
                const notice = try app.alloc.print(
                    "update installed, but the executable path could not be resolved: {s}; restart fx manually",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try writeUpgradeNotice(app, .@"error", notice);
                return .unavailable;
            };

            app.requestUpgradeRelaunch(executable_path) catch |err| {
                const notice = try app.alloc.print(
                    "update installed, but relaunch could not be prepared: {s}; restart fx manually",
                    .{@errorName(err)},
                );
                defer app.alloc.free(notice);
                try writeUpgradeNotice(app, .@"error", notice);
                return .unavailable;
            };
            app.requestResumeHandoffForUpgrade(agent);
            if (comptime supportsYield(App)) {
                if (restartBlocked(app, agent)) {
                    app.upgrader.restart = .when_idle;
                    debug_trace.logf("upgrade", "event=restart_waits_for_idle reason=busy", .{});
                    try writeUpgradeNotice(app, .neutral, restart_when_idle_notice);
                    return .waiting;
                }
                if (app.anyTurnRunning()) {
                    app.requestTurnYields();
                    if (restartBlocked(app, agent)) {
                        if (comptime @hasDecl(App, "cancelTurnYields")) app.cancelTurnYields();
                        app.upgrader.restart = .when_idle;
                        debug_trace.logf("upgrade", "event=restart_waits_for_idle reason=queued_after_ask", .{});
                        try writeUpgradeNotice(app, .neutral, restart_when_idle_notice);
                        return .waiting;
                    }
                    app.upgrader.restart = .waiting;
                    debug_trace.logf("upgrade", "event=restart_waits_for_turns", .{});
                    try writeUpgradeNotice(app, .neutral, restart_waits_notice);
                    return .waiting;
                }
            }
            if (comptime @hasField(App, "should_exit")) app.should_exit = true;
            return .relaunch_requested;
        }

        fn cancelWaitingRestart(app: *App) !void {
            app.upgrader.cancelRestart();
            app.cancelTurnYields();
            cancelUpgradeHandoffs(app);
            debug_trace.logf("upgrade", "event=restart_cancelled", .{});
            try writeUpgradeNotice(app, .neutral, restart_cancelled_notice);
        }

        pub fn takeRelaunchForExit(app: *App) ?auto_upgrade.RelaunchRequest {
            if (app.upgrader.restart != .none) {
                debug_trace.logf("upgrade", "event=upgrade_handoffs_dropped reason=exit_while_restart_waits", .{});
                cancelUpgradeHandoffs(app);
            }
            return app.upgrader.takeRelaunchRequest();
        }

        fn cancelUpgradeHandoffs(app: *App) void {
            app.cancelResumeHandoffForUpgrade(&app.main_agent);
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| app.cancelResumeHandoffForUpgrade(&child.agent);
            }
        }

        fn busyPhrase(doing: app_agents_runtime.Busiest) []const u8 {
            return switch (doing) {
                .needs_approval => "needs approval",
                .has_question => "has a question",
                .needs_you => "needs you",
                .working, .idle => unreachable,
            };
        }

        fn upgradeUnavailableNotice(app: *App, agent: *AppAgent) ?[]const u8 {
            if (comptime agents.hasAgentField(App, "stream") and !supportsYield(App)) {
                if (agent.stream.active) return "update is unavailable until the response finishes";
            }
            if (comptime agents.hasAgentField(App, "question_prompt")) {
                if (agent.question_prompt.isActive()) return "update is unavailable while a question is open";
            }
            if (comptime agents.hasAgentField(App, "approval_prompt")) {
                if (agent.approval_prompt.isActive()) return "update is unavailable while an approval is open";
            }
            if (comptime @hasField(App, "auth") and
                @hasDecl(@TypeOf(app.auth), "apiKeyEntryActive"))
            {
                if (app.auth.apiKeyEntryActive()) return "update is unavailable during API key entry";
            }
            if (comptime @hasField(App, "subagents")) {
                if (app.subagents.isViewActive()) return "close the subagent view before updating";
            }
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (agent.session_persistence.session_picker.active) return "close the session picker before updating";
            }
            if (comptime @hasField(App, "terminal")) {
                if (app.terminal.fullTranscriptScreenActive()) return "close the transcript view before updating";
            }
            if (draftNotice(app, agent)) |notice| return notice;
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (app.terminal_input_runtime.hasPendingTerminalAction()) return "finish the key sequence before updating";
            }
            return null;
        }

        fn autoUpgradeEnabled(app: *const App) bool {
            if (comptime @hasField(App, "auto_upgrade_enabled")) {
                return app.auto_upgrade_enabled;
            }
            return true;
        }

        fn writeUpgradeNotice(app: *App, tone: types.NoticeTone, body: []const u8) !void {
            try app.writeDomainNotice(.{
                .topic = "update",
                .tone = tone,
                .body = body,
            }, true);
            requestFooterRender(app);
        }

        fn requestFooterRender(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        fn currentTimestampMs(app: *const App) i64 {
            if (comptime @hasField(App, "test_now_ms")) {
                if (app.test_now_ms) |now_ms| return now_ms;
            }
            return io_mod.milliTimestamp();
        }

        fn hasRunningShellOrTtySession(app: *App) bool {
            if (comptime agents.hasAgentField(App, "managed_executions")) {
                if (app.main_agent.managed_executions.hasRunningExecution()) return true;
                if (comptime @hasField(App, "child_agents")) {
                    for (app.child_agents.items) |child| {
                        if (child.agent.managed_executions.hasRunningExecution()) return true;
                    }
                }
            }
            if (comptime @hasField(App, "terminal_client") and
                @hasDecl(@FieldType(App, "terminal_client"), "hasRunningSession"))
            {
                if (app.terminal_client.hasRunningSession()) return true;
            }
            return false;
        }

        fn idleRestartQuietElapsed(app: *const App, now_ms: i64, quiet_ms: i64) bool {
            if (comptime @hasField(App, "upgrader") and
                @hasField(@FieldType(App, "upgrader"), "ready_since_ms"))
            {
                const ready_ms = app.upgrader.ready_since_ms orelse return false;
                if (now_ms - ready_ms < quiet_ms) return false;
            }
            if (comptime @hasField(App, "upgrader") and
                @hasField(@FieldType(App, "upgrader"), "last_user_input_ms"))
            {
                if (app.upgrader.last_user_input_ms) |last_ms| {
                    if (now_ms - last_ms < quiet_ms) return false;
                }
            }
            return true;
        }

        fn hasDeferredSessionInput(app: *const App) bool {
            if (comptime @hasField(App, "terminal_input_runtime") and
                @hasDecl(@FieldType(App, "terminal_input_runtime"), "hasDeferredSessionInput"))
            {
                return app.terminal_input_runtime.hasDeferredSessionInput();
            }
            return false;
        }

        fn menuOrPickerActive(app: *const App, agent: *const AppAgent) bool {
            if (comptime @hasDecl(App, "anyMenuOrPickerActive")) {
                return app.anyMenuOrPickerActive(agent);
            }
            return app_render_runtime.Runtime(App).anyMenuOrPickerActive(app, agent);
        }

        fn isIdleForAutoRestart(
            app: *App,
            agent: *AppAgent,
            now_ms: i64,
            quiet_ms: i64,
        ) bool {
            if (comptime !runtime_profile.allows(App, .auto_upgrade)) return false;
            if (!autoUpgradeEnabled(app)) return false;
            if (comptime @hasField(App, "should_exit")) {
                if (app.should_exit) return false;
            }
            if (comptime @hasField(App, "upgrader")) {
                if (app.upgrader.getState() != auto_upgrade.State.ready) return false;
                if (comptime @hasField(@FieldType(App, "upgrader"), "restart")) {
                    if (app.upgrader.restart != .none) return false;
                }
                if (comptime @hasField(@FieldType(App, "upgrader"), "auto_restart_failed")) {
                    if (app.upgrader.auto_restart_failed) return false;
                }
            }
            if (comptime @hasDecl(App, "anyTurnRunning")) {
                if (app.anyTurnRunning()) return false;
            }
            if (comptime agents.hasAgentField(App, "stream")) {
                if (agent.stream.active) return false;
            }
            if (!nothingWaitsOnPerson(app, agent)) return false;
            if (hasRunningShellOrTtySession(app)) return false;
            return idleRestartQuietElapsed(app, now_ms, quiet_ms);
        }

        fn tryIdleAutoUpgrade(
            app: *App,
            agent: *AppAgent,
            now_ms: i64,
            quiet_ms: i64,
            deps: Deps,
        ) bool {
            if (!isIdleForAutoRestart(app, agent, now_ms, quiet_ms)) return false;
            const outcome = applyReadyUpgradeWithDeps(app, agent, deps) catch |err| {
                debug_trace.logf("upgrade", "event=idle_auto_restart_failed err={s}", .{@errorName(err)});
                var msg_buf: [192]u8 = undefined;
                const msg = std.mem.print(
                    &msg_buf,
                    "automatic restart failed ({s}); press ctrl+g or restart fx manually",
                    .{@errorName(err)},
                ) catch "automatic restart failed; press ctrl+g or restart fx manually";
                writeUpgradeNotice(app, .@"error", msg) catch {};
                if (comptime @hasField(App, "upgrader") and
                    @hasField(@FieldType(App, "upgrader"), "auto_restart_failed"))
                {
                    app.upgrader.auto_restart_failed = true;
                }
                return false;
            };
            if (outcome != .relaunch_requested) {
                if (comptime @hasField(App, "upgrader") and
                    @hasField(@FieldType(App, "upgrader"), "auto_restart_failed"))
                {
                    app.upgrader.auto_restart_failed = true;
                }
                return false;
            }
            debug_trace.logf("upgrade", "event=idle_auto_restart_started", .{});
            return true;
        }
    };
}

fn currentExecutablePathDefault(
    _: ?*anyopaque,
    executable_buf: []u8,
) upgrade_helpers.ExecutablePathError![]const u8 {
    return upgrade_helpers.currentExecutablePath(executable_buf);
}

const TestUpgrader = struct {
    state: auto_upgrade.State = .idle,
    stop_count: usize = 0,
    render_dirty: bool = false,
    restart: auto_upgrade.RestartWait = .none,
    held_prompt_noted: bool = false,
    releasing_noted: bool = false,
    cancel_count: usize = 0,
    last_user_input_ms: ?i64 = null,
    ready_since_ms: ?i64 = null,
    auto_restart_failed: bool = false,

    fn getState(self: *TestUpgrader) auto_upgrade.State {
        return self.state;
    }

    fn stop(self: *TestUpgrader) void {
        self.stop_count += 1;
    }

    fn cancelRestart(self: *TestUpgrader) void {
        self.cancel_count += 1;
        self.restart = .none;
    }

    fn takeRelaunchRequest(_: *TestUpgrader) ?auto_upgrade.RelaunchRequest {
        return null;
    }

    pub fn takeRenderDirty(self: *TestUpgrader) bool {
        const dirty = self.render_dirty;
        self.render_dirty = false;
        return dirty;
    }
};

const TestWorker = struct {
    queued_count: usize = 0,
    queue_survives_restart: bool = true,
    shutdown_count: usize = 0,

    pub fn queuedPromptCount(self: *const TestWorker) usize {
        return self.queued_count;
    }

    pub fn queuedWorkSurvivesRestart(self: *const TestWorker) bool {
        return self.queue_survives_restart;
    }

    fn requestShutdown(self: *TestWorker) void {
        self.shutdown_count += 1;
    }
};

const TestTerminalInputRuntime = struct {
    terminal_action_pending: bool = false,
    input_pending: bool = false,
    inner: ui_input_runtime.Runtime = .{},

    fn deinit(self: *TestTerminalInputRuntime, alloc: std.mem.Allocator) void {
        self.inner.deinit(alloc);
    }

    fn hasPendingTerminalAction(self: *const TestTerminalInputRuntime) bool {
        return self.terminal_action_pending;
    }

    fn hasPendingTerminalInput(self: *const TestTerminalInputRuntime) bool {
        return self.input_pending;
    }

    pub fn hasDeferredSessionInput(self: *const TestTerminalInputRuntime) bool {
        return self.inner.hasDeferredSessionInput();
    }
};

const TestRenderRequests = struct {
    footer_count: usize = 0,

    fn request(self: *TestRenderRequests, reason: anytype) void {
        if (reason == .footer) self.footer_count += 1;
    }
};

const TestShell = struct {
    render_requests: TestRenderRequests = .{},
};

const TestToggle = struct {
    active: bool = false,

    pub fn isActive(self: *const TestToggle) bool {
        return self.active;
    }
};

const TestSessionPersistence = struct {
    session_picker: struct { active: bool = false } = .{},
    fork_menu: struct {
        active_flag: bool = false,
        pub fn active(self: *const @This()) bool {
            return self.active_flag;
        }
    } = .{},
};

const TestManagedExecutions = struct {
    running: bool = false,

    pub fn hasRunningExecution(self: *const TestManagedExecutions) bool {
        return self.running;
    }
};

const TestAuth = struct {
    api_key_entry: bool = false,
    picker_active: bool = false,

    pub fn apiKeyEntryActive(self: *const TestAuth) bool {
        return self.api_key_entry;
    }

    pub fn pickerView(self: *const TestAuth) struct { active: bool = false } {
        return .{ .active = self.picker_active };
    }
};

const TestSubagents = struct {
    view_active: bool = false,

    pub fn isViewActive(self: *const TestSubagents) bool {
        return self.view_active;
    }
};

const TestTerminal = struct {
    full_transcript_active: bool = false,
    readable: bool = false,
    hung_up: bool = false,

    const PollResult = struct {
        readable: bool,
        hung_up: bool,

        fn closed(self: PollResult) bool {
            return self.hung_up;
        }
    };

    pub fn fullTranscriptScreenActive(self: *const TestTerminal) bool {
        return self.full_transcript_active;
    }

    fn peekInput(self: TestTerminal) !PollResult {
        return .{ .readable = self.readable, .hung_up = self.hung_up };
    }
};

const TestTerminalClient = struct {
    running: bool = false,

    pub fn hasRunningSession(self: *const TestTerminalClient) bool {
        return self.running;
    }
};

const TestAgent = struct {
    worker: TestWorker = .{},
    stream: struct { active: bool = false } = .{},
    submission: struct { pending: ?u8 = null } = .{},
    pending_images: std.ArrayList(u8) = .empty,
    question_prompt: TestToggle = .{},
    approval_prompt: TestToggle = .{},
    session_persistence: TestSessionPersistence = .{},
    managed_executions: TestManagedExecutions = .{},
    role: enum { instance, subagent } = .instance,
    upgrade_handoff: bool = false,
};

const TestScreenSlot = struct {
    draft: composer_stash.State = .{},
};

const TestChild = struct {
    agent: TestAgent = .{},
    screen: TestScreenSlot = .{},
};

const TestApp = struct {
    alloc: std.mem.Allocator,
    auto_upgrade_enabled: bool = true,
    upgrader: TestUpgrader = .{},
    main_agent: TestAgent = .{},
    screen_owner: ?*TestAgent = null,
    child_agents: std.ArrayList(*TestChild) = .empty,
    main_screen: TestScreenSlot = .{},
    instances: struct {
        agents_menu: struct {
            open: bool = false,
            draft: ?composer_stash.State = null,
        } = .{},
    } = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: TestTerminalInputRuntime = .{},
    model_cache: struct { menu: struct { active: bool = false } = .{} } = .{},
    skills: struct {
        active: bool = false,
        pub fn menuVisible(self: *const @This()) bool {
            return self.active;
        }
    } = .{},
    mcp: struct { host_menu: struct { active: bool = false } = .{} } = .{},
    auth: TestAuth = .{},
    subagents: TestSubagents = .{},
    terminal: TestTerminal = .{},
    terminal_client: TestTerminalClient = .{},
    shell: TestShell = .{},
    should_exit: bool = false,
    session_id: ?[]const u8 = "session-123",
    test_now_ms: ?i64 = null,
    notices: std.ArrayList(u8) = .empty,
    notice_count: usize = 0,
    last_notice_tone: ?types.NoticeTone = null,
    notice_fail_once: bool = false,
    notice_fail_always: bool = false,
    prepare_count: usize = 0,
    request_handoff_count: usize = 0,
    relaunch_path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    relaunch_path_len: usize = 0,
    prepare_error: ?anyerror = null,
    relaunch_error: ?error{NameTooLong} = null,
    needs_user_elsewhere: ?app_agents_runtime.BusyAgent = null,
    queued_elsewhere: ?[]const u8 = null,
    queued_on_yield_request: ?[]const u8 = null,
    turn_running: bool = false,
    yield_request_count: usize = 0,
    held_work_logs: usize = 0,
    turn_held: bool = false,
    release_count: usize = 0,
    cancel_yield_count: usize = 0,
    cancel_handoff_count: usize = 0,

    fn deinit(self: *TestApp) void {
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.main_screen.draft.deinit(self.alloc);
        if (self.instances.agents_menu.draft) |*draft| draft.deinit(self.alloc);
        self.main_agent.pending_images.deinit(self.alloc);
        for (self.child_agents.items) |child| {
            child.agent.pending_images.deinit(self.alloc);
            child.screen.draft.deinit(self.alloc);
        }
        self.notices.deinit(self.alloc);
        self.child_agents.deinit(self.alloc);
    }

    fn prepareResumeHandoffForUpgrade(self: *TestApp, _: anytype) !void {
        self.prepare_count += 1;
        if (self.session_id == null) return error.SessionPersistenceUnavailable;
        if (self.prepare_error) |err| return err;
    }

    fn requestUpgradeRelaunch(self: *TestApp, executable_path: []const u8) !void {
        if (self.relaunch_error) |err| return err;
        if (executable_path.len > self.relaunch_path.len) return error.NameTooLong;
        @memcpy(self.relaunch_path[0..executable_path.len], executable_path);
        self.relaunch_path_len = executable_path.len;
    }

    fn requestResumeHandoffForUpgrade(self: *TestApp, asked: *TestAgent) void {
        self.request_handoff_count += 1;
        asked.upgrade_handoff = true;
    }

    pub fn needsUserElsewhere(self: *TestApp, _: []u8) ?app_agents_runtime.BusyAgent {
        return self.needs_user_elsewhere;
    }

    pub fn queuedWorkElsewhere(self: *TestApp, _: []u8) ?[]const u8 {
        return self.queued_elsewhere;
    }

    pub fn anyTurnRunning(self: *TestApp) bool {
        return self.turn_running;
    }

    pub fn requestTurnYields(self: *TestApp) void {
        self.yield_request_count += 1;
        if (self.queued_on_yield_request) |name| self.queued_elsewhere = name;
    }

    pub fn anyTurnUnheld(self: *TestApp) bool {
        return self.turn_running and !self.turn_held;
    }

    pub fn releaseTurnYields(self: *TestApp) void {
        self.release_count += 1;
    }

    pub fn cancelTurnYields(self: *TestApp) void {
        self.cancel_yield_count += 1;
    }

    pub fn cancelResumeHandoffForUpgrade(self: *TestApp, asked: *TestAgent) void {
        self.cancel_handoff_count += 1;
        asked.upgrade_handoff = false;
    }

    pub fn logHeldWorkForRestart(self: *TestApp) void {
        self.held_work_logs += 1;
    }

    fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        if (self.notice_fail_always) return error.WriteNoticeFailed;
        if (self.notice_fail_once) {
            self.notice_fail_once = false;
            return error.WriteNoticeFailed;
        }
        self.notice_count += 1;
        self.last_notice_tone = notice.tone;
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return self.screen_owner orelse &self.main_agent;
    }
};

const StreamOnlyApp = struct {
    alloc: std.mem.Allocator,
    main_agent: struct {
        stream: struct { active: bool = false } = .{},
    } = .{},
    notices: std.ArrayList(u8) = .empty,

    fn prepareResumeHandoffForUpgrade(_: *StreamOnlyApp, _: anytype) !void {}
    fn requestUpgradeRelaunch(_: *StreamOnlyApp, _: []const u8) !void {}
    fn requestResumeHandoffForUpgrade(_: *StreamOnlyApp, _: anytype) void {}

    fn writeDomainNotice(self: *StreamOnlyApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: *StreamOnlyApp) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const TestDepsState = struct {
    path_count: usize = 0,
    path_error: ?upgrade_helpers.ExecutablePathError = null,

    fn deps(self: *TestDepsState) Deps {
        return .{
            .ctx = self,
            .current_executable_path = currentExecutablePathForTest,
        };
    }
};

fn currentExecutablePathForTest(
    ctx: ?*anyopaque,
    executable_buf: []u8,
) upgrade_helpers.ExecutablePathError![]const u8 {
    const state: *TestDepsState = @ptrCast(@alignCast(ctx.?));
    state.path_count += 1;
    if (state.path_error) |err| return err;
    const executable_path = "/tmp/fx-upgraded";
    if (executable_path.len > executable_buf.len) return error.PathTooLong;
    @memcpy(executable_buf[0..executable_path.len], executable_path);
    return executable_buf[0..executable_path.len];
}

const NoUpgradeUpgrader = struct {
    state: auto_upgrade.State = .ready,
    restart: auto_upgrade.RestartWait = .none,

    fn getState(self: *NoUpgradeUpgrader) auto_upgrade.State {
        return self.state;
    }
};

const NoUpgradeHostApp = struct {
    pub const host_profile = runtime_profile.wasm;

    alloc: std.mem.Allocator,
    main_agent: struct {} = .{},
    upgrader: NoUpgradeUpgrader = .{},
    notices: std.ArrayList(u8) = .empty,
    turn_running: bool = false,
    yield_request_count: usize = 0,

    pub fn anyTurnRunning(self: *NoUpgradeHostApp) bool {
        return self.turn_running;
    }

    pub fn requestTurnYields(self: *NoUpgradeHostApp) void {
        self.yield_request_count += 1;
    }

    fn prepareResumeHandoffForUpgrade(_: *NoUpgradeHostApp, _: anytype) !void {}
    fn requestUpgradeRelaunch(_: *NoUpgradeHostApp, _: []const u8) !void {}
    fn requestResumeHandoffForUpgrade(_: *NoUpgradeHostApp, _: anytype) void {}

    fn writeDomainNotice(self: *NoUpgradeHostApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: *NoUpgradeHostApp) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};
