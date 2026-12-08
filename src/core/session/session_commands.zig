const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const agents = @import("../agents/agents.zig");
const app_permission_runtime = @import("../app/app_permission_runtime.zig");
const app_session_runtime = @import("../app/app_session_runtime.zig");
const app_agent_runtime = @import("../app/app_agent_runtime.zig");
const app_hook_gate_runtime = @import("../app/app_hook_gate_runtime.zig");
const runtime_user_hooks = @import("../agent/runtime/user_hooks.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const collections = @import("../shared/collections.zig");
const config_runtime = @import("../config/config_runtime.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const setting_change = @import("../config/setting_change.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const host = @import("../hosts/host.zig");
const io_mod = @import("../shared/io.zig");
const model_cache_runtime = @import("../app/model_cache_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const output_contracts = @import("../output/output_contracts.zig");
const permissions = @import("../permissions/permissions.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const prompt_history_runtime = @import("../app/prompt_history_runtime.zig");
const provider_runtime = @import("../app/provider_runtime.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const render_request = @import("../../ui/render_request.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const info_panel = @import("../input/info_panel.zig");

const freeStringList = collections.freeStringList;
const containsIgnoreCase = text_utils.containsIgnoreCase;
const permissions_usage = "usage: /permissions [ask|auto|full-access|reset]\n       /permissions remember <allow|deny> <tool-name> <arguments-json>\n       /permissions revoke <rule-id>";

pub fn reportUserSettingsCommit(
    app: anytype,
    label: []const u8,
    patch: config_runtime.UserSettingsPatch,
    outcome: config_runtime.CommitOutcome,
    session_error: ?anyerror,
    announce_commit: bool,
) !?config_runtime.ConfigSources {
    var detailed = loadDetailedSettingsForNotice(app) catch |err| {
        debug_trace.logf(
            "config",
            "{s} post-commit source resolution failed err={s}",
            .{ label, @errorName(err) },
        );
        try writeUserSettingsCommitUnknownSource(
            app,
            label,
            outcome,
            session_error,
            err,
        );
        return null;
    };
    defer detailed.deinit(app.alloc);
    if (postCommitResolutionError(detailed)) |err| {
        debug_trace.logf(
            "config",
            "{s} post-commit source resolution diagnostic err={s}",
            .{ label, @errorName(err) },
        );
        try writeUserSettingsCommitUnknownSource(
            app,
            label,
            outcome,
            session_error,
            err,
        );
        return null;
    }

    var out: std.Io.Writer.Allocating = .init(app.alloc);
    defer out.deinit();

    const benign_commit = "saved to global settings (scope=global)";
    try out.writer.writeAll(benign_commit);
    try appendShadowedUserSources(&out.writer, patch, detailed.sources);
    try appendCommitCleanup(&out.writer, outcome);
    if (session_error) |err| {
        try fmt_rt.print(&out.writer, "; current-session recovery degraded ({s})", .{@errorName(err)});
    }
    const text = try out.toOwnedSlice();
    defer app.alloc.free(text);
    if (announce_commit or !std.mem.eql(u8, text, benign_commit)) {
        try app.writeDomainNotice(.{ .topic = label, .tone = .neutral, .body = text }, true);
    }
    return detailed.sources;
}

fn writeUserSettingsCommitUnknownSource(
    app: anytype,
    label: []const u8,
    outcome: config_runtime.CommitOutcome,
    session_error: ?anyerror,
    resolution_error: anyerror,
) !void {
    var out: std.Io.Writer.Allocating = .init(app.alloc);
    defer out.deinit();

    try fmt_rt.print(
        &out.writer,
        "saved to global settings (scope=global); next-startup source unknown ({s})",
        .{@errorName(resolution_error)},
    );
    try appendCommitCleanup(&out.writer, outcome);
    if (session_error) |err| {
        try fmt_rt.print(&out.writer, "; current-session recovery degraded ({s})", .{@errorName(err)});
    }
    const text = try out.toOwnedSlice();
    defer app.alloc.free(text);
    try app.writeDomainNotice(.{ .topic = label, .tone = .warning, .body = text }, true);
}

pub fn reportUserSettingsFailure(
    app: anytype,
    label: []const u8,
    err: anyerror,
    cleanup: config_runtime.LegacyCleanup,
    runtime_changed: bool,
) !void {
    var out: std.Io.Writer.Allocating = .init(app.alloc);
    defer out.deinit();

    if (err == error.SettingsCommitIndeterminate) {
        try fmt_rt.print(
            &out.writer,
            "global settings persistence uncertain (scope=global, error={s})",
            .{@errorName(err)},
        );
    } else {
        try fmt_rt.print(
            &out.writer,
            "{s}not saved to global settings ({s})",
            .{ if (runtime_changed) "active for this process but " else "", @errorName(err) },
        );
    }
    try appendLegacyCleanup(&out.writer, cleanup);
    const text = try out.toOwnedSlice();
    defer app.alloc.free(text);
    try app.writeDomainNotice(.{ .topic = label, .tone = .@"error", .body = text }, true);
}

fn loadDetailedSettingsForNotice(app: anytype) !config_runtime.DetailedSettings {
    if (comptime @hasDecl(@TypeOf(app.*), "loadDetailedSettingsForNotice")) {
        return app.loadDetailedSettingsForNotice();
    }
    return config_runtime.loadMergedSettingsDetailed(app.alloc, app.workspace_root);
}

fn postCommitResolutionError(
    detailed: config_runtime.DetailedSettings,
) ?anyerror {
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        switch (diagnostic.cause) {
            .malformed_settings => return error.InvalidSettingsFormat,
            .settings_too_large => return error.SettingsPrimaryTooLarge,
            .durable_path_unsafe => return error.DurablePathUnsafe,
            .private_state_permissions_unsupported => return error.PrivateStatePermissionsUnsupported,
            .invalid_model_id => return error.InvalidModelValue,
            .retired_skill_match_fuzzy => return error.InvalidSettingsFormat,
            .invalid_context_limits => return error.InvalidSettingsFormat,
            .invalid_tool_placement => return error.InvalidSettingsFormat,
            .invalid_additional_directories => return error.InvalidSettingsFormat,
            .invalid_skill_symlink_authorities,
            .invalid_ultrafast_mode_override,
            => return error.InvalidSettingsFormat,
            .invalid_shortcuts,
            .ignored_project_user_only_setting,
            .legacy_workspace_preferences,
            .manual_backup_available,
            .private_state_permissions_tightened,
            .reserved_provider_id,
            .mod_provider_problem,
            .unsupported_proxy,
            .refused_gateway_base_url,
            => {},
        }
    }
    return null;
}

fn appendShadowedUserSources(
    writer: *std.Io.Writer,
    patch: config_runtime.UserSettingsPatch,
    sources: config_runtime.ConfigSources,
) !void {
    var wrote_header = false;
    const model_source = if (patch.model_preference) |preference|
        sources.models.get(model_provider.NameKey.fromProvider(preference.provider))
    else
        .compiled_default;
    try appendShadowedUserSource(writer, "model", patch.model_preference != null, model_source, &wrote_header);
    try appendShadowedUserSource(writer, "permission_mode", patch.permission_mode != null, sources.permission_mode, &wrote_header);
    try appendShadowedUserSource(writer, "effort", patch.effort != null, sources.effort, &wrote_header);
    try appendShadowedUserSource(writer, "fast_mode", patch.fast_mode != null, sources.fast_mode, &wrote_header);
    try appendShadowedUserSource(writer, "ultrafast_mode", patch.ultrafast_mode != null, sources.ultrafast_mode, &wrote_header);
    try appendShadowedUserSource(writer, "prompt_history", patch.prompt_history_enabled != null, sources.prompt_history_enabled, &wrote_header);
    if (patch.statusline_item) |item| {
        const source: ?config_runtime.ConfigSource = switch (item.item) {
            .context => sources.statusline_context,
            .session => sources.statusline_session,
            .workspace => null,
        };
        if (source) |resolved| {
            const field = switch (item.item) {
                .context => "statusLine.context",
                .session => "statusLine.session",
                .workspace => unreachable,
            };
            try appendShadowedUserSource(writer, field, true, resolved, &wrote_header);
        }
    }
    try appendShadowedUserSource(
        writer,
        "notifications.turn_end",
        patch.notification_turn_end != null,
        sources.notification_turn_end,
        &wrote_header,
    );
    try appendShadowedUserSource(
        writer,
        "notifications.attention_required",
        patch.notification_attention_required != null,
        sources.notification_attention_required,
        &wrote_header,
    );
    try appendShadowedUserSource(
        writer,
        "notifications.max",
        patch.notification_max != null,
        sources.notification_max,
        &wrote_header,
    );
}

fn appendShadowedUserSource(
    writer: *std.Io.Writer,
    field: []const u8,
    present: bool,
    source: config_runtime.ConfigSource,
    wrote_header: *bool,
) !void {
    if (!present or source == .user_global) return;
    if (!wrote_header.*) {
        try writer.writeAll("; fresh sessions here use higher-precedence ");
        wrote_header.* = true;
    } else {
        try writer.writeAll(", ");
    }
    try fmt_rt.print(writer, "{s}={s}", .{ field, @tagName(source) });
}

fn appendCommitCleanup(writer: *std.Io.Writer, outcome: config_runtime.CommitOutcome) !void {
    switch (outcome) {
        .unchanged => {},
        .committed => |committed| try appendLegacyCleanup(writer, committed.cleanup),
    }
}

fn appendLegacyCleanup(writer: *std.Io.Writer, cleanup: config_runtime.LegacyCleanup) !void {
    if (cleanup.fields_removed > 0) {
        try fmt_rt.print(
            writer,
            "; normalized {d} legacy value{s} across {d} workspace{s}",
            .{
                cleanup.fields_removed,
                if (cleanup.fields_removed == 1) "" else "s",
                cleanup.workspaces_changed,
                if (cleanup.workspaces_changed == 1) "" else "s",
            },
        );
    }
    for (cleanup.recovery_paths) |path| {
        try fmt_rt.print(writer, "; recovery={s}", .{path});
    }
}

pub fn Commands(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        fn update_channel_label(app: *App) []const u8 {
            if (comptime @hasField(App, "upgrader")) {
                const Upgrader = @TypeOf(app.upgrader);
                if (comptime @hasDecl(Upgrader, "channel")) {
                    return app.upgrader.channel().label();
                }
            }
            return "stable";
        }

        pub fn openStatusSnapshot(app: *App, agent: *AppAgent) !info_panel.Snapshot {
            var preferred: ?types.CredentialSource = null;
            var settings_error: ?[]const u8 = null;
            if (provider_runtime.providerOf(app, agent) == .gateway and app.auth.credentialSource() == null) {
                if (config_runtime.loadMergedSettings(app.alloc, app.workspace_root)) |loaded| {
                    var settings = loaded;
                    defer settings.deinit(app.alloc);
                    preferred = settings.credential_source;
                } else |err| {
                    settings_error = @errorName(err);
                }
            }
            return statusSnapshot(app, agent, preferred, settings_error);
        }

        pub fn refreshedStatusSnapshot(app: *App, agent: *AppAgent, shown: *const info_panel.Snapshot) !?info_panel.Snapshot {
            if (std.meta.eql(statusFacts(app, agent, shellSession(agent)), shown.facts)) return null;
            const inputs = shown.inputs.status;
            return try statusSnapshot(app, agent, inputs.preferred, inputs.settings_error);
        }

        fn statusSnapshot(app: *App, agent: *AppAgent, preferred: ?types.CredentialSource, settings_error: ?[]const u8) !info_panel.Snapshot {
            const provider = provider_runtime.providerOf(app, agent);
            const auth = app.auth.statusSnapshot(provider, preferred);
            const fx_home = try profile_paths.activeRoot(app.alloc, io_mod.homeDir());
            defer if (fx_home) |path| app.alloc.free(path);
            const session = shellSession(agent);
            const status: output_contracts.StatusSnapshot = .{
                .model = provider_runtime.modelOf(app, agent),
                .provider = provider,
                .provider_endpoint = if (comptime @hasField(App, "provider_selection"))
                    if (app.provider_selection.definitions.get(provider.label())) |definition| definition.base_url else null
                else
                    null,
                .update_channel = update_channel_label(app),
                .build_channel = if (@hasDecl(App, "build_update_channel")) App.build_update_channel.label() else "stable",
                .build_revision = if (@hasDecl(App, "build_revision")) App.build_revision else "",
                .auth = auth,
                .auth_help = auth.missingHelp(.interactive),
                .permission_mode = app_permission_runtime.Runtime(App).viewOf(app, agent).mode,
                .workspace_root = app.workspace_root,
                .session = session,
                .settings_error = settings_error,
                .fx_home = fx_home,
                .history_turns = agent.session.historyLen(),
                .session_permission_grants = app_permission_runtime.Runtime(App).liveGrantCount(app, agent),
                .agent_step_limit = app.agent_step_limit,
                .ultrafast_requested = agent.worker.agent_turn_settings.ultrafast_mode,
            };
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            errdefer arena.deinit();
            const rows = try status.panelRows(arena.allocator());
            return .{
                .arena = arena,
                .rows = rows,
                .facts = statusFacts(app, agent, session),
                .inputs = .{ .status = .{ .preferred = preferred, .settings_error = settings_error } },
            };
        }

        fn statusFacts(app: *App, agent: *AppAgent, session: ?output_contracts.StatusSnapshot.ShellSession) info_panel.Facts {
            return .{ .status = .{
                .history_turns = agent.session.historyLen(),
                .session_saved = if (session) |shown| switch (shown) {
                    .unavailable => null,
                    .open => |open| open.saved,
                } else null,
                .session_grants = app_permission_runtime.Runtime(App).liveGrantCount(app, agent),
            } };
        }

        pub fn openPermissionsSnapshot(app: *App, agent: *AppAgent) !info_panel.Snapshot {
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            errdefer arena.deinit();
            const alloc = arena.allocator();
            const snapshot: output_contracts.PermissionsSnapshot = .{
                .workspace_root = app.workspace_root,
                .mode = app_permission_runtime.Runtime(App).viewOf(app, agent).mode,
                .grants = try app_permission_runtime.Runtime(App).liveGrants(app, agent, alloc),
                .rules = app.permission_engine.rules,
                .saved_rules = try savedPermissionRules(app, agent, alloc),
            };
            const rows = try snapshot.panelRows(alloc);
            return .{ .arena = arena, .rows = rows, .facts = permissionsFacts(app, agent), .inputs = .permissions };
        }

        pub fn refreshedPermissionsSnapshot(app: *App, agent: *AppAgent, shown: *const info_panel.Snapshot) !?info_panel.Snapshot {
            if (std.meta.eql(permissionsFacts(app, agent), shown.facts)) return null;
            return try openPermissionsSnapshot(app, agent);
        }

        fn permissionsFacts(app: *App, agent: *AppAgent) info_panel.Facts {
            return .{ .permissions = .{
                .mode = app_permission_runtime.Runtime(App).viewOf(app, agent).mode,
                .session_grants = app_permission_runtime.Runtime(App).liveGrantCount(app, agent),
                .configured_rules = app.permission_engine.rules.rules.len,
            } };
        }

        fn savedPermissionRules(app: *App, agent: *AppAgent, alloc: std.mem.Allocator) !?[]const output_contracts.PermissionsSnapshot.SavedRule {
            if (comptime !@hasDecl(@TypeOf(agent.session), "snapshotPermissionState")) return null;
            var state = try agent.session.snapshotPermissionState(app.alloc);
            defer state.deinit(app.alloc);
            const saved = try alloc.alloc(output_contracts.PermissionsSnapshot.SavedRule, state.rules.items.len);
            for (state.rules.items, saved) |rule, *entry| entry.* = .{
                .id = rule.id.value,
                .decision = @tagName(rule.decision),
                .identity = try alloc.dupe(u8, rule.display_identity),
            };
            return saved;
        }

        fn shellSession(agent: *AppAgent) ?output_contracts.StatusSnapshot.ShellSession {
            if (comptime !runtime_profile.allows(App, .durable_sessions) or !agents.hasAgentField(App, "session_persistence")) return null;
            const v2 = agent.session_persistence.v2 orelse return .unavailable;
            return .{ .open = .{ .id = v2.id(), .saved = v2.saved() } };
        }

        pub fn handleSettings(app: *App, rest: []const u8) !void {
            const trimmed = std.mem.trim(u8, rest, " \t");
            if (trimmed.len == 0) {
                try writeSettingsStatus(app);
                return;
            }
            try writeSettingsUsage(app);
        }

        pub fn handleModel(app: *App, agent: *AppAgent, query: []const u8) !void {
            if (query.len == 0) {
                const body = try app.alloc.print("{f}", .{text_utils.terminalSafe(provider_runtime.modelOf(app, agent))});
                defer app.alloc.free(body);
                try app.writeDomainNotice(.{ .topic = "model", .tone = .neutral, .body = body }, true);
                return;
            }

            const resolved = (try resolveModelQuery(app, query)) orelse {
                if (comptime @hasDecl(App, "holdModelQueryForCatalog")) {
                    if (!try app.holdModelQueryForCatalog(query)) return applyHeldModelQuery(app, agent, query);
                    const message = try app.alloc.print("Loading the model list to find {f}.", .{text_utils.terminalSafe(query)});
                    defer app.alloc.free(message);
                    try app.writeDomainNotice(.{ .topic = "model", .tone = .neutral, .body = message }, true);
                }
                return;
            };
            defer app.alloc.free(resolved);
            try setResolvedModel(app, agent, resolved, true);
        }

        pub fn dropStaleHeldModelQuery(app: *App, query: []const u8) !void {
            debug_trace.logf("catalog", "held model query dropped reason=stale bytes={d}", .{query.len});
            const message = try app.alloc.print("Model not changed: the chat, provider, or sign-in changed before the model list loaded. Run /model {f} again.", .{text_utils.terminalSafe(query)});
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{ .topic = "model", .tone = .warning, .body = message }, true);
        }

        pub fn applyHeldModelQuery(app: *App, agent: *AppAgent, query: []const u8) !void {
            const resolved = (try resolveModelQueryFromCache(app, query)) orelse try app.alloc.dupe(u8, query);
            defer app.alloc.free(resolved);
            try setResolvedModel(app, agent, resolved, true);
        }

        pub fn handlePermissions(app: *App, agent: *AppAgent, rest: []const u8) !void {
            if (config_runtime.parsePermissionMode(rest)) |mode| {
                if (try app_permission_runtime.Runtime(App).trySelectMode(app, agent, mode, .typed) == .applied) {
                    try app_permission_runtime.Runtime(App).writeModeNotice(app, mode);
                }
                return;
            }

            if (std.ascii.eqlIgnoreCase(rest, "reset")) {
                if (try app_permission_runtime.Runtime(App).tryReset(app, agent, .typed) == .applied) {
                    try app_permission_runtime.Runtime(App).writeResetNotice(app);
                }
                return;
            }

            try app.writeDomainNotice(.{ .topic = "", .tone = .@"error", .body = permissions_usage }, true);
        }

        pub fn handleAllowlist(app: *App, agent: *AppAgent, rest: []const u8) !void {
            const trimmed = std.mem.trim(u8, rest, " \t");
            if (trimmed.len == 0) {
                try writeAllowlistStatus(app, .effective);
                return;
            }

            const first = splitFirstWord(trimmed).?;
            if (std.ascii.eqlIgnoreCase(first.word, "view")) {
                const view = parseAllowlistView(first.rest) orelse {
                    try writeAllowlistUsage(app);
                    return;
                };
                try writeAllowlistStatus(app, view);
                return;
            }

            var permission_scope: config_runtime.PermissionScope = .local;
            var action = first;
            if (allowlistScope(first.word)) |scope| {
                permission_scope = scope;
                action = splitFirstWord(first.rest) orelse {
                    try writeAllowlistUsage(app);
                    return;
                };
            }

            if (std.ascii.eqlIgnoreCase(action.word, "add")) {
                try handleAllowlistAdd(app, agent, permission_scope, action.rest);
                return;
            }

            if (std.ascii.eqlIgnoreCase(action.word, "remove")) {
                try handleAllowlistRemove(app, agent, permission_scope, action.rest);
                return;
            }

            if (std.ascii.eqlIgnoreCase(action.word, "reset")) {
                try handleAllowlistReset(app, permission_scope, action.rest);
                return;
            }

            try writeAllowlistUsage(app);
        }

        pub fn handleHistory(app: *App, rest: []const u8) !void {
            const trimmed = std.mem.trim(u8, rest, " \t");
            const requested: ?bool = if (std.ascii.eqlIgnoreCase(trimmed, "off")) false else if (std.ascii.eqlIgnoreCase(trimmed, "on")) true else null;
            if (requested) |enabled| {
                if (enabled != app.prompt_history.enabled and try app_agent_runtime.holdOnOffSetting(app, .prompt_history, enabled)) return;
                try applyHistoryNow(app, enabled);
                return;
            }
            try app.writeDomainNotice(.{ .topic = "history", .tone = .@"error", .body = "prompt history options: on, off" }, true);
        }

        pub fn applyHistoryNow(app: *App, enabled: bool) !void {
            if (!enabled) {
                app.prompt_history.disable();
                var attempt = config_runtime.attemptUserPreferences(
                    app.alloc,
                    .{ .prompt_history_enabled = false },
                );
                defer attempt.deinit(app.alloc);
                switch (attempt) {
                    .failure => |failure| {
                        try reportUserSettingsFailure(
                            app,
                            "history",
                            failure.err,
                            failure.cleanup,
                            true,
                        );
                        return;
                    },
                    .outcome => |outcome| _ = try reportUserSettingsCommit(
                        app,
                        "history",
                        .{ .prompt_history_enabled = false },
                        outcome,
                        null,
                        true,
                    ),
                }
                return;
            }

            if (enabled) {
                var attempt = config_runtime.attemptUserPreferences(
                    app.alloc,
                    .{ .prompt_history_enabled = true },
                );
                defer attempt.deinit(app.alloc);
                switch (attempt) {
                    .failure => |failure| {
                        app.prompt_history.disable();
                        try reportUserSettingsFailure(
                            app,
                            "history",
                            failure.err,
                            failure.cleanup,
                            false,
                        );
                        return;
                    },
                    .outcome => |outcome| {
                        app.prompt_history.enable();
                        _ = try reportUserSettingsCommit(
                            app,
                            "history",
                            .{ .prompt_history_enabled = true },
                            outcome,
                            null,
                            true,
                        );
                    },
                }
                return;
            }
        }

        fn writeAllowlistUsage(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /allowlist [view [effective|workspace|global]|[workspace|global] add|remove|reset ...]",
            }, true);
        }

        fn handleAllowlistAdd(
            app: *App,
            agent: *AppAgent,
            permission_scope: config_runtime.PermissionScope,
            raw: []const u8,
        ) !void {
            const target = (try parseAllowlistTargetAlloc(app.alloc, app.toolRegistry(agent), raw)) orelse {
                try app.writeDomainNotice(.{
                    .topic = "",
                    .tone = .@"error",
                    .body = "usage: /allowlist add [command|tool|url|web-fetch-domain] <pattern>",
                }, true);
                return;
            };
            defer target.deinit(app.alloc);

            var outcome = config_runtime.addPermissionRule(
                app.alloc,
                permission_scope,
                permissionWorkspaceRoot(app, permission_scope),
                target.category,
                target.pattern,
                .allow,
            ) catch |err| {
                const notice_rule_write_fail = try fmt_rt.allocPrint(
                    app.alloc,
                    "failed to add rule to settings (scope={s}, error={s})",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                defer app.alloc.free(notice_rule_write_fail);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .@"error", .body = notice_rule_write_fail }, true);
                debug_trace.logf(
                    "config",
                    "allowlist add failed scope={s} err={s}",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                return;
            };
            defer outcome.deinit(app.alloc);

            try finishAllowlistMutation(app, permission_scope, "added", target);
        }

        fn handleAllowlistRemove(
            app: *App,
            agent: *AppAgent,
            permission_scope: config_runtime.PermissionScope,
            raw: []const u8,
        ) !void {
            const target = (try parseAllowlistTargetAlloc(app.alloc, app.toolRegistry(agent), raw)) orelse {
                try app.writeDomainNotice(.{
                    .topic = "",
                    .tone = .@"error",
                    .body = "usage: /allowlist remove [command|tool|url|web-fetch-domain] <pattern>",
                }, true);
                return;
            };
            defer target.deinit(app.alloc);

            var outcome = config_runtime.removePermissionRule(
                app.alloc,
                permission_scope,
                permissionWorkspaceRoot(app, permission_scope),
                target.category,
                target.pattern,
            ) catch |err| {
                const notice = try fmt_rt.allocPrint(
                    app.alloc,
                    "failed to remove rule from settings (scope={s}, error={s})",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                defer app.alloc.free(notice);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .@"error", .body = notice }, true);
                debug_trace.logf(
                    "config",
                    "allowlist remove failed scope={s} err={s}",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                return;
            };
            defer outcome.deinit(app.alloc);
            if (outcome == .unchanged) {
                const msg = try formatAllowlistChange(app.alloc, "no matching rule for", target, permission_scope, "");
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .neutral, .body = msg }, true);
                return;
            }

            try finishAllowlistMutation(app, permission_scope, "removed", target);
        }

        fn handleAllowlistReset(
            app: *App,
            permission_scope: config_runtime.PermissionScope,
            raw: []const u8,
        ) !void {
            const reset_scope = parseAllowlistResetScope(raw) orelse {
                try app.writeDomainNotice(.{
                    .topic = "",
                    .tone = .@"error",
                    .body = "usage: /allowlist reset [commands|tools|urls|web-fetch-domains|all]",
                }, true);
                return;
            };

            var outcome = config_runtime.removeAllowlistRules(
                app.alloc,
                permission_scope,
                permissionWorkspaceRoot(app, permission_scope),
                reset_scope,
            ) catch |err| {
                const notice_reset_fail = try fmt_rt.allocPrint(
                    app.alloc,
                    "failed to reset rules in settings (scope={s}, error={s})",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                defer app.alloc.free(notice_reset_fail);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .@"error", .body = notice_reset_fail }, true);
                debug_trace.logf(
                    "config",
                    "allowlist reset failed scope={s} err={s}",
                    .{ allowlistScopeWord(permission_scope), @errorName(err) },
                );
                return;
            };
            defer outcome.deinit(app.alloc);
            const removed: usize = switch (outcome) {
                .unchanged => 0,
                .committed => |committed| committed.permission_rules_removed,
            };

            var detailed = loadDetailedSettingsForNotice(app) catch |err| {
                const msg = try fmt_rt.allocPrint(
                    app.alloc,
                    "reset {s}: removed {d} rule{s} (scope={s}); saved but effective source unknown and runtime reload failed ({s})",
                    .{
                        allowlistResetScopeLabel(reset_scope),
                        removed,
                        if (removed == 1) "" else "s",
                        allowlistScopeWord(permission_scope),
                        @errorName(err),
                    },
                );
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .warning, .body = msg }, true);
                return;
            };
            defer detailed.deinit(app.alloc);
            if (postCommitResolutionError(detailed)) |err| {
                const msg = try fmt_rt.allocPrint(
                    app.alloc,
                    "reset {s}: removed {d} rule{s} (scope={s}); saved but effective source unknown and runtime reload failed ({s})",
                    .{
                        allowlistResetScopeLabel(reset_scope),
                        removed,
                        if (removed == 1) "" else "s",
                        allowlistScopeWord(permission_scope),
                        @errorName(err),
                    },
                );
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .warning, .body = msg }, true);
                return;
            }
            replaceEffectivePermissionRules(app, &detailed);

            const shadow = permissionShadowLabel(detailed.permission_sources, permission_scope);
            const msg = try fmt_rt.allocPrint(
                app.alloc,
                "reset {s}: removed {d} rule{s} (scope={s}){s}{s}",
                .{
                    allowlistResetScopeLabel(reset_scope),
                    removed,
                    if (removed == 1) "" else "s",
                    allowlistScopeWord(permission_scope),
                    if (shadow.len > 0) "; global rules shadowed by " else "",
                    shadow,
                },
            );
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .neutral, .body = msg }, true);
        }

        pub fn toggleFast(app: *App, agent: *AppAgent) !void {
            try setFastMode(app, agent, !fastModeOf(app, agent));
        }

        pub fn handleFast(app: *App, agent: *AppAgent, rest: []const u8) !void {
            const command = std.mem.trim(u8, rest, " \t");
            if (command.len == 0) return toggleFast(app, agent);
            if (std.ascii.eqlIgnoreCase(command, "on")) return setFastMode(app, agent, true);
            if (std.ascii.eqlIgnoreCase(command, "off")) return setFastMode(app, agent, false);
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /fast [on|off]",
            }, true);
        }

        pub fn handleUltrafast(app: *App, agent: *AppAgent, rest: []const u8) !void {
            const command = std.mem.trim(u8, rest, " \t");
            if (command.len == 0 or std.ascii.eqlIgnoreCase(command, "status")) {
                try writeUltrafastStatus(app, agent);
                return;
            }
            if (std.ascii.eqlIgnoreCase(command, "on")) return setUltrafastMode(app, agent, true);
            if (std.ascii.eqlIgnoreCase(command, "off")) return setUltrafastMode(app, agent, false);
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /ultrafast [on|off|status]",
            }, true);
        }

        const ultrafast_unavailable_notice = "This model does not come with an Ultrafast mode.";

        fn ultrafastAvailabilityOf(app: *App, agent: *AppAgent) model_capabilities.UltrafastAvailability {
            const model = provider_runtime.modelOf(app, agent);
            return model_capabilities.ultrafastAvailability(
                model_capabilities.resolveForApp(App, app, model),
                provider_runtime.providerOf(app, agent),
                model,
            );
        }

        fn writeUltrafastStatus(app: *App, agent: *AppAgent) !void {
            if (!agent.worker.agent_turn_settings.ultrafast_mode and ultrafastAvailabilityOf(app, agent) == .missing) {
                try app.writeDomainNotice(.{ .topic = "ultrafast", .tone = .neutral, .body = ultrafast_unavailable_notice }, true);
                app.shell.render_requests.request(.footer);
                return;
            }
            try app.writeDomainNotice(.{
                .topic = "ultrafast",
                .tone = .neutral,
                .body = if (agent.worker.agent_turn_settings.ultrafast_mode) "requested: on" else "requested: off",
            }, true);
        }

        fn writeUltrafastOnRefused(app: *App, refused: UltrafastRefusal) !void {
            const body = switch (refused) {
                .missing => ultrafast_unavailable_notice,
                .loading => "Ultrafast availability for this model is still loading; try /ultrafast on again in a moment.",
                .unconfirmed => "fx cannot confirm that this model has an Ultrafast mode, so Ultrafast stays off.",
            };
            try app.writeDomainNotice(.{ .topic = "ultrafast", .tone = .neutral, .body = body }, true);
        }

        const UltrafastRefusal = enum { missing, loading, unconfirmed };

        fn ultrafastRefusal(availability: model_capabilities.UltrafastAvailability) ?UltrafastRefusal {
            return switch (availability) {
                .available => null,
                .missing => .missing,
                .loading => .loading,
                .unconfirmed => .unconfirmed,
            };
        }

        pub fn setFastMode(app: *App, agent: *AppAgent, enabled: bool) !void {
            if (enabled == fastModeOf(app, agent)) return applyFastMode(app, agent, enabled, true, true);
            const availability = fastAvailabilityOf(app, agent);
            if (!try fastChangeAllowed(app, availability, enabled)) return;
            if (try app_agent_runtime.holdConfigChange(app, agent, setting_change.onOffSettingChange(.fast_mode, enabled))) return;
            try applyFastModeFrom(app, agent, enabled, availability, true, true);
        }

        pub fn applyFastChange(app: *App, agent: *AppAgent, enabled: bool) !void {
            const availability = fastAvailabilityOf(app, agent);
            if (!try fastChangeAllowed(app, availability, enabled)) return;
            try applyFastModeFrom(app, agent, enabled, availability, true, true);
        }

        fn fastAvailabilityOf(app: *App, agent: *AppAgent) model_capabilities.FastAvailability {
            const model = provider_runtime.modelOf(app, agent);
            return model_capabilities.fastAvailability(
                model_capabilities.resolveForApp(App, app, model),
                provider_runtime.providerOf(app, agent),
            );
        }

        fn fastChangeAllowed(app: *App, availability: model_capabilities.FastAvailability, enabled: bool) !bool {
            if (!enabled) return true;
            const body = switch (availability) {
                .available => return true,
                .missing => "This model does not come with a fast mode.",
                .loading => "Fast mode availability for this model is still loading; try /fast again in a moment.",
                .unconfirmed => "fx cannot confirm that this model has a fast mode, so fast mode stays off.",
            };
            try app.writeDomainNotice(.{ .topic = "fast", .tone = .neutral, .body = body }, true);
            app.shell.render_requests.request(.footer);
            return false;
        }

        pub fn setUltrafastMode(app: *App, agent: *AppAgent, enabled: bool) !void {
            const availability = ultrafastAvailabilityOf(app, agent);
            const applies = !enabled or availability == .available;
            if (enabled != agent.worker.agent_turn_settings.ultrafast_mode and applies) {
                if (try app_agent_runtime.holdConfigChange(app, agent, setting_change.onOffSettingChange(.ultrafast_mode, enabled))) return;
            }
            try applyUltrafastModeFrom(app, agent, enabled, availability, true, true);
        }

        pub fn applyUltrafastChange(app: *App, agent: *AppAgent, enabled: bool) !void {
            try applyUltrafastMode(app, agent, enabled, true, true);
        }

        pub fn fastModeOf(app: *App, agent: *const AppAgent) bool {
            if (comptime @hasDecl(App, "fastModeOf")) return app.fastModeOf(agent);
            return app.fast_mode;
        }

        fn storeFastMode(app: *App, agent: *AppAgent, enabled: bool) void {
            if (comptime @hasDecl(App, "setFastModeFor")) return app.setFastModeFor(agent, enabled);
            app.fast_mode = enabled;
        }

        fn applyFastMode(app: *App, agent: *AppAgent, enabled: bool, announce: bool, persist: bool) !void {
            try applyFastModeFrom(app, agent, enabled, fastAvailabilityOf(app, agent), announce, persist);
        }

        fn applyFastModeFrom(app: *App, agent: *AppAgent, enabled: bool, availability: model_capabilities.FastAvailability, announce: bool, persist: bool) !void {
            const previous = fastModeOf(app, agent);
            const previous_ultrafast = agent.worker.agent_turn_settings.ultrafast_mode;
            storeFastMode(app, agent, enabled);
            if (enabled) {
                agent.worker.agent_turn_settings.ultrafast_mode = false;
                if (comptime agents.hasAgentField(App, "session_persistence")) {
                    agent.session_persistence.process_ultrafast_override = false;
                }
            }
            agent.worker.syncQueuedPromptFastMode(fastModeOf(app, agent));
            if (previous_ultrafast != agent.worker.agent_turn_settings.ultrafast_mode) {
                agent.worker.syncQueuedPromptUltrafastMode(agent.worker.agent_turn_settings.ultrafast_mode);
            }
            debug_trace.logf(
                "session",
                "fast mode changed old={s} new={s} ultrafast_old={s} ultrafast_new={s} model={s} supports_fast={s}",
                .{
                    if (previous) "true" else "false",
                    if (fastModeOf(app, agent)) "true" else "false",
                    if (previous_ultrafast) "true" else "false",
                    if (agent.worker.agent_turn_settings.ultrafast_mode) "true" else "false",
                    provider_runtime.modelOf(app, agent),
                    if (availability == .available) "true" else "false",
                },
            );

            if (persist and savesModeChange(app, agent, "fast")) {
                try persistPreferenceTargets(
                    app,
                    agent,
                    .{
                        .provider = provider_runtime.providerOf(app, agent),
                        .model = provider_runtime.modelOf(app, agent),
                        .fast_mode = fastModeOf(app, agent),
                        .ultrafast_mode = agent.worker.agent_turn_settings.ultrafast_mode,
                    },
                    "fast",
                    !announce,
                );
            }

            if (announce) {
                const label = if (fastModeOf(app, agent)) "on" else "off";
                try app.writeDomainNotice(.{ .topic = "fast", .tone = .neutral, .body = label }, true);
                const model = provider_runtime.modelOf(app, agent);
                if (fastModeOf(app, agent) and isGatewayTokenPassModel(app, agent, model) and availability == .available) {
                    try warnTokenPassFast(app);
                }
                if (comptime @hasDecl(App, "playInteractionSound")) app.playInteractionSound();
            }
            app.shell.render_requests.request(.footer);
        }

        fn applyUltrafastMode(app: *App, agent: *AppAgent, enabled: bool, announce: bool, persist: bool) !void {
            try applyUltrafastModeFrom(app, agent, enabled, ultrafastAvailabilityOf(app, agent), announce, persist);
        }

        fn applyUltrafastModeFrom(
            app: *App,
            agent: *AppAgent,
            enabled: bool,
            availability: model_capabilities.UltrafastAvailability,
            announce: bool,
            persist: bool,
        ) !void {
            const refused = ultrafastRefusal(availability);
            if (enabled and refused != null) {
                if (announce) {
                    if (agent.worker.agent_turn_settings.ultrafast_mode) {
                        try app.writeDomainNotice(.{ .topic = "ultrafast", .tone = .neutral, .body = "requested on" }, true);
                    } else {
                        try writeUltrafastOnRefused(app, refused.?);
                    }
                }
                app.shell.render_requests.request(.footer);
                return;
            }

            const previous_ultrafast = agent.worker.agent_turn_settings.ultrafast_mode;
            const previous_fast = fastModeOf(app, agent);
            agent.worker.agent_turn_settings.ultrafast_mode = enabled;
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                agent.session_persistence.process_ultrafast_override = enabled;
            }
            if (enabled) storeFastMode(app, agent, false);
            agent.worker.syncQueuedPromptUltrafastMode(agent.worker.agent_turn_settings.ultrafast_mode);
            if (previous_fast != fastModeOf(app, agent)) agent.worker.syncQueuedPromptFastMode(fastModeOf(app, agent));
            debug_trace.logf(
                "session",
                "ultrafast mode changed old={s} new={s} fast_old={s} fast_new={s} model={s} availability={s}",
                .{
                    if (previous_ultrafast) "true" else "false",
                    if (agent.worker.agent_turn_settings.ultrafast_mode) "true" else "false",
                    if (previous_fast) "true" else "false",
                    if (fastModeOf(app, agent)) "true" else "false",
                    provider_runtime.modelOf(app, agent),
                    @tagName(availability),
                },
            );

            if (persist and savesModeChange(app, agent, "ultrafast")) {
                try persistPreferenceTargets(
                    app,
                    agent,
                    .{
                        .provider = provider_runtime.providerOf(app, agent),
                        .model = provider_runtime.modelOf(app, agent),
                        .fast_mode = fastModeOf(app, agent),
                        .ultrafast_mode = agent.worker.agent_turn_settings.ultrafast_mode,
                    },
                    "ultrafast",
                    !announce,
                );
            }

            if (announce) {
                try app.writeDomainNotice(.{
                    .topic = "ultrafast",
                    .tone = .neutral,
                    .body = if (agent.worker.agent_turn_settings.ultrafast_mode) "requested on" else "requested off",
                }, true);
                if (comptime @hasDecl(App, "playInteractionSound")) app.playInteractionSound();
            }
            app.shell.render_requests.request(.footer);
        }

        const EffortReport = enum {
            named,
            saved,
            none,
        };

        fn holdEffortChange(
            app: *App,
            agent: *AppAgent,
            effort: types.ReasoningEffort,
            feedback: setting_change.SettingFeedback,
            pick: ?setting_change.PickedModel,
        ) !bool {
            if (std.mem.eql(u8, effort.label(), agent.effort.label())) return false;
            return app_agent_runtime.holdConfigChange(app, agent, .{
                .setting = .effort,
                .source = settings_catalog.effort_change_source,
                .old_value = agent.effort.label(),
                .new_value = effort.label(),
                .value = effort.label(),
                .effort = effort,
                .feedback = feedback,
                .picked = pick,
            });
        }

        fn applyEffort(app: *App, agent: *AppAgent, effort: types.ReasoningEffort, report: EffortReport, persist: bool) !void {
            agent.effort = effort;
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                agent.session_persistence.process_effort_override = null;
            }
            agent.worker.syncQueuedPromptEffort(agent.effort);

            if (persist) {
                try persistPreferenceTargets(
                    app,
                    agent,
                    .{ .effort = agent.effort },
                    "effort",
                    report == .saved,
                );
            }

            if (report == .named) try announceEffortSelection(app, agent);
            app.shell.render_requests.request(.footer);
        }

        fn announceEffortSelection(app: *App, agent: *AppAgent) !void {
            const active_response = if (comptime agents.hasAgentField(App, "stream")) agent.stream.active else false;
            const prefix: []const u8 = if (active_response) "Next turn will use reasoning effort " else "Reasoning effort set to ";
            const line = try app.alloc.print("{s}{s} for {f}", .{ prefix, agent.effort.displayLabel(), text_utils.terminalSafe(provider_runtime.modelOf(app, agent)) });
            defer app.alloc.free(line);
            try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = line }, true);
            if (comptime @hasDecl(App, "playInteractionSound")) app.playInteractionSound();
        }

        pub fn selectEffortFromSettings(app: *App, agent: *AppAgent, effort: types.ReasoningEffort) !void {
            if (try holdEffortChange(app, agent, effort, .saved, null)) return;
            try applyEffort(app, agent, effort, .saved, true);
        }

        pub fn selectEffort(app: *App, agent: *AppAgent, effort: types.ReasoningEffort) !void {
            if (try holdEffortChange(app, agent, effort, .named, null)) return;
            try applyEffort(app, agent, effort, .named, true);
        }

        pub fn applyEffortChange(app: *App, agent: *AppAgent, effort: types.ReasoningEffort, feedback: setting_change.SettingFeedback) !void {
            const report: EffortReport = switch (feedback) {
                .saved => .saved,
                .named => .named,
                .none => .none,
                .announce, .silent => unreachable,
            };
            try applyEffort(app, agent, effort, report, true);
        }

        pub fn cycleEffort(app: *App, agent: *AppAgent) !void {
            const model = provider_runtime.modelOf(app, agent);
            const capabilities = model_capabilities.resolveForApp(App, app, model);
            const next = model_capabilities.nextReasoningEffort(capabilities, agent.effort) orelse {
                try writeNoEffortLevelsNotice(app, model, "ctrl+t", capabilities.catalog_loading and !capabilities.catalog_listed);
                return;
            };
            if (try holdEffortChange(app, agent, next, .none, null)) return;
            try applyEffort(app, agent, next, .none, true);
        }

        fn writeNoEffortLevelsNotice(app: *App, model: []const u8, retry: []const u8, loading: bool) !void {
            const message = if (loading)
                try app.alloc.print("levels for {f} are still loading; try {s} again in a moment", .{ text_utils.terminalSafe(model), retry })
            else
                try app.alloc.print("{f} has no levels to choose from", .{text_utils.terminalSafe(model)});
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{ .topic = "effort", .tone = .neutral, .body = message }, true);
        }

        pub const EffortRequest = union(enum) {
            done,
            open_menu: model_capabilities.Capabilities,
        };

        pub fn handleEffort(app: *App, agent: *AppAgent, rest: []const u8) !EffortRequest {
            const model = provider_runtime.modelOf(app, agent);
            const capabilities = model_capabilities.resolveForApp(App, app, model);
            if (capabilities.reasoning_efforts.len == 0) {
                try writeNoEffortLevelsNotice(app, model, "/effort", capabilities.catalog_loading and !capabilities.catalog_listed);
                return .done;
            }
            const level = std.mem.trim(u8, rest, " \t\r\n");
            if (level.len == 0) return .{ .open_menu = capabilities };
            const parsed = types.ReasoningEffort.parse(level);
            if (parsed) |effort| {
                if (model_capabilities.reasoningEffortSupported(capabilities, effort)) {
                    try selectEffort(app, agent, effort);
                    return .done;
                }
            }
            var offered: std.ArrayList(u8) = .empty;
            defer offered.deinit(app.alloc);
            try offered.appendSlice(app.alloc, "default");
            for (capabilities.reasoning_efforts.slice()) |*option| {
                try offered.appendSlice(app.alloc, ", ");
                try offered.appendSlice(app.alloc, option.displayLabel());
            }
            const message = if (parsed) |effort|
                try app.alloc.print("{s} is not available for {f}; levels: {s}", .{ effort.label(), text_utils.terminalSafe(model), offered.items })
            else
                try app.alloc.print("levels for {f}: {s}", .{ text_utils.terminalSafe(model), offered.items });
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{ .topic = "effort", .tone = .neutral, .body = message }, true);
            return .done;
        }

        pub fn selectModelFromPicker(
            app: *App,
            agent: *AppAgent,
            model: []const u8,
            effort: types.ReasoningEffort,
            fast_mode: bool,
            ultrafast_mode: bool,
        ) !void {
            return selectModelFromPickerFrom(app, agent, model, model_capabilities.resolveForApp(App, app, model), effort, fast_mode, ultrafast_mode);
        }

        pub fn selectModelFromPickerFrom(
            app: *App,
            agent: *AppAgent,
            model: []const u8,
            picked: model_capabilities.Capabilities,
            effort: types.ReasoningEffort,
            fast_mode: bool,
            ultrafast_mode: bool,
        ) !void {
            const target = modelChoiceTarget(app) orelse agent;
            dropHeldModelQueryFor(app, target);
            endPickerOnSubmit(app);
            const pick: setting_change.PickedModel = .{ .model = model, .fast_mode = fast_mode, .ultrafast_mode = ultrafast_mode };
            if (picked.reasoning_efforts.len > 0 and try holdEffortChange(app, target, effort, .none, pick)) return;
            try continuePickedModel(app, target, pick, effort, picked);
        }

        fn pickedSpeed(app: *App, agent: *AppAgent, model: []const u8, capabilities: model_capabilities.Capabilities, fast_mode: bool, ultrafast_mode: bool) struct { fast: bool, ultrafast: bool } {
            const ultrafast = ultrafast_mode and model_capabilities.ultrafastSupported(capabilities, provider_runtime.providerOf(app, agent), model);
            return .{ .fast = capabilities.supports_fast_mode and fast_mode and !ultrafast, .ultrafast = ultrafast };
        }

        const PickedSpeedChange = struct { setting: settings_catalog.SettingId, enabled: bool };

        fn pickedSpeedChange(app: *App, agent: *AppAgent, pick: setting_change.PickedModel, capabilities: model_capabilities.Capabilities) ?PickedSpeedChange {
            const speed = pickedSpeed(app, agent, pick.model, capabilities, pick.fast_mode, pick.ultrafast_mode);
            const ultrafast_now = agent.worker.agent_turn_settings.ultrafast_mode;
            const fast_now = fastModeOf(app, agent);
            if (speed.ultrafast and !ultrafast_now) return .{ .setting = .ultrafast_mode, .enabled = true };
            if (speed.fast and !fast_now) return .{ .setting = .fast_mode, .enabled = true };
            if (ultrafast_now and !speed.ultrafast) return .{ .setting = .ultrafast_mode, .enabled = false };
            if (fast_now and !speed.fast) return .{ .setting = .fast_mode, .enabled = false };
            return null;
        }

        fn holdPickedSpeed(app: *App, agent: *AppAgent, pick: setting_change.PickedModel, effort: types.ReasoningEffort, capabilities: model_capabilities.Capabilities) !bool {
            const change = pickedSpeedChange(app, agent, pick, capabilities) orelse return false;
            var setting = setting_change.onOffSettingChange(change.setting, change.enabled);
            setting.effort = effort;
            setting.picked = pick;
            return app_agent_runtime.holdConfigChange(app, agent, setting);
        }

        pub fn continuePickedModel(app: *App, agent: *AppAgent, pick: setting_change.PickedModel, effort: types.ReasoningEffort, picked: ?model_capabilities.Capabilities) !void {
            const capabilities = picked orelse model_capabilities.resolveForApp(App, app, pick.model);
            if (try holdPickedSpeed(app, agent, pick, effort, capabilities)) return;
            try startPickedModel(app, agent, pick, effort, capabilities);
        }

        pub fn startPickedModel(app: *App, agent: *AppAgent, pick: setting_change.PickedModel, effort: types.ReasoningEffort, picked: ?model_capabilities.Capabilities) !void {
            try startModelChange(app, agent, .{
                .from = provider_runtime.modelOf(app, agent),
                .to = pick.model,
                .announce = false,
                .picker = .{ .effort = effort, .fast_mode = pick.fast_mode, .ultrafast_mode = pick.ultrafast_mode },
            }, picked);
        }

        fn endPickerOnSubmit(app: *App) void {
            clearModelChoiceTarget(app);
            if (comptime !@hasField(App, "input_runtime")) return;
            _ = app.input_runtime.giveBackModelPickerDraftOf(app.alloc, .agent_choice);
        }

        pub fn modelChoiceTarget(app: *App) ?*AppAgent {
            if (comptime !@hasField(App, "model_choice_target")) return null;
            return app.model_choice_target;
        }

        fn clearModelChoiceTarget(app: *App) void {
            if (comptime @hasField(App, "model_choice_target")) app.model_choice_target = null;
        }

        fn permissionWorkspaceRoot(
            app: *App,
            permission_scope: config_runtime.PermissionScope,
        ) ?[]const u8 {
            return switch (permission_scope) {
                .user => null,
                .local => app.workspace_root,
            };
        }

        fn replaceEffectivePermissionRules(
            app: *App,
            detailed: *config_runtime.DetailedSettings,
        ) void {
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            if (detailed.settings.has_permission_rules) {
                app.permission_engine.replaceRules(app.alloc, detailed.settings.permission_rules);
                detailed.settings.permission_rules = .{};
                detailed.settings.has_permission_rules = false;
            } else {
                app.permission_engine.rules.deinit(app.alloc);
                app.permission_engine.rules = .{};
            }
        }

        fn finishAllowlistMutation(
            app: *App,
            permission_scope: config_runtime.PermissionScope,
            verb: []const u8,
            target: AllowlistTarget,
        ) !void {
            var detailed = loadDetailedSettingsForNotice(app) catch |err| {
                const detail = try fmt_rt.allocPrint(
                    app.alloc,
                    "saved but effective source unknown and runtime reload failed ({s})",
                    .{@errorName(err)},
                );
                defer app.alloc.free(detail);
                const msg = try formatAllowlistChange(app.alloc, verb, target, permission_scope, detail);
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .warning, .body = msg }, true);
                return;
            };
            defer detailed.deinit(app.alloc);
            if (postCommitResolutionError(detailed)) |err| {
                const detail = try fmt_rt.allocPrint(
                    app.alloc,
                    "saved but effective source unknown and runtime reload failed ({s})",
                    .{@errorName(err)},
                );
                defer app.alloc.free(detail);
                const msg = try formatAllowlistChange(app.alloc, verb, target, permission_scope, detail);
                defer app.alloc.free(msg);
                try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .warning, .body = msg }, true);
                return;
            }
            replaceEffectivePermissionRules(app, &detailed);

            const shadow = permissionShadowLabel(detailed.permission_sources, permission_scope);
            const detail = if (shadow.len > 0)
                try fmt_rt.allocPrint(app.alloc, "global rules shadowed by {s}", .{shadow})
            else
                try app.alloc.dupe(u8, "");
            defer app.alloc.free(detail);
            const msg = try formatAllowlistChange(app.alloc, verb, target, permission_scope, detail);
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "allowlist", .tone = .neutral, .body = msg }, true);
        }

        fn writeAllowlistStatus(app: *App, view: AllowlistView) !void {
            var detailed = loadDetailedSettingsForNotice(app) catch |err| {
                try writeSettingsLoadError(app, err);
                return;
            };
            defer detailed.deinit(app.alloc);
            for (detailed.diagnostics) |diagnostic| {
                switch (diagnostic.cause) {
                    .durable_path_unsafe => {
                        try writeSettingsLoadError(app, error.DurablePathUnsafe);
                        return;
                    },
                    .private_state_permissions_unsupported => {
                        try writeSettingsLoadError(app, error.PrivateStatePermissionsUnsupported);
                        return;
                    },
                    else => {},
                }
            }
            replaceEffectivePermissionRules(app, &detailed);

            const rules = switch (view) {
                .effective => app.permission_engine.rules.rules,
                .local => detailed.permission_sources.local.rules,
                .user => detailed.permission_sources.user.rules,
            };

            var out: std.Io.Writer.Allocating = .init(app.alloc);
            defer out.deinit();

            if (hasAllowlistRules(rules)) {
                try fmt_rt.print(&out.writer, "{s} persistent allow rules:\n", .{allowlistViewWord(view)});
                try writeAllowlistRuleGroups(&out.writer, rules);
            } else {
                try fmt_rt.print(&out.writer, "{s} persistent allow rules: (none)\n", .{allowlistViewWord(view)});
            }
            const shadow = permissionShadowLabel(detailed.permission_sources, .user);
            if ((view == .effective or view == .user) and
                detailed.permission_sources.user.rules.len > 0 and
                shadow.len > 0)
            {
                try fmt_rt.print(&out.writer, "global rules are shadowed by {s}\n", .{shadow});
            }
            const web_fetch_warning_count = permissions.webFetchRuleWarningCount(rules);
            if (web_fetch_warning_count > 0) {
                try fmt_rt.print(&out.writer, "ignored {d} malformed web_fetch rule{s}; expected domain:<canonical-hostname>\n", .{
                    web_fetch_warning_count,
                    if (web_fetch_warning_count == 1) "" else "s",
                });
            }

            const text = try out.toOwnedSlice();
            defer app.alloc.free(text);
            try app.writeDomainNotice(.{
                .topic = "allowlist",
                .tone = if (web_fetch_warning_count == 0) .neutral else .warning,
                .body = std.mem.trimEnd(u8, text, "\n"),
            }, true);
        }

        fn writeSettingsStatus(app: *App) !void {
            var detailed = config_runtime.loadMergedSettingsDetailed(app.alloc, app.workspace_root) catch |err| {
                try writeSettingsLoadError(app, err);
                return;
            };
            defer detailed.deinit(app.alloc);
            const msg = try app.alloc.print("model: {f}\nmodel_config_source: {s}\npermission_mode: {s}\nworkspace: {f}\nstep_limit: {d}", .{
                text_utils.terminalSafe(provider_runtime.model(app)),
                @tagName(detailed.sources.models.get(model_provider.NameKey.fromProvider(.gateway))),
                permissions.permissionModeDisplayLabel(app_permission_runtime.Runtime(App).viewOf(app, agents.screenAgentOf(app)).mode),
                text_utils.terminalSafe(app.workspace_root),
                app.agent_step_limit,
            });
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "settings", .tone = .neutral, .body = msg }, true);
        }

        fn writeSettingsUsage(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .@"error",
                .body = "usage: /settings",
            }, true);
        }

        fn writeSettingsLoadError(app: *App, err: anyerror) !void {
            const msg = try fmt_rt.allocPrint(app.alloc, "Failed to load settings: {s}", .{@errorName(err)});
            defer app.alloc.free(msg);
            try app.writeDomainNotice(.{ .topic = "settings", .tone = .@"error", .body = msg }, true);
        }

        fn fetchModelIds(app: *App) !std.ArrayList([]u8) {
            return app.fetchModelIds();
        }

        fn resolveModelQueryFromCache(app: *App, query: []const u8) !?[]u8 {
            var ids = (try app.snapshotCachedModelIds(app.alloc)) orelse return null;
            defer freeStringList(app.alloc, &ids);
            return (try resolveModelQueryFromIds(app.alloc, ids.items, query)) orelse try app.alloc.dupe(u8, query);
        }

        fn resolveModelQuery(app: *App, query: []const u8) !?[]u8 {
            if (comptime @hasDecl(App, "holdModelQueryForCatalog")) return resolveModelQueryFromCache(app, query);
            if (try app.snapshotCachedModelIds(app.alloc)) |snapshot| {
                var ids = snapshot;
                defer freeStringList(app.alloc, &ids);
                if (try resolveModelQueryFromIds(app.alloc, ids.items, query)) |resolved| {
                    return resolved;
                }
            }

            var ids = fetchModelIds(app) catch {
                return try app.alloc.dupe(u8, query);
            };
            defer freeStringList(app.alloc, &ids);

            if (try resolveModelQueryFromIds(app.alloc, ids.items, query)) |resolved| {
                return resolved;
            }

            return try app.alloc.dupe(u8, query);
        }

        fn setResolvedModel(app: *App, agent: *AppAgent, resolved: []const u8, announce: bool) !void {
            dropHeldModelQueryFor(app, agent);
            try startModelChange(app, agent, .{
                .from = provider_runtime.modelOf(app, agent),
                .to = resolved,
                .announce = announce,
                .picker = null,
            }, null);
        }

        fn savesModeChange(app: *App, agent: *AppAgent, label: []const u8) bool {
            if (!provider_runtime.runsProcessModel(app, agent)) return true;
            debug_trace.logf(
                "session",
                "{s} mode not saved: model={s} is this run's --model, --provider, or FX_MODEL choice",
                .{ label, provider_runtime.modelOf(app, agent) },
            );
            return false;
        }

        fn persistPreferenceTargets(
            app: *App,
            agent: *AppAgent,
            patch: app_session_runtime.SessionPreferencePatch,
            label: []const u8,
            announce_commit: bool,
        ) !void {
            var result = if (comptime @hasDecl(App, "persistRuntimePreferences")) blk: {
                break :blk app.persistRuntimePreferences(agent, patch);
            } else blk: {
                var committed = app_session_runtime.PreferenceCommitResult{};
                const attempt = config_runtime.attemptUserPreferences(
                    app.alloc,
                    patch.userSettingsPatch(),
                );
                switch (attempt) {
                    .outcome => |outcome| committed.settings_outcome = outcome,
                    .failure => |failure| {
                        committed.settings_error = failure.err;
                        committed.settings_failure_cleanup = failure.cleanup;
                    },
                }
                break :blk committed;
            };
            defer result.deinit(app.alloc);

            if (result.settings_error) |err| {
                debug_trace.logf(
                    "session",
                    "{s} settings persistence failed err={s}",
                    .{ label, @errorName(err) },
                );
                try reportUserSettingsFailure(
                    app,
                    label,
                    err,
                    result.settings_failure_cleanup,
                    true,
                );
            } else if (result.settings_outcome) |outcome| {
                _ = try reportUserSettingsCommit(
                    app,
                    label,
                    patch.userSettingsPatch(),
                    outcome,
                    result.session_error,
                    announce_commit,
                );
            }
            if (result.session_error) |err| {
                debug_trace.logf(
                    "session",
                    "{s} session persistence failed err={s}",
                    .{ label, @errorName(err) },
                );
                if (result.settings_outcome == null) {
                    try app.writeDomainNotice(.{
                        .topic = label,
                        .tone = .@"error",
                        .body = "failed to persist current session",
                    }, true);
                }
            }
        }

        fn dropHeldModelQueryFor(app: *App, target: *AppAgent) void {
            if (comptime !@hasDecl(App, "dropHeldModelQuery")) return;
            if (target != agents.screenAgentOf(app)) return;
            app.dropHeldModelQuery("model_chosen");
        }

        fn startModelChange(app: *App, agent: *AppAgent, change: app_hook_gate_runtime.ModelChange, picked: ?model_capabilities.Capabilities) !void {
            if (comptime !@hasField(App, "hook_gate")) return applyModelChange(app, agent, change, picked);
            if (std.mem.eql(u8, change.from, change.to)) return applyModelChange(app, agent, change, picked);
            const lifecycle = app_agent_runtime.Runtime(App).lifecycleContext(app, agent);
            const session_id = app_session_runtime.Runtime(App).activeSessionId(agent);
            const started = app.hook_gate.begin(lifecycle, .{ .model = change }, @intFromPtr(agent), session_id) catch |err| {
                switch (err) {
                    error.HookGateBusy => app_permission_runtime.Runtime(App).writeChangeNotice(app, "A hook check is still running. Press Esc twice to stop it."),
                    else => {
                        debug_trace.logf("hooks", "refused the model change: its hook check could not start: {s}", .{@errorName(err)});
                        app_permission_runtime.Runtime(App).writeChangeNotice(app, "The model change was refused: its hook check could not start.");
                    },
                }
                return;
            };
            if (!started) try applyModelChange(app, agent, change, picked);
        }

        fn applyModelChange(app: *App, agent: *AppAgent, change: app_hook_gate_runtime.ModelChange, picked: ?model_capabilities.Capabilities) !void {
            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            const previous = try arena_state.allocator().dupe(u8, change.from);
            const model_changed = !std.mem.eql(u8, provider_runtime.modelOf(app, agent), change.to);
            try applyResolvedModel(app, agent, change.to);
            if (model_changed) app_agent_runtime.announceModelSwitch(app, agent, previous, change.to);
            settleStartModel(app, agent);
            if (change.picker) |choice| return finishPickerChoiceFrom(app, agent, change.to, choice, picked orelse model_capabilities.resolveForApp(App, app, change.to));
            if (model_changed and fastModeOf(app, agent)) {
                try applyFastMode(app, agent, false, false, false);
            }
            if (model_changed and agent.worker.agent_turn_settings.ultrafast_mode) {
                try applyUltrafastMode(app, agent, false, false, false);
            }
            if (change.announce) try announceModelSelection(app, agent);
            try persistPreferenceTargets(
                app,
                agent,
                .{
                    .provider = provider_runtime.providerOf(app, agent),
                    .model = change.to,
                    .fast_mode = fastModeOf(app, agent),
                    .ultrafast_mode = agent.worker.agent_turn_settings.ultrafast_mode,
                },
                "model",
                !change.announce,
            );
        }

        fn finishPickerChoice(app: *App, agent: *AppAgent, model: []const u8, choice: app_hook_gate_runtime.PickerChoice) !void {
            return finishPickerChoiceFrom(app, agent, model, choice, model_capabilities.resolveForApp(App, app, model));
        }

        fn finishPickerChoiceFrom(app: *App, agent: *AppAgent, model: []const u8, choice: app_hook_gate_runtime.PickerChoice, capabilities: model_capabilities.Capabilities) !void {
            var patch = app_session_runtime.SessionPreferencePatch{
                .provider = provider_runtime.providerOf(app, agent),
                .model = model,
            };
            const provider = provider_runtime.providerOf(app, agent);
            if (capabilities.reasoning_efforts.len > 0) {
                try applyEffort(app, agent, choice.effort, .none, false);
                patch.effort = choice.effort;
            }
            const speed = pickedSpeed(app, agent, model, capabilities, choice.fast_mode, choice.ultrafast_mode);
            if (speed.fast != fastModeOf(app, agent)) {
                try applyFastModeFrom(app, agent, speed.fast, model_capabilities.fastAvailability(capabilities, provider), false, false);
            }
            if (speed.ultrafast != agent.worker.agent_turn_settings.ultrafast_mode) {
                try applyUltrafastModeFrom(app, agent, speed.ultrafast, model_capabilities.ultrafastAvailability(capabilities, provider, model), false, false);
            }
            patch.fast_mode = fastModeOf(app, agent);
            patch.ultrafast_mode = agent.worker.agent_turn_settings.ultrafast_mode;
            try announceModelSelectionFrom(app, agent, model, capabilities);
            try persistPreferenceTargets(app, agent, patch, "model picker", false);
            if (comptime @hasDecl(@TypeOf(agent.worker), "setContinueSelection")) {
                const waits_for_user = if (comptime @hasDecl(App, "requestWaitsForUser")) app.requestWaitsForUser(agent) else false;
                if (waits_for_user) {
                    agent.worker.setContinueSelection(provider_runtime.providerOf(app, agent), model);
                    if (comptime @hasDecl(@TypeOf(agent.worker), "requestRecoveryContinue")) agent.worker.requestRecoveryContinue();
                }
            }
        }

        pub fn finishGatedModelChange(app: *App, taken: *app_hook_gate_runtime.Taken) !void {
            const target = switch (app_agent_runtime.gatedTarget(app, taken)) {
                .agent => |agent| agent,
                .dropped => |reach| {
                    debug_trace.logf("hooks", "dropped the model change: reason={t}", .{reach});
                    app_permission_runtime.Runtime(App).writeChangeNotice(app, reach.droppedNotice("model change"));
                    return;
                },
            };
            switch (taken.result.outcome) {
                .allowed => {},
                .refused => app_permission_runtime.Runtime(App).writeChangeNotice(app, taken.result.refusal orelse "A hook refused the model change."),
                .cancelled => app_permission_runtime.Runtime(App).writeChangeNotice(app, "The model change was cancelled. Its hooks were stopped."),
            }
            app_agent_runtime.showHookNotices(app, taken.result.notices, "PreModelSwitch");
            if (taken.result.outcome != .allowed) return;
            switch (taken.change) {
                .model => |change| try applyModelChange(app, target, change, null),
                .permission_mode, .setting, .model_switched => unreachable,
            }
        }

        pub fn finishObservedSwitch(app: *App, taken: *app_hook_gate_runtime.Taken) void {
            const switched = switch (app_agent_runtime.gatedTarget(app, taken)) {
                .agent => |agent| agent,
                .dropped => |reach| {
                    debug_trace.logf("hooks", "dropped the PostModelSwitch result: reason={t}", .{reach});
                    return;
                },
            };
            if (taken.result.outcome == .cancelled) {
                app_permission_runtime.Runtime(App).writeChangeNotice(app, "The model switch hooks were stopped.");
                return;
            }
            app_agent_runtime.showHookNotices(app, taken.result.notices, "PostModelSwitch");
            const framed = taken.result.context orelse return;
            const hooks_runtime = app_agent_runtime.Runtime(App).lifecycleContext(app, switched).user_hooks orelse return;
            runtime_user_hooks.queueObservedContext(hooks_runtime, taken.session_id, framed);
        }

        fn applyResolvedModel(app: *App, agent: *AppAgent, resolved: []const u8) !void {
            if (!std.mem.eql(u8, provider_runtime.modelOf(app, agent), resolved)) {
                try provider_runtime.replaceModelFor(app, agent, resolved);
            }
            const selected = provider_runtime.modelOf(app, agent);
            try agent.worker.syncQueuedPromptModel(std.heap.c_allocator, selected);
            if (comptime @hasDecl(App, "persistAcceptedModel")) try app.persistAcceptedModel(selected);
            app_session_runtime.Runtime(App).syncTerminalTitle(app, agent);
        }

        fn settleStartModel(app: *App, agent: *const AppAgent) void {
            if (comptime !@hasField(App, "token_pass_check")) return;
            if (comptime @hasField(App, "main_agent")) {
                if (agent != &app.main_agent) return;
            }
            app.token_pass_check.settle("model_choice");
        }

        pub fn adoptStartModel(app: *App, agent: *AppAgent, model: []const u8, fast_mode: bool) !void {
            try applyResolvedModel(app, agent, model);
            if (fastModeOf(app, agent) != fast_mode) try applyFastMode(app, agent, fast_mode, false, false);
        }

        fn modelChangeLine(app: *App, agent: *AppAgent, selected: []const u8, capabilities: model_capabilities.Capabilities) ![]u8 {
            const speed: []const u8 = if (agent.worker.agent_turn_settings.ultrafast_mode)
                "ultrafast"
            else if (fastModeOf(app, agent) or capabilities.intrinsic_fast)
                "fast"
            else
                "normal";
            const runs_at = model_capabilities.effectiveEffort(capabilities, agent.effort);
            if (agent != agents.screenAgentOf(app)) {
                return app.alloc.print("{f} continues with {f} (effort: {s}, speed: {s})", .{
                    text_utils.terminalSafe(subagentNameOf(app, agent)),
                    text_utils.terminalSafe(selected),
                    runs_at.displayLabel(),
                    speed,
                });
            }
            const active_response = if (comptime agents.hasAgentField(App, "stream")) agent.stream.active else false;
            const prefix: []const u8 = if (active_response) "Next turn will use " else "Switched to ";
            return app.alloc.print("{s}{f} (effort: {s}, speed: {s})", .{ prefix, text_utils.terminalSafe(selected), runs_at.displayLabel(), speed });
        }

        fn subagentNameOf(app: *App, agent: *AppAgent) []const u8 {
            if (comptime @hasDecl(App, "agentNameOf")) return app.agentNameOf(agent);
            return "";
        }

        fn announceModelSelection(app: *App, agent: *AppAgent) !void {
            const selected = provider_runtime.modelOf(app, agent);
            try announceModelSelectionFrom(app, agent, selected, model_capabilities.resolveForApp(App, app, selected));
        }

        fn announceModelSelectionFrom(app: *App, agent: *AppAgent, selected: []const u8, capabilities: model_capabilities.Capabilities) !void {
            const line = try modelChangeLine(app, agent, selected, capabilities);
            defer app.alloc.free(line);
            try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = line }, true);
            try announceTokenPass(app, agent, selected, capabilities);
            if (comptime @hasDecl(App, "playInteractionSound")) app.playInteractionSound();
        }

        fn announceTokenPass(app: *App, agent: *AppAgent, selected: []const u8, capabilities: model_capabilities.Capabilities) !void {
            if (!isGatewayTokenPassModel(app, agent, selected)) return;
            if (tokenPassModelRunsFast(app, agent, capabilities)) try warnTokenPassFast(app);
        }

        fn isGatewayTokenPassModel(app: *App, agent: *AppAgent, model: []const u8) bool {
            if (comptime !provider_runtime.supported(App)) return false;
            if (provider_runtime.providerOf(app, agent) != .gateway) return false;
            return token_pass_team.paysFor(model);
        }

        fn tokenPassModelRunsFast(app: *App, agent: *AppAgent, capabilities: model_capabilities.Capabilities) bool {
            return agent.worker.agent_turn_settings.ultrafast_mode or
                (fastModeOf(app, agent) and capabilities.supports_fast_mode);
        }

        fn warnTokenPassFast(app: *App) !void {
            try app.writeDomainNotice(.{
                .topic = "",
                .tone = .warning,
                .body = "Fast mode bills AI Gateway credits, not Token Pass. Run /fast off to use Token Pass credit.",
            }, true);
        }

        fn resolveModelQueryFromIds(alloc: std.mem.Allocator, ids: []const []u8, query: []const u8) !?[]u8 {
            if (std.mem.trim(u8, query, " \t\r\n").len == 0) return null;
            const ranking: fuzzy_match.Ranking(ModelIdMatches) = .{
                .context = .{ .ids = ids, .query = query },
                .len = ids.len,
            };
            const position = ranking.at(0) orelse return null;
            return try alloc.dupe(u8, ids[position]);
        }
    };
}

const ModelIdMatches = struct {
    ids: []const []u8,
    query: []const u8,

    pub fn matchAt(self: ModelIdMatches, position: usize) ?fuzzy_match.Match {
        return model_cache_runtime.modelIdMatch(self.query, self.ids[position]);
    }
};

const AllowlistKind = enum {
    command,
    tool,
    url,
    web_fetch_domain,
};

const AllowlistTarget = struct {
    kind: AllowlistKind,
    category: []const u8,
    pattern: []const u8,
    pattern_owned: bool = false,

    fn deinit(self: AllowlistTarget, alloc: std.mem.Allocator) void {
        if (self.pattern_owned) alloc.free(self.pattern);
    }
};

fn parseAllowlistTargetAlloc(
    alloc: std.mem.Allocator,
    tool_registry: tool_dispatch.Registry,
    raw: []const u8,
) !?AllowlistTarget {
    const trimmed = std.mem.trim(u8, raw, " \t");
    const kind_split = splitFirstWord(trimmed) orelse return null;
    const pattern = parseQuotedOrRest(kind_split.rest);
    if (pattern.len == 0) return null;

    if (std.ascii.eqlIgnoreCase(kind_split.word, "web-fetch-domain")) {
        const canonical = permissions.canonicalWebFetchDomainPattern(alloc, pattern) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return .{
            .kind = .web_fetch_domain,
            .category = permissions.web_fetch_permission,
            .pattern = canonical,
            .pattern_owned = true,
        };
    }

    return parseAllowlistTarget(tool_registry, raw);
}

fn parseAllowlistTarget(tool_registry: tool_dispatch.Registry, raw: []const u8) ?AllowlistTarget {
    const trimmed = std.mem.trim(u8, raw, " \t");
    const kind_split = splitFirstWord(trimmed) orelse return null;
    const pattern = parseQuotedOrRest(kind_split.rest);
    if (pattern.len == 0) return null;

    if (std.ascii.eqlIgnoreCase(kind_split.word, "command")) {
        return .{ .kind = .command, .category = "bash", .pattern = pattern };
    }
    if (std.ascii.eqlIgnoreCase(kind_split.word, "url")) {
        return .{ .kind = .url, .category = "url", .pattern = pattern };
    }
    if (std.ascii.eqlIgnoreCase(kind_split.word, "tool")) {
        if (std.mem.eql(u8, pattern, permissions.web_fetch_permission)) return null;
        if (!isKnownAllowlistTool(tool_registry, pattern)) return null;
        return .{ .kind = .tool, .category = permissions.permissionNameForTool(pattern), .pattern = "*" };
    }

    return null;
}

fn isKnownAllowlistTool(tool_registry: tool_dispatch.Registry, name: []const u8) bool {
    if (tool_registry.lookup(name) != null) return true;

    const categories = [_][]const u8{
        "edit",
        "read",
        "glob",
        "grep",
        "skill",
        permissions.web_search_permission,
    };
    for (categories) |category| {
        if (std.mem.eql(u8, name, category)) return true;
    }
    return false;
}

const WordSplit = struct {
    word: []const u8,
    rest: []const u8,
};

fn splitFirstWord(text: []const u8) ?WordSplit {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    for (trimmed, 0..) |c, idx| {
        if (c == ' ' or c == '\t') {
            return .{
                .word = trimmed[0..idx],
                .rest = std.mem.trimStart(u8, trimmed[idx + 1 ..], " \t"),
            };
        }
    }
    return .{ .word = trimmed, .rest = "" };
}

fn parseQuotedOrRest(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len > 0 and trimmed[0] == '"') {
        if (std.mem.findScalarPos(u8, trimmed, 1, '"')) |close| {
            return trimmed[1..close];
        }
        return trimmed[1..];
    }
    return trimmed;
}

fn parseAllowlistResetScope(raw: []const u8) ?config_runtime.AllowlistResetScope {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(trimmed, "all")) return .all;
    if (std.ascii.eqlIgnoreCase(trimmed, "command") or std.ascii.eqlIgnoreCase(trimmed, "commands")) return .commands;
    if (std.ascii.eqlIgnoreCase(trimmed, "tool") or std.ascii.eqlIgnoreCase(trimmed, "tools")) return .tools;
    if (std.ascii.eqlIgnoreCase(trimmed, "url") or std.ascii.eqlIgnoreCase(trimmed, "urls")) return .urls;
    if (std.ascii.eqlIgnoreCase(trimmed, "web-fetch-domain") or std.ascii.eqlIgnoreCase(trimmed, "web-fetch-domains")) return .web_fetch_domains;
    return null;
}

const AllowlistView = enum {
    effective,
    local,
    user,
};

fn parseAllowlistView(raw: []const u8) ?AllowlistView {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "effective")) return .effective;
    const scope = allowlistScope(trimmed) orelse return null;
    return switch (scope) {
        .local => .local,
        .user => .user,
    };
}

fn allowlistScopeWord(scope: config_runtime.PermissionScope) []const u8 {
    return switch (scope) {
        .user => "global",
        .local => "workspace",
    };
}

fn allowlistScope(word: []const u8) ?config_runtime.PermissionScope {
    if (std.ascii.eqlIgnoreCase(word, "global")) return .user;
    if (std.ascii.eqlIgnoreCase(word, "workspace")) return .local;
    return null;
}

fn allowlistViewWord(view: AllowlistView) []const u8 {
    return switch (view) {
        .effective => "effective",
        .local => "workspace",
        .user => "global",
    };
}

fn permissionShadowLabel(
    views: config_runtime.PermissionSourceViews,
    permission_scope: config_runtime.PermissionScope,
) []const u8 {
    if (permission_scope != .user or views.user.rules.len == 0) return "";
    if (views.user_shadowed_by_local) return "workspace settings";
    return "";
}

fn allowlistResetScopeLabel(scope: config_runtime.AllowlistResetScope) []const u8 {
    return switch (scope) {
        .all => "all",
        .commands => "commands",
        .tools => "tools",
        .urls => "urls",
        .web_fetch_domains => "web-fetch-domains",
    };
}

const AllowlistDisplayKind = enum {
    tool,
    command,
    url,
    web_fetch_domain,
};

const AllowlistRuleGroup = struct {
    kind: AllowlistDisplayKind,
    name: []const u8,
};

fn hasAllowlistRules(rules: []const types.PermissionRule) bool {
    for (rules) |rule| {
        if (allowlistRuleDisplayable(rule)) return true;
    }
    return false;
}

fn writeAllowlistRuleGroups(writer: *std.Io.Writer, rules: []const types.PermissionRule) !void {
    try writeAllowlistSection(writer, rules, .tool);
    try writeAllowlistSection(writer, rules, .command);
    try writeAllowlistSection(writer, rules, .url);
    try writeAllowlistSection(writer, rules, .web_fetch_domain);
}

fn writeAllowlistSection(writer: *std.Io.Writer, rules: []const types.PermissionRule, kind: AllowlistDisplayKind) !void {
    if (!hasAllowlistKind(rules, kind)) return;

    switch (kind) {
        .tool => try writer.writeAll("  tools:\n"),
        .command => try writer.writeAll("  commands:\n"),
        .url => try writer.writeAll("  urls:\n"),
        .web_fetch_domain => try writer.writeAll("  web-fetch domains:\n"),
    }

    for (rules, 0..) |rule, idx| {
        if (!allowlistRuleDisplayable(rule)) continue;
        const group = allowlistRuleGroup(rule);
        if (group.kind != kind) continue;
        if (allowlistGroupSeen(rules[0..idx], group)) continue;
        try writeAllowlistGroupLine(writer, rules, group);
    }
}

fn hasAllowlistKind(rules: []const types.PermissionRule, kind: AllowlistDisplayKind) bool {
    for (rules) |rule| {
        if (!allowlistRuleDisplayable(rule)) continue;
        if (allowlistRuleGroup(rule).kind == kind) return true;
    }
    return false;
}

fn writeAllowlistGroupLine(writer: *std.Io.Writer, rules: []const types.PermissionRule, group: AllowlistRuleGroup) !void {
    switch (group.kind) {
        .tool => try writer.print("    {f}: ", .{text_utils.terminalSafe(group.name)}),
        .command, .url, .web_fetch_domain => try writer.writeAll("    "),
    }

    var first = true;
    for (rules) |rule| {
        if (!allowlistRuleDisplayable(rule)) continue;
        if (!sameAllowlistGroup(allowlistRuleGroup(rule), group)) continue;
        if (!first) try writer.writeAll(", ");
        first = false;
        try writeAllowlistPattern(writer, group, rule.pattern);
    }
    try writer.writeByte('\n');
}

fn writeAllowlistPattern(writer: *std.Io.Writer, group: AllowlistRuleGroup, pattern: []const u8) !void {
    if (group.kind == .tool and std.mem.eql(u8, pattern, "*") and isWorkspacePathToolPermission(group.name)) {
        try writer.writeAll("workspace");
        return;
    }
    try writer.print("{f}", .{text_utils.terminalSafe(pattern)});
}

fn isWorkspacePathToolPermission(permission: []const u8) bool {
    const path_permissions = [_][]const u8{
        "edit",
        "read",
        "glob",
        "grep",
    };
    for (path_permissions) |path_permission| {
        if (std.mem.eql(u8, permission, path_permission)) return true;
    }
    return false;
}

fn allowlistGroupSeen(rules: []const types.PermissionRule, group: AllowlistRuleGroup) bool {
    for (rules) |rule| {
        if (!allowlistRuleDisplayable(rule)) continue;
        if (sameAllowlistGroup(allowlistRuleGroup(rule), group)) return true;
    }
    return false;
}

fn allowlistRuleGroup(rule: types.PermissionRule) AllowlistRuleGroup {
    if (std.mem.eql(u8, rule.permission, "bash")) {
        return .{ .kind = .command, .name = "command" };
    }
    if (std.mem.eql(u8, rule.permission, "url")) {
        return .{ .kind = .url, .name = "url" };
    }
    if (std.mem.eql(u8, rule.permission, permissions.web_fetch_permission)) {
        return .{ .kind = .web_fetch_domain, .name = "web-fetch-domain" };
    }
    return .{ .kind = .tool, .name = rule.permission };
}

fn allowlistRuleDisplayable(rule: types.PermissionRule) bool {
    if (rule.action != .allow) return false;
    if (std.mem.eql(u8, rule.permission, permissions.web_fetch_permission)) {
        return permissions.isCanonicalWebFetchDomainPattern(rule.pattern);
    }
    return true;
}

fn sameAllowlistGroup(a: AllowlistRuleGroup, b: AllowlistRuleGroup) bool {
    return a.kind == b.kind and std.mem.eql(u8, a.name, b.name);
}

fn formatAllowlistChange(
    alloc: std.mem.Allocator,
    verb: []const u8,
    target: AllowlistTarget,
    permission_scope: config_runtime.PermissionScope,
    detail: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try fmt_rt.print(&out.writer, "{s} ", .{verb});
    const pattern = text_utils.terminalSafe(target.pattern);
    switch (target.kind) {
        .command => try out.writer.print("command: \"{f}\"", .{pattern}),
        .url => try out.writer.print("url: \"{f}\"", .{pattern}),
        .tool => try out.writer.print("tool {f}: \"{f}\"", .{ text_utils.terminalSafe(target.category), pattern }),
        .web_fetch_domain => try out.writer.print("web-fetch-domain: \"{f}\"", .{pattern}),
    }
    try fmt_rt.print(&out.writer, " (scope={s})", .{allowlistScopeWord(permission_scope)});
    if (detail.len > 0) try fmt_rt.print(&out.writer, "; {s}", .{detail});
    return out.toOwnedSlice();
}

const FakeSession = struct {
    history_len: usize = 0,

    fn historyLen(self: *FakeSession) usize {
        return self.history_len;
    }
};

const FakeWorker = struct {
    synced_mode: ?types.PermissionMode = null,
    synced_state_mode: ?types.PermissionMode = null,
    synced_model: ?[]u8 = null,
    synced_model_alloc: ?std.mem.Allocator = null,
    synced_fast_mode: ?bool = null,
    fast_sync_count: usize = 0,
    agent_turn_settings: struct {
        ultrafast_mode: bool = false,
    } = .{},
    synced_ultrafast_mode: ?bool = null,
    ultrafast_sync_count: usize = 0,
    synced_effort: ?types.ReasoningEffort = null,
    effort_sync_count: usize = 0,

    fn deinit(self: *FakeWorker) void {
        if (self.synced_model) |model| self.synced_model_alloc.?.free(model);
        self.* = .{};
    }

    pub fn syncQueuedPromptPermissionSnapshot(self: *FakeWorker, snapshot: worker_runtime.PermissionSnapshot) void {
        self.synced_mode = snapshot.mode;
    }

    pub fn syncQueuedPromptPermissionState(self: *FakeWorker, alloc: std.mem.Allocator, grants: []const types.PermissionGrant, snapshot: worker_runtime.PermissionSnapshot) !void {
        _ = alloc;
        _ = grants;
        self.synced_state_mode = snapshot.mode;
    }

    fn syncQueuedPromptModel(self: *FakeWorker, alloc: std.mem.Allocator, model: []const u8) !void {
        if (self.synced_model) |old| {
            self.synced_model_alloc.?.free(old);
            self.synced_model = null;
            self.synced_model_alloc = null;
        }
        self.synced_model = try alloc.dupe(u8, model);
        self.synced_model_alloc = alloc;
    }

    fn syncQueuedPromptFastMode(self: *FakeWorker, enabled: bool) void {
        self.synced_fast_mode = enabled;
        self.fast_sync_count += 1;
    }

    fn syncQueuedPromptUltrafastMode(self: *FakeWorker, enabled: bool) void {
        self.synced_ultrafast_mode = enabled;
        self.ultrafast_sync_count += 1;
    }

    fn syncQueuedPromptEffort(self: *FakeWorker, effort: types.ReasoningEffort) void {
        self.synced_effort = effort;
        self.effort_sync_count += 1;
    }
};

const FakeHistoryCommandApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []u8,
    prompt_history: prompt_history_runtime.PromptHistoryRuntime = .{},
    transcript: std.ArrayList(u8) = .empty,
    last_tone: ?types.NoticeTone = null,

    fn init(
        alloc: std.mem.Allocator,
        home: []const u8,
        workspace_root: []const u8,
    ) !FakeHistoryCommandApp {
        var app = FakeHistoryCommandApp{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
        errdefer app.deinit();
        _ = try app.prompt_history.initialize(alloc, home, true, true);
        return app;
    }

    fn deinit(self: *FakeHistoryCommandApp) void {
        self.prompt_history.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    fn writeDomainNotice(self: *FakeHistoryCommandApp, notice: types.SemanticNotice, _: bool) !void {
        self.last_tone = notice.tone;
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }
};

const FakeApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []u8,
    tool_registry: tool_dispatch.Registry = .{},
    selected_model: std.ArrayList(u8) = .empty,
    selected_provider: model_provider.ProviderId = .gateway,
    auth: auth_runtime.Runtime = .{},
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: app_permission_runtime.State = .{},
    shell: struct {
        render_requests: render_request.RenderRequestState = .{},
    } = .{},
    transcript: std.ArrayList(u8) = .empty,
    agent_step_limit: usize = 24,
    fast_mode: bool = false,
    hidden_fast_mode: bool = false,
    main_agent: struct {
        effort: types.ReasoningEffort = .auto,
        session: FakeSession = .{},
        worker: FakeWorker = .{},
    } = .{},
    cached_ids: ?[]const []const u8 = null,
    gateway_metadata_model: ?[]const u8 = null,
    gateway_metadata: model_capabilities.GatewayMetadata = .{},
    fetch_ids: []const []const u8 = &.{},
    fail_fetch: bool = false,
    last_tone: ?types.NoticeTone = null,
    model_cache_loading: bool = false,
    catalog_misses_left: usize = 0,
    capability_reads: usize = 0,
    preference_commit_count: usize = 0,
    last_preference_model: std.ArrayList(u8) = .empty,
    last_preference_provider: ?model_provider.ProviderId = null,
    last_preference_effort: ?types.ReasoningEffort = null,
    last_preference_fast_mode: ?bool = null,
    last_preference_ultrafast_mode: ?bool = null,
    preference_settings_error: ?anyerror = null,
    preference_session_error: ?anyerror = null,
    preference_failure_cleanup: config_runtime.LegacyCleanup = .{},
    post_commit_resolution_error: ?anyerror = null,
    post_commit_resolution_diagnostic: ?config_runtime.ConfigDiagnosticCause = null,
    post_commit_resolution_count: usize = 0,
    permission_mode_preference_commit_count: usize = 0,
    last_preference_permission_mode: ?types.PermissionMode = null,
    semantic_write_count: usize = 0,
    terminal_title_label: [128]u8 = undefined,
    terminal_title_label_len: usize = 0,

    fn init(alloc: std.mem.Allocator, workspace_root: []const u8, model: []const u8) !FakeApp {
        var app = FakeApp{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
        errdefer app.deinit();
        try app.selected_model.appendSlice(alloc, model);
        return app;
    }

    fn deinit(self: *FakeApp) void {
        self.selected_model.deinit(self.alloc);
        self.auth.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        self.agent().worker.deinit();
        self.transcript.deinit(self.alloc);
        self.last_preference_model.deinit(self.alloc);
        self.preference_failure_cleanup.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn writeDomainNotice(self: *FakeApp, notice: types.SemanticNotice, _: bool) !void {
        self.semantic_write_count += 1;
        self.last_tone = notice.tone;
        const rendered = if (notice.topic.len > 0)
            try self.alloc.print("{s} {s}: {s}\n", .{
                types.noticeGlyph(notice.tone),
                notice.topic,
                notice.body,
            })
        else
            try self.alloc.print("{s} {s}\n", .{ types.noticeGlyph(notice.tone), notice.body });
        defer self.alloc.free(rendered);
        try self.transcript.appendSlice(self.alloc, rendered);
    }

    fn text(self: *const FakeApp) []const u8 {
        return self.transcript.items;
    }

    fn clearTranscript(self: *FakeApp) void {
        self.transcript.clearRetainingCapacity();
    }

    fn toolRegistry(self: *const FakeApp, _: anytype) tool_dispatch.Registry {
        return self.tool_registry;
    }

    pub fn terminalTitle(self: *FakeApp) host.TerminalTitle {
        return .{
            .context = self,
            .set_fn = setTerminalTitleLabelForTest,
            .clear_fn = clearTerminalTitleForTest,
        };
    }

    fn setTerminalTitleLabelForTest(raw: ?*anyopaque, label: []const u8) void {
        const self: *FakeApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = @min(label.len, self.terminal_title_label.len);
        @memcpy(
            self.terminal_title_label[0..self.terminal_title_label_len],
            label[0..self.terminal_title_label_len],
        );
    }

    fn clearTerminalTitleForTest(raw: ?*anyopaque) void {
        const self: *FakeApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = 0;
    }

    fn terminalTitleLabelText(self: *const FakeApp) []const u8 {
        return self.terminal_title_label[0..self.terminal_title_label_len];
    }

    fn snapshotCachedModelIds(self: *FakeApp, alloc: std.mem.Allocator) !?std.ArrayList([]u8) {
        if (self.cached_ids) |ids| return try makeStringList(alloc, ids);
        return null;
    }

    pub fn persistPermissionModePreference(self: *FakeApp, mode: types.PermissionMode) !void {
        self.permission_mode_preference_commit_count += 1;
        self.last_preference_permission_mode = mode;
    }

    pub fn resolvedModelCapabilities(self: *FakeApp, model: []const u8) model_capabilities.Capabilities {
        self.capability_reads += 1;
        if (self.catalog_misses_left > 0) {
            self.catalog_misses_left -= 1;
            var missed = model_capabilities.capabilitiesForModel(model);
            missed.catalog_loading = true;
            return missed;
        }
        var capabilities = model_capabilities.capabilitiesForModel(model);
        if (self.gateway_metadata_model) |metadata_model| {
            if (std.mem.eql(u8, metadata_model, model)) {
                capabilities = model_capabilities.resolveCapabilities(model, self.gateway_metadata);
            }
        }
        capabilities.catalog_loading = self.model_cache_loading;
        return capabilities;
    }

    pub fn isModelCacheLoading(self: *const FakeApp) bool {
        return self.model_cache_loading;
    }

    pub fn fastModeOf(self: *const FakeApp, who: *const @FieldType(FakeApp, "main_agent")) bool {
        return if (who == &self.main_agent) self.fast_mode else self.hidden_fast_mode;
    }

    pub fn setFastModeFor(self: *FakeApp, who: *const @FieldType(FakeApp, "main_agent"), enabled: bool) void {
        if (who == &self.main_agent) self.fast_mode = enabled else self.hidden_fast_mode = enabled;
    }

    fn setGatewayControls(
        self: *FakeApp,
        model: []const u8,
        efforts: []const types.ReasoningEffort,
        supports_fast_mode: bool,
    ) void {
        self.gateway_metadata_model = model;
        self.gateway_metadata = .{
            .reasoning_efforts = .fromSlice(efforts),
            .supports_fast_mode = supports_fast_mode,
        };
    }

    fn fetchModelIds(self: *FakeApp) !std.ArrayList([]u8) {
        if (self.fail_fetch) return error.FetchFailed;
        return makeStringList(self.alloc, self.fetch_ids);
    }

    pub fn loadDetailedSettingsForNotice(self: *FakeApp) !config_runtime.DetailedSettings {
        self.post_commit_resolution_count += 1;
        if (self.post_commit_resolution_error) |err| return err;
        if (self.post_commit_resolution_diagnostic) |cause| {
            const diagnostics = try self.alloc.alloc(config_runtime.ConfigDiagnostic, 1);
            diagnostics[0] = .{ .layer = .user, .cause = cause };
            return .{
                .settings = .{},
                .diagnostics = diagnostics,
            };
        }
        return config_runtime.loadMergedSettingsDetailed(self.alloc, self.workspace_root);
    }

    pub fn persistRuntimePreferences(
        self: *FakeApp,
        _: anytype,
        patch: app_session_runtime.SessionPreferencePatch,
    ) app_session_runtime.PreferenceCommitResult {
        self.preference_commit_count += 1;
        self.last_preference_provider = patch.provider;
        self.last_preference_model.clearRetainingCapacity();
        if (patch.model) |model| {
            self.last_preference_model.appendSlice(self.alloc, model) catch
                return .{ .settings_error = error.OutOfMemory };
        }
        self.last_preference_effort = patch.effort;
        self.last_preference_fast_mode = patch.fast_mode;
        self.last_preference_ultrafast_mode = patch.ultrafast_mode;
        if (self.preference_settings_error == null) {
            const attempt = config_runtime.attemptUserPreferences(
                self.alloc,
                patch.userSettingsPatch(),
            );
            return switch (attempt) {
                .outcome => |outcome| .{
                    .settings_outcome = outcome,
                    .session_error = self.preference_session_error,
                },
                .failure => |failure| .{
                    .settings_error = failure.err,
                    .settings_failure_cleanup = failure.cleanup,
                    .session_error = self.preference_session_error,
                },
            };
        }
        const cleanup = self.preference_failure_cleanup;
        self.preference_failure_cleanup = .{};
        return .{
            .settings_error = self.preference_settings_error,
            .settings_failure_cleanup = cleanup,
            .session_error = self.preference_session_error,
        };
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn makeStringList(alloc: std.mem.Allocator, ids: []const []const u8) !std.ArrayList([]u8) {
    var list: std.ArrayList([]u8) = .empty;
    errdefer freeStringList(alloc, &list);
    for (ids) |id| {
        try list.append(alloc, try alloc.dupe(u8, id));
    }
    return list;
}

const SessionCommandTestHome = struct {
    alloc: std.mem.Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: std.mem.Allocator, home: ?[]const u8) !*SessionCommandTestHome {
        const self = try alloc.create(SessionCommandTestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        if (home) |value| {
            try self.map.put("HOME", value);
        }
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *SessionCommandTestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const HeldQueryFakeApp = struct {
    main_agent: agents.Agent = .{},
    drops: usize = 0,

    pub fn agent(self: *HeldQueryFakeApp) *agents.Agent {
        return &self.main_agent;
    }

    pub fn dropHeldModelQuery(self: *HeldQueryFakeApp, reason: []const u8) void {
        std.debug.assert(std.mem.eql(u8, reason, "model_chosen"));
        self.drops += 1;
    }
};

const ModelNoticeFakeApp = struct {
    alloc: std.mem.Allocator,
    main_agent: agents.Agent = .{},
    child_agent: agents.Agent = .{},
    fast_mode: bool = false,
    child_fast: bool = true,

    pub fn agent(self: *ModelNoticeFakeApp) *agents.Agent {
        return &self.main_agent;
    }

    pub fn fastModeOf(self: *ModelNoticeFakeApp, who: *const agents.Agent) bool {
        return if (who == &self.main_agent) self.fast_mode else self.child_fast;
    }

    pub fn agentNameOf(self: *ModelNoticeFakeApp, who: *const agents.Agent) []const u8 {
        return if (who == &self.main_agent) "main" else "payer";
    }
};
