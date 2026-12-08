const std = @import("std");
const agents = @import("../agents/agents.zig");
const config_runtime = @import("../config/config_runtime.zig");
const configured_provider = @import("../config/configured_provider.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const credentials = @import("../auth/credentials.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const sign_in_trace = @import("../auth/sign_in_trace.zig");
const login_flow = @import("../auth/login_flow.zig");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const pending_revocation = @import("../auth/pending_revocation.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const chatgpt_oauth = @import("../auth/chatgpt_oauth.zig");
const gemini_api_key = @import("../auth/gemini_api_key.zig");
const google_oauth = @import("../auth/google_oauth.zig");
const grok_oauth = @import("../auth/grok_oauth.zig");
const text_utils = @import("../shared/text_utils.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const auth_transition = @import("../auth/auth_transition.zig");
const model_provider = @import("../config/model_provider.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const catalog_failure_text = @import("../gateway/catalog_failure_text.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const token_pass_runtime = @import("token_pass_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const picker_state = @import("../input/picker_state.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const types = @import("../shared/types.zig");

fn oauthAuthEnabled(comptime App: type) bool {
    return runtime_profile.allows(App, .native_auth) or
        runtime_profile.allows(App, .js_host_auth);
}

const ProviderSwitchDecision = auth_transition.ProviderSwitchDecision;
const ProviderSwitchIntent = auth_transition.ProviderSwitchIntent;
const decideProviderSwitch = auth_transition.decideProviderSwitch;
const provider_busy_message = "Provider switching is unavailable until active and queued work finishes.";

fn providerFailureMessage(
    intent: ProviderSwitchIntent,
    ordinary: []const u8,
    after_oauth: []const u8,
) []const u8 {
    return if (intent == .post_oauth) after_oauth else ordinary;
}

fn selectCatalogModel(
    entries: []const model_catalog.ModelCatalogEntry,
    primary: ?[]const u8,
    secondary: ?[]const u8,
) ?[]const u8 {
    for ([_]?[]const u8{ primary, secondary }) |maybe_candidate| {
        const candidate = maybe_candidate orelse continue;
        for (entries) |entry| {
            if (std.mem.eql(u8, candidate, entry.id)) return entry.id;
        }
    }
    return if (entries.len > 0) entries[0].id else null;
}

fn hostManagesAuth(app: anytype) bool {
    if (comptime @hasDecl(@TypeOf(app.auth), "isHostManaged")) {
        return app.auth.isHostManaged();
    }
    return false;
}

const TeamCatalogValidation = union(enum) {
    rejected: team_readiness.State,
    accepted: struct {
        model: ?[]u8 = null,
        has_token_pass_marks: bool = false,
        unanswered_status: ?u16 = null,
    },

    fn deinit(self: *TeamCatalogValidation, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .accepted => |accepted| if (accepted.model) |owned| alloc.free(owned),
            .rejected => {},
        }
        self.* = undefined;
    }
};

fn teamRefusalText(alloc: std.mem.Allocator, team: login_flow.Team) std.mem.Allocator.Error![]u8 {
    const prefix = "{f} ({f}) cannot use AI Gateway: ";
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    return switch (team.state) {
        .refused => |refused| switch (refused.reason) {
            .no_access => alloc.print(prefix ++ "this login has no access to the team (HTTP {d}). Choose another team, or ask a team owner for access.", .{ name, slug, refused.http_status }),
            .login_not_accepted_here => alloc.print(prefix ++ "AI Gateway did not accept this login for the team (HTTP {d}). Choose another team, or ask a team owner for access.", .{ name, slug, refused.http_status }),
            .no_models => alloc.print(prefix ++ "AI Gateway lists no models for the team. Choose another team.", .{ name, slug }),
            .refused => alloc.print(prefix ++ "AI Gateway refused the team (HTTP {d}). Choose another team.", .{ name, slug, refused.http_status }),
        },
        .usable, .unchecked, .busy, .needs_team_sign_in => alloc.print(prefix ++ "AI Gateway did not accept the team.", .{ name, slug }),
    };
}

fn providerCatalogFailureText(
    alloc: std.mem.Allocator,
    target: model_provider.ProviderId,
    post_oauth: bool,
    failure: model_catalog.Failure,
    source: ?credentials.Source,
) std.mem.Allocator.Error![]u8 {
    const reason = try catalog_failure_text.reason(alloc, target, failure, .{ .surface = .tui, .source = source });
    defer alloc.free(reason);
    const lead = if (post_oauth and failure.category != .cancellation) "Subscription sign-in completed, but " else "";
    return alloc.print("{s}{s} The current provider is unchanged.", .{ lead, reason });
}

fn teamChoiceText(alloc: std.mem.Allocator, team: login_flow.Team, in_use: bool) std.mem.Allocator.Error![]u8 {
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    if (in_use) return alloc.print("Using Vercel team {f} ({f}).", .{ name, slug });
    return alloc.print("Changed Vercel team to {f} ({f}).", .{ name, slug });
}

fn teamSignInStartText(alloc: std.mem.Allocator, team: login_flow.Team) std.mem.Allocator.Error![]u8 {
    const saml = switch (team.state) {
        .needs_team_sign_in => |needs| needs.saml,
        .usable, .unchecked, .refused, .busy => false,
    };
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    if (saml) {
        return alloc.print("{f} ({f}) uses SAML single sign-on. Sign in with SSO on the Vercel page, then approve fx. The current team stays until then; Esc cancels.", .{ name, slug });
    }
    return alloc.print("{f} ({f}) needs you to sign in to it again. Sign in on the Vercel page, then approve fx. The current team stays until then; Esc cancels.", .{ name, slug });
}

fn teamSignInKeptText(
    alloc: std.mem.Allocator,
    target: login_flow.Team,
    with_new_login: ?login_flow.Team,
) std.mem.Allocator.Error![]u8 {
    const team = with_new_login orelse return alloc.print(
        "The sign-in finished, but that Vercel account has no team {f} ({f}). Sign in with the account that belongs to the team. The current team is unchanged.",
        .{ text_utils.terminalSafe(target.name), text_utils.terminalSafe(target.slug) },
    );
    switch (team.state) {
        .needs_team_sign_in => |needs| return alloc.print(
            "The sign-in finished, but Vercel still limits {f} ({f}) for this login. Ask a team owner to check your {s}access. The current team is unchanged.",
            .{ text_utils.terminalSafe(team.name), text_utils.terminalSafe(team.slug), if (needs.saml) "SAML " else "" },
        ),
        .refused => {
            const refusal = try teamRefusalText(alloc, team);
            defer alloc.free(refusal);
            return alloc.print("{s} The current team is unchanged.", .{refusal});
        },
        .usable, .unchecked, .busy => return alloc.print("The sign-in finished, but fx kept the current team.", .{}),
    }
}

fn teamsLostText(
    alloc: std.mem.Allocator,
    old_teams: []const login_flow.Team,
    new_teams: []const login_flow.Team,
) std.mem.Allocator.Error!?[]u8 {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    var lost: usize = 0;
    for (old_teams) |old| {
        const now = teamWithId(new_teams, old.id);
        if (!team_readiness.lostWithNewLogin(old.state, if (now) |team| team.state else null)) continue;
        const mark = if (now) |team| team_readiness.rowMark(team.state) else "not in the team list";
        text.writer.print("{s}{f} ({f}): {s}", .{ if (lost == 0) "" else "; ", text_utils.terminalSafe(old.name), text_utils.terminalSafe(old.slug), mark }) catch return error.OutOfMemory;
        lost += 1;
    }
    if (lost == 0) return null;
    return try alloc.print("With the new login, fx cannot use {s} as before: {s}.", .{ if (lost == 1) "this team" else "these teams", text.written() });
}

fn teamWithId(teams: []const login_flow.Team, id: []const u8) ?login_flow.Team {
    for (teams) |team| {
        if (std.mem.eql(u8, team.id, id)) return team;
    }
    return null;
}

const login_refused_everywhere_text = "AI Gateway did not accept this fx login for any team (HTTP 401). Run /login to sign in again.";

fn noUsableTeamText(alloc: std.mem.Allocator, teams: []const login_flow.Team) std.mem.Allocator.Error!?[]u8 {
    if (team_readiness.loginRefusedEverywhere(teams)) return try alloc.dupe(u8, login_refused_everywhere_text);
    if (teams.len == 0) return null;
    for (teams) |team| switch (team.state) {
        .refused => {},
        .usable, .unchecked, .busy, .needs_team_sign_in => return null,
    };
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    text.writer.writeAll("None of your Vercel teams can use AI Gateway with this login.") catch return error.OutOfMemory;
    for (teams) |team| {
        const refused = team.state.refused;
        text.writer.print("\n{f}: {s}", .{ text_utils.terminalSafe(team.name), team_readiness.rowMark(team.state) }) catch return error.OutOfMemory;
        switch (refused.reason) {
            .no_access, .refused => text.writer.print(" (HTTP {d})", .{refused.http_status}) catch return error.OutOfMemory,
            .login_not_accepted_here, .no_models => {},
        }
    }
    return try text.toOwnedSlice();
}

fn testTeam(id: []const u8, slug: []const u8, name: []const u8, state: team_readiness.State) login_flow.Team {
    return .{ .id = @constCast(id), .slug = @constCast(slug), .name = @constCast(name), .state = state };
}

pub const PendingPromptCredentialReadiness = enum {
    pending,
    current,
    rejected,
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        fn compactionOwnsCredentialFeedback(_: *const App, agent: *const AppAgent) bool {
            return if (comptime agents.hasAgentField(App, "submission")) agent.submission.compaction_pending else false;
        }

        fn ensurePromptCredential(app: *App, agent: *AppAgent) !bool {
            if (comptime @hasField(App, "provider_selection")) {
                if (app.provider_selection.model_requests_blocked) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Repair profile settings and restart fx before sending a message.",
                    });
                    return false;
                }
            }
            if (try rejectPendingPreparation(app)) return false;
            if (comptime provider_runtime.supported(App) and
                @hasDecl(@TypeOf(app.auth), "selectForProvider"))
            {
                const provider = provider_runtime.providerOf(app, agent);
                if (provider == .configured or !model_provider.authorizesCredential(provider, app.auth.credentialSource())) {
                    const selection = selectProviderCredential(app, provider) catch |err| {
                        if (err == error.OutOfMemory) return err;
                        debug_trace.logf("auth", "prompt credential preference load failed err={s}", .{@errorName(err)});
                        if (compactionOwnsCredentialFeedback(app, agent)) return false;
                        try writeAuthNotice(app, .{
                            .topic = "auth",
                            .tone = .@"error",
                            .body = "Could not load authentication settings. Check user settings, then press enter to retry.",
                        });
                        return false;
                    };
                    switch (selection) {
                        .selected => applyCredentialChange(app, true),
                        .unchanged => {},
                        .failed => |failure| return recoverCredentialFailure(app, agent, failure.source, failure.err),
                        .missing => return missingPromptCredential(app, agent, provider),
                    }
                }
            }
            if (app.auth.credentialSource() != null) return true;
            return missingPromptCredential(app, agent, .gateway);
        }

        fn selectProviderCredential(app: *App, provider: model_provider.ProviderId) !auth_runtime.ProviderCredentialSelection {
            if (hostManagesAuth(app) or (provider != .configured and model_provider.authorizesCredential(provider, app.auth.credentialSource()))) return .unchanged;
            var preferred: ?credentials.Source = null;
            if ((provider == .gateway or provider == .google) and !host_target.is_wasm) {
                var settings = try config_runtime.loadMergedSettings(app.alloc, app.workspace_root);
                defer settings.deinit(app.alloc);
                preferred = if (model_provider.authorizesCredential(provider, settings.credential_source))
                    settings.credential_source
                else
                    null;
            }
            return app.auth.selectForProvider(app.alloc, provider, preferred);
        }

        pub fn restoreSessionCredential(app: *App, previous_provider: model_provider.ProviderId) !void {
            const provider = provider_runtime.provider(app);
            const provider_changed = !previous_provider.same_authority(provider);
            if (provider_changed) {
                app.auth.cancelPromptCredentialRefresh();
                app.model_cache.resetForProviderChange();
            }
            if (comptime host_target.is_wasm) return;
            if (hostManagesAuth(app)) return;
            const selection = selectProviderCredential(app, provider) catch |err| {
                if (err == error.OutOfMemory) return err;
                debug_trace.logf("auth", "resumed credential preference load failed err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not load authentication settings for the resumed session. Check user settings and retry.",
                }, true);
                app.shell.render_requests.request(.footer);
                return;
            };
            switch (selection) {
                .selected => app.model_cache.reset(),
                .unchanged => {},
                .missing => try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = switch (provider) {
                        .gateway => credentials.missing_interactive_credential_message,
                        .codex => credentials.missing_chatgpt_interactive_credential_message,
                        .grok => credentials.missing_grok_interactive_credential_message,
                        .google => "Google authentication is unavailable.",
                        .configured => "Configured provider authentication is unavailable. Check the connection's auth in ~/.fx/settings.json.",
                    },
                }, true),
                .failed => |failure| {
                    debug_trace.logf("auth", "resumed credential unavailable source={t} err={s}", .{ failure.source, @errorName(failure.err) });
                    const body = try credentialFailureText(app.alloc, failure);
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "auth", .tone = .@"error", .body = body }, true);
                },
            }
            app.shell.render_requests.request(.footer);
        }

        fn missingPromptCredential(app: *App, agent: *AppAgent, provider: model_provider.ProviderId) !bool {
            if (provider != .gateway) {
                if (compactionOwnsCredentialFeedback(app, agent)) return false;
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = if (provider == .configured)
                        "Configured provider authentication is unavailable. Check the connection's auth in ~/.fx/settings.json."
                    else if (provider == .google)
                        "Google authentication is unavailable."
                    else if (provider == .grok)
                        credentials.missing_grok_interactive_credential_message
                    else
                        credentials.missing_chatgpt_interactive_credential_message,
                }, true);
                app.shell.render_requests.request(.footer);
                return false;
            }

            const auth_view = app.auth.view();
            if (auth_view.onboarding_skipped) {
                if (compactionOwnsCredentialFeedback(app, agent)) return false;
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = credentials.missing_interactive_credential_message,
                }, true);
            } else if (!app.auth.pickerView().active) {
                try app.auth.refreshSourceInventory(app.alloc);
                app.auth.openOnboardingPicker(app.alloc);
            }
            app.shell.render_requests.request(.footer);
            return false;
        }

        pub fn runLoginCommand(app: *App, agent: *AppAgent) !void {
            if (hostManagesAuth(app)) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = credentials.host_managed_auth_message });
                return;
            }
            if (comptime !oauthAuthEnabled(App)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Set FX_API_KEY through createFxTerminal() to authenticate this WASM session.",
                }, true);
                return;
            }
            if (comptime host_target.is_wasm) {
                try beginSignIn(app, agent, false);
                return;
            }
            try beginProviderPickerInventoryRefresh(app, agent, .provider_picker_login);
        }

        pub fn runLogoutCommand(app: *App, agent: *AppAgent, target: []const u8) !void {
            if (try rejectPendingPreparation(app)) return;
            if (try rejectFinishingSignInRefresh(app)) return;
            if (hostManagesAuth(app)) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = credentials.host_managed_auth_message });
                return;
            }
            if (comptime !oauthAuthEnabled(App)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Authentication is owned by the embedding SDK for this WASM session.",
                }, true);
                return;
            }
            const logout_args = parseLogoutCommandArgs(app.alloc, target) catch |err| {
                try writeAuthNotice(app, .{
                    .topic = "",
                    .tone = .warning,
                    .body = switch (err) {
                        error.DisconnectNeedsGoogle => "/logout: --disconnect works only with google",
                        else => "usage: /" ++ builtin_commands.logout_usage,
                    },
                });
                return;
            };
            const requested_provider = logout_args.provider;
            try app.flushBeforeBlockingExternalWork();
            const selected_provider: model_provider.ProviderId = if (comptime provider_runtime.supported(App))
                provider_runtime.providerOf(app, agent)
            else
                .gateway;
            const provider_inventory = if (comptime @hasDecl(@TypeOf(app.auth), "pickerView")) inventory: {
                try app.auth.refreshSourceInventory(app.alloc);
                break :inventory app.auth.pickerView().available_sources;
            } else @as(auth_runtime.SourceSet, .empty);
            const logout_provider = auth_transition.decideLogoutProvider(.{
                .requested = requested_provider,
                .selected = selected_provider,
                .active_source = app.auth.credentialSource(),
                .available_sources = provider_inventory,
            });
            if (logout_args.disconnect and logout_provider != .google) {
                try writeAuthNotice(app, .{
                    .topic = "",
                    .tone = .warning,
                    .body = "/logout: --disconnect works only with google",
                });
                return;
            }
            const hold_turn_start = logout_provider.eql(selected_provider) and logout_provider != .gateway;
            if (hold_turn_start and (agent.stream.active or !agent.worker.tryHoldTurnStart())) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Sign out is unavailable until active and queued work finishes.",
                });
                return;
            }
            defer if (hold_turn_start) agent.worker.releaseTurnStartHold();
            if (logout_provider == .google) return logoutGoogleWithOptions(app, agent, logout_args.disconnect);
            if (logout_provider == .grok) return logoutGrok(app, agent);
            if (logout_provider == .codex) return logoutCodex(app, agent);
            return logoutFxLogin(app);
        }

        fn logoutGoogle(app: *App, agent: *AppAgent) !void {
            return logoutGoogleWithOptions(app, agent, false);
        }

        fn logoutGoogleWithOptions(app: *App, agent: *AppAgent, disconnect: bool) !void {
            if (disconnect) {
                const local = google_oauth.disconnectLocally(std.heap.c_allocator, null) catch {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Could not durably remove saved Google session. The current source is unchanged.",
                    });
                    return;
                };
                var revocation: ?auth_runtime.RemoteRevocation = if (local.refresh_token) |token| .{ .google = token } else null;
                defer if (revocation) |pending| releaseRemoteRevocation(pending, local.kept);
                var key_delete_failed = false;
                const key_deleted = gemini_api_key.delete(app.alloc) catch blk: {
                    key_delete_failed = true;
                    break :blk false;
                };
                const changed = if (comptime @hasDecl(@TypeOf(app.auth), "reconcileAfterGoogleLogout"))
                    try app.auth.reconcileAfterGoogleLogout(app.alloc)
                else
                    false;
                applyCredentialChange(app, changed);
                if (key_deleted) {
                    try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = "Signed out of Google." });
                }
                if (local.local_deleted) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = "Signed out on this device. Disconnecting your Google Account...",
                    });
                } else if (!key_deleted and !key_delete_failed) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = "No Google Account session found.",
                    });
                }
                try reconcileSubscriptionLogout(app, agent, .google);
                try startRemoteRevocation(app, &revocation, local.kept);
                if (key_delete_failed) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = if (local.local_deleted or changed)
                            "Could not durably remove saved Gemini API key."
                        else
                            "Could not durably remove saved Gemini API key. The current source is unchanged.",
                    });
                }
                return;
            }

            const plan_deleted = google_oauth.signOutOnDevice(app.alloc, null) catch {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not durably remove saved Google session. The current source is unchanged.",
                });
                return;
            };
            var key_delete_failed = false;
            const key_deleted = gemini_api_key.delete(app.alloc) catch blk: {
                key_delete_failed = true;
                break :blk false;
            };
            const changed = if (comptime @hasDecl(@TypeOf(app.auth), "reconcileAfterGoogleLogout"))
                try app.auth.reconcileAfterGoogleLogout(app.alloc)
            else
                false;
            applyCredentialChange(app, changed);
            if (plan_deleted) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "Signed out of Google AI Ultra plan on this device.",
                });
            }
            if (key_deleted) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "Signed out of Google.",
                });
            }
            if (!plan_deleted and !key_deleted and !key_delete_failed) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "No Google API key found.",
                });
            }
            try reconcileSubscriptionLogout(app, agent, .google);
            if (key_delete_failed) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = if (plan_deleted or changed)
                        "Could not durably remove saved Gemini API key."
                    else
                        "Could not durably remove saved Gemini API key. The current source is unchanged.",
                });
            }
        }

        fn logoutCodex(app: *App, agent: *AppAgent) !void {
            const local = chatgpt_oauth.logoutLocally(std.heap.c_allocator) catch {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not durably sign out of Codex. The current source is unchanged.",
                });
                return;
            };
            var revocation: ?auth_runtime.RemoteRevocation = if (local.refresh_token) |token| .{ .codex = token } else null;
            defer if (revocation) |pending| releaseRemoteRevocation(pending, local.kept);
            const outcome = local.result;
            const changed = if (comptime @hasDecl(@TypeOf(app.auth), "reconcileAfterChatGptLogout"))
                try app.auth.reconcileAfterChatGptLogout(app.alloc)
            else
                false;
            applyCredentialChange(app, changed);
            try writeAuthNotice(app, switch (outcome.deletion) {
                .deleted => .{ .topic = "auth", .tone = .neutral, .body = "Signed out of Codex." },
                .missing => .{ .topic = "auth", .tone = .neutral, .body = "No Codex login session found." },
                .deleted_not_durable => .{ .topic = "auth", .tone = .warning, .body = "Signed out of Codex, but could not confirm the profile directory update." },
            });
            if (outcome.revocation_failed) {
                try writeRemoteRevocationWarning(app, .chatgpt_subscription, false);
            }
            try reconcileSubscriptionLogout(app, agent, .codex);
            try startRemoteRevocation(app, &revocation, local.kept);
        }

        fn logoutGrok(app: *App, agent: *AppAgent) !void {
            const local = grok_oauth.logoutLocally(std.heap.c_allocator) catch {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not durably sign out of Grok. The current source is unchanged.",
                });
                return;
            };
            var revocation: ?auth_runtime.RemoteRevocation = if (local.refresh_token) |token| .{ .grok = token } else null;
            defer if (revocation) |pending| releaseRemoteRevocation(pending, local.kept);
            const outcome = local.result;
            const changed = if (comptime @hasDecl(@TypeOf(app.auth), "reconcileAfterGrokLogout"))
                try app.auth.reconcileAfterGrokLogout(app.alloc)
            else
                false;
            applyCredentialChange(app, changed);
            try writeAuthNotice(app, switch (outcome.deletion) {
                .deleted => .{ .topic = "auth", .tone = .neutral, .body = "Signed out of Grok." },
                .missing => .{ .topic = "auth", .tone = .neutral, .body = "No Grok login session found." },
                .deleted_not_durable => .{ .topic = "auth", .tone = .warning, .body = "Signed out of Grok, but could not confirm the profile directory update." },
            });
            if (outcome.revocation_failed) {
                try writeRemoteRevocationWarning(app, .grok_subscription, false);
            }
            try reconcileSubscriptionLogout(app, agent, .grok);
            try startRemoteRevocation(app, &revocation, local.kept);
        }

        fn logoutFxLogin(app: *App) !void {
            const local = login_flow.logoutLocally(std.heap.c_allocator) catch |err| switch (err) {
                error.SessionDeleteFailed => {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Could not complete fx logout. The current source is unchanged.",
                    });
                    return;
                },
            };
            var revocation: ?auth_runtime.RemoteRevocation = if (local.session) |session| .{ .fx_login = session } else null;
            defer if (revocation) |pending| releaseRemoteRevocation(pending, local.kept);
            try applyLogoutResult(app, local.result);
            try startRemoteRevocation(app, &revocation, local.kept);
        }

        fn startRemoteRevocation(app: *App, pending: *?auth_runtime.RemoteRevocation, kept: ?pending_revocation.Lease) !void {
            var revocation = pending.* orelse return;
            pending.* = null;
            if (comptime !@hasDecl(@TypeOf(app.auth), "beginRemoteRevocation")) {
                revocation.abandon(kept);
                return;
            }
            const source = revocation.source();
            if (!app.auth.beginRemoteRevocation(revocation, kept)) {
                try writeRemoteRevocationWarning(app, source, kept != null);
            }
        }

        fn releaseRemoteRevocation(revocation: auth_runtime.RemoteRevocation, kept: ?pending_revocation.Lease) void {
            debug_trace.logf("auth", "remote revocation dropped reason=logout_error source={t}", .{revocation.source()});
            var owned = revocation;
            owned.abandon(kept);
        }

        pub fn collectRemoteRevocationFacts(app: *App) !void {
            while (app.auth.takeRemoteRevocation()) |outcome| {
                if (outcome.quiet) continue;
                if (outcome.failed) {
                    try writeRemoteRevocationWarning(app, outcome.source, outcome.retry_kept);
                } else if (outcome.source == .google_subscription) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = "Disconnected your Google Account.",
                    });
                }
            }
            const dropped = app.auth.takeKeptSignOutsDropped();
            if (dropped != 0) try writeDroppedKeptSignOutsWarning(app, dropped);
        }

        fn writeDroppedKeptSignOutsWarning(app: *App, dropped: u32) !void {
            const notice: pending_revocation.DroppedNotice = .{ .count = dropped };
            const body = try app.alloc.print("{f}", .{notice});
            defer app.alloc.free(body);
            try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
        }

        fn writeRemoteRevocationWarning(app: *App, source: credentials.Source, retry_kept: bool) !void {
            const grok = "The local Grok session was removed, but remote revocation could not be confirmed.";
            const codex = "The local Codex session was removed, but remote revocation could not be confirmed.";
            const google_base = "The local Google session was removed, but remote revocation could not be confirmed.";
            const google_connections = " You can also remove fx at " ++ google_oauth.connections_url ++ ".";
            const retry_later = " " ++ pending_revocation.retry_later ++ ".";
            try writeAuthNotice(app, .{
                .topic = "auth",
                .tone = .warning,
                .body = switch (source) {
                    .grok_subscription => if (retry_kept) grok ++ retry_later else grok,
                    .chatgpt_subscription => if (retry_kept) codex ++ retry_later else codex,
                    .google_subscription => if (retry_kept)
                        google_base ++ retry_later ++ google_connections
                    else
                        google_base ++ google_connections,
                    else => if (retry_kept) login_flow.remote_revocation_retry_warning else login_flow.remote_revocation_warning,
                },
            });
        }

        fn reconcileSubscriptionLogout(app: *App, agent: *AppAgent, removed: model_provider.ProviderId) !void {
            const selected = provider_runtime.providerOf(app, agent);
            if (!selected.eql(removed)) return;
            const candidates = auth_transition.logoutFallbackProviders(.{
                .requested = removed,
                .selected = selected,
                .active_source = app.auth.credentialSource(),
                .available_sources = app.auth.pickerView().available_sources,
            });
            if (candidates[0]) |target| {
                try startProviderSwitch(app, agent, target, false, .manual, candidates[1], null);
                return;
            }
            try app.writeDomainNotice(.{
                .topic = "provider",
                .tone = .warning,
                .body = "No connected provider is available. Use /provider to sign in.",
            }, true);
        }

        pub fn runProviderCommand(app: *App, agent: *AppAgent) !void {
            if (comptime !runtime_profile.allows(App, .native_auth)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "API key setup is unavailable in this WASM session.",
                }, true);
                return;
            }
            try beginProviderPickerInventoryRefresh(app, agent, .provider_picker_command);
        }

        pub fn openSetupHub(app: *App) !void {
            if (hostManagesAuth(app)) {
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = credentials.host_managed_auth_message });
                return;
            }
            if (comptime !runtime_profile.allows(App, .native_auth)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "API key setup is unavailable in this WASM session.",
                }, true);
                return;
            }
            switch (app.auth.beginSourceInventoryRefresh(app.alloc, .{
                .provider = provider_runtime.provider(app),
            })) {
                .started => {},
                .busy => try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Authentication inventory refresh is already in progress.",
                }),
                .failed => try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Authentication sources could not be checked. The picker remains closed.",
                }),
            }
        }

        pub fn reject_provider_picker_if_busy(app: *App, agent: *AppAgent) !bool {
            const turn_busy = agent.stream.active and !requestWaitsForSignIn(app, agent);
            if (!auth_transition.provider_work_busy(turn_busy, agent.worker.queuedPromptCount())) return false;
            try app.writeDomainNotice(.{
                .topic = "provider",
                .tone = .neutral,
                .body = provider_busy_message,
            }, true);
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn beginProviderPickerInventoryRefresh(
            app: *App,
            agent: *AppAgent,
            destination: auth_runtime.InventoryRefreshDestination,
        ) !void {
            if (try reject_provider_picker_if_busy(app, agent)) return;
            const prefix = switch (destination) {
                .provider_picker_login => picker_state.login_prefix,
                .provider_picker_command => picker_state.provider_prefix,
                .auth_picker => unreachable,
            };
            var prepared = try app.input_runtime.textReplacementState().prepare(app.alloc, prefix);
            defer prepared.deinit(app.alloc);
            switch (app.auth.beginSourceInventoryRefresh(app.alloc, .{
                .provider = provider_runtime.providerOf(app, agent),
                .destination = destination,
            })) {
                .started => {
                    app.input_runtime.textReplacementState().commit(app.alloc, &prepared);
                    app.shell.render_requests.request(.footer);
                },
                .busy => try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Authentication inventory refresh is already in progress.",
                }),
                .failed => try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Authentication sources could not be checked. The picker remains closed.",
                }),
            }
        }

        pub fn writeStartupCredentialFailure(
            app: *App,
            provider: model_provider.ProviderId,
            load_failure: ?credentials.LoadFailure,
        ) !void {
            const auth_view = app.auth.view();
            const load_error: anyerror = if (load_failure) |failure|
                failure.err
            else if (auth_view.stored_key_status == .unavailable or auth_view.fx_login_status == .unavailable)
                error.CredentialStorageUnavailable
            else
                return;
            if (auth_view.active_source != null) return;
            const body = try auth_runtime.preparationFailureText(app.alloc, provider, load_error);
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .warning,
                .body = body,
            }, true);
        }

        pub fn startupCredentialPending(app: *const App) bool {
            if (comptime !@hasDecl(@TypeOf(app.auth), "startupCredentialPending")) return false;
            return app.auth.startupCredentialPending();
        }

        pub fn collectDeferredStartupInventory(app: *App) void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeDeferredStartupSourceInventory")) return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            if (!app.auth.takeDeferredStartupSourceInventory()) return;
            app.auth.refreshSourceInventory(app.alloc) catch |err| {
                debug_trace.logf("auth", "startup source inventory refresh failed err={s}", .{@errorName(err)});
            };
            app.shell.render_requests.request(.footer);
        }

        pub fn collectStartupCredentialFacts(app: *App) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeStartupCredentialLoad")) return;
            var outcome = app.auth.takeStartupCredentialLoad() orelse return;
            defer outcome.deinit();
            const resolution = switch (outcome) {
                .failed => |err| return err,
                .resolved => |*resolution| resolution,
            };

            var adopted = false;
            if (resolution.credential) |*credential| {
                if (app.auth.credentialSource()) |selected| {
                    debug_trace.logf("auth", "startup credential dropped source={t} reason=selected_during_load selected={t}", .{ credential.source, selected });
                } else {
                    var owned = try credential.clone(app.alloc);
                    defer owned.deinit(app.alloc);
                    adopted = app.auth.adoptCredential(app.alloc, &owned);
                }
            }
            app.auth.recordStartupStatus(
                resolution.stored_key_status,
                resolution.fx_login_status,
                resolution.failure,
                app.auth.view().onboarding_skipped,
            );
            app.auth.refreshSourceInventory(app.alloc) catch |err| {
                debug_trace.logf("auth", "startup source inventory refresh failed err={s}", .{@errorName(err)});
            };
            const auth_view = app.auth.view();
            if (auth_view.active_source == null and !auth_view.onboarding_skipped and !app.auth.pickerView().active) {
                app.auth.openOnboardingPicker(app.alloc);
            }
            const provider = if (comptime provider_runtime.supported(App)) provider_runtime.provider(app) else .gateway;
            try writeStartupCredentialFailure(app, provider, resolution.failure);

            if (adopted) {
                applyCredentialChange(app, true);
            } else if (comptime @hasDecl(App, "startModelCacheWarmup")) {
                app.startModelCacheWarmup();
            }
            if (adopted and !app.shell.render_requests.hasReason(.first_frame)) {
                startPromptCredentialPrewarm(app);
            }
            debug_trace.logf("auth", "startup credential settled adopted={} source={?t}", .{ adopted, auth_view.active_source });
            app.shell.render_requests.request(.footer);
        }

        pub fn collectSourceInventoryFacts(app: *App, agent: *AppAgent) !void {
            const result = app.auth.takeSourceInventoryRefresh() orelse return;
            switch (result) {
                .ready => |action| {
                    if (action.destination != .auth_picker and try reject_provider_picker_if_busy(app, agent)) {
                        debug_trace.logf("auth", "provider picker publication dropped destination={t} reason=work_in_progress", .{action.destination});
                        if (comptime @hasField(App, "input_runtime")) {
                            if (app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) != null) {
                                app.input_runtime.picker.dismissInlinePicker(.provider);
                            }
                        }
                        return;
                    }
                    var unavailable = app.auth.pickerView().unavailable_sources.iterator();
                    while (unavailable.next()) |source| {
                        const body = try app.alloc.print(
                            "{s} is unavailable. Check the saved credential or choose another option.",
                            .{credentials.sourceLabel(source)},
                        );
                        defer app.alloc.free(body);
                        try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
                    }
                    switch (action.destination) {
                        .auth_picker => app.auth.openPickerForProvider(app.alloc, action.provider),
                        .provider_picker_login, .provider_picker_command => {},
                    }
                    app.shell.render_requests.request(.footer);
                },
                .failed => |action| {
                    if (comptime @hasField(App, "input_runtime")) {
                        if (action.destination != .auth_picker and
                            app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) != null)
                        {
                            app.input_runtime.picker.dismissInlinePicker(.provider);
                        }
                    }
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "Authentication sources could not be checked. The picker was not opened with stale data.",
                    });
                },
            }
        }

        fn applyLogoutResult(app: *App, result: login_flow.LogoutResult) !void {
            if (app.auth.credentialSource() == .fx_login) forgetCredentialSource(app);
            applyCredentialChange(app, try app.auth.reconcileAfterFxLoginLogout(app.alloc));
            try writeAuthNotice(app, if (result.local_durability_failed)
                .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Could not confirm durable fx logout. The active source was recalculated.",
                }
            else if (result.session_deleted)
                .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "Signed out of fx.",
                }
            else
                .{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "No fx login session found.",
                });
            if (result.remote_revocation_failed) {
                try writeAuthNotice(app, .{
                    .topic = "auth",
                    .tone = .warning,
                    .body = login_flow.remote_revocation_warning,
                });
            }
        }

        pub fn applyPickerChoice(app: *App, agent: *AppAgent, choice: auth_runtime.Choice) !void {
            if (try rejectPendingPreparation(app)) return;
            if (comptime !oauthAuthEnabled(App)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Browser authentication is supplied by the embedding SDK.",
                }, true);
                return;
            }
            switch (choice) {
                .provider => |provider| try switchProvider(app, agent, provider, true, .manual),
                .source => |source| _ = try applySourceChoice(app, agent, source),
                .action => |action| switch (action) {
                    .connections => unreachable,
                    .login => try beginSignIn(app, agent, true),
                    .chatgpt_login => try beginChatGptSignIn(app, agent),
                    .grok_login => try beginGrokSignIn(app, agent),
                    .google_login => try beginGoogleSignIn(app, agent),
                    .gemini_api_key => {
                        if (comptime !runtime_profile.allows(App, .native_auth)) {
                            try app.writeDomainNotice(.{
                                .topic = "auth",
                                .tone = .warning,
                                .body = "API key setup is unavailable in this WASM session.",
                            }, true);
                            return;
                        }
                        prepareApiKeyInputBoundary(app);
                        app.auth.openGoogleApiKeyPickerFromRoot(app.alloc);
                    },
                    .setup => {
                        if (comptime !runtime_profile.allows(App, .native_auth)) {
                            try app.writeDomainNotice(.{
                                .topic = "auth",
                                .tone = .warning,
                                .body = "API key setup is unavailable in this WASM session.",
                            }, true);
                            return;
                        }
                        prepareApiKeyInputBoundary(app);
                        app.auth.openApiKeyPickerFromRoot(app.alloc);
                    },
                    .change_team => try beginTeamPicker(app),
                    .switch_credential => app.auth.openSwitchCredentialPicker(app.alloc),
                    .switch_provider => app.auth.openProviderPicker(app.alloc, provider_runtime.providerOf(app, agent)),
                    .automatic => try applyAutomaticCredential(app, agent),
                },
                .team => |index| _ = try chooseTeam(app, agent, index),
            }
        }

        pub fn routeAuthPickerByte(app: *App, agent: *AppAgent, byte: u8) !bool {
            if (app.auth.signInEntryActive()) {
                if (byte == '\t') {
                    _ = app.auth.toggleSignInCodeEntry();
                } else if (app.auth.signInCodeEntryActive()) {
                    switch (byte) {
                        3, 4 => cancelAndPopPickerStage(app, agent),
                        '\r' => {
                            _ = app.auth.submitSignInCode(app.alloc) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.InvalidGoogleCallbackUrl => {
                                    try writeAuthNotice(app, .{
                                        .topic = "auth",
                                        .tone = .warning,
                                        .body = "Paste the full callback URL from your browser (http://127.0.0.1:.../oauth2callback?...).",
                                    });
                                    app.shell.render_requests.request(.footer);
                                    return true;
                                },
                                error.GoogleOAuthStateMismatch => {
                                    try writeAuthNotice(app, .{
                                        .topic = "auth",
                                        .tone = .warning,
                                        .body = "That callback URL is for a different sign-in attempt. Paste the current callback URL or finish in the browser.",
                                    });
                                    app.shell.render_requests.request(.footer);
                                    return true;
                                },
                                else => {
                                    try writeAuthNotice(app, .{
                                        .topic = "auth",
                                        .tone = .warning,
                                        .body = "That sign-in code could not be used. Try pasting it again.",
                                    });
                                    app.shell.render_requests.request(.footer);
                                    return true;
                                },
                            };
                        },
                        8, 127 => _ = app.auth.deleteSignInCodeByte(),
                        else => _ = try app.auth.appendSignInCodeByte(app.alloc, byte),
                    }
                } else {
                    switch (byte) {
                        3, 4 => cancelAndPopPickerStage(app, agent),
                        '\r' => try openSignInBrowser(app),
                        else => {},
                    }
                }
                app.shell.render_requests.request(.footer);
                return true;
            }
            if (app.auth.teamPickerActive()) {
                const consumed = switch (byte) {
                    8, 127 => app.auth.deleteTeamQueryByte(),
                    else => try app.auth.appendTeamQueryByte(app.alloc, byte),
                };
                if (consumed) {
                    app.shell.render_requests.request(.footer);
                    return true;
                }
            }
            if (!app.auth.apiKeyEntryActive()) return false;
            switch (byte) {
                3, 4 => cancelAndPopPickerStage(app, agent),
                '\r' => try submitApiKeyEntry(app),
                8, 127 => _ = app.auth.deleteApiKeyByte(),
                else => _ = try app.auth.appendApiKeyByte(app.alloc, byte),
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn routeAuthPickerEscapeAction(app: *App, action: anytype) bool {
            if (!app.auth.signInEntryActive() and !app.auth.apiKeyEntryActive()) return false;
            return switch (action) {
                .escape, .remapped_byte, .paste_start, .paste_end => false,
                else => true,
            };
        }

        pub fn openCodeEntryForPaste(app: *App) void {
            if (!app.auth.signInEntryActive() or app.auth.signInCodeEntryActive()) return;
            if (app.auth.toggleSignInCodeEntry()) app.shell.render_requests.request(.footer);
        }

        fn cancelAndPopPickerStage(app: *App, agent: *AppAgent) void {
            cancelPromptRetryAfterAuth(app, agent);
            _ = app.auth.popPickerStage(app.alloc);
        }

        pub fn collectSignInFacts(app: *App, agent: *AppAgent) !void {
            if (comptime !oauthAuthEnabled(App)) return;
            const sign_in_source: credentials.Source = if (comptime @hasDecl(@TypeOf(app.auth), "pickerView"))
                app.auth.pickerView().sign_in_source
            else
                .fx_login;
            app.auth.pulseSignIn(app.alloc);
            try openPreparedSignInBrowser(app);
            switch (app.auth.pollSignInTransition(app.alloc)) {
                .none => {},
                .cancelled => {
                    cancelPromptRetryAfterAuth(app, agent);
                    if (takeTeamSignIn(app)) |taken| {
                        var request = taken;
                        defer request.deinit(app.alloc);
                        sign_in_trace.record(.team_sso, false, "outcome=cancelled", .{});
                    }
                    if (app.auth.signInEntryActive()) {
                        _ = app.auth.popPickerStage(app.alloc);
                        if (sign_in_source == .google_subscription) {
                            try writeAuthNotice(app, .{
                                .topic = "auth",
                                .tone = .neutral,
                                .body = "Sign-in was canceled.",
                            });
                        }
                    }
                    app.shell.render_requests.request(.footer);
                },
                .failed => |err| {
                    cancelPromptRetryAfterAuth(app, agent);
                    debug_trace.logf("auth", "login failed source={t} err={s}", .{ sign_in_source, @errorName(err) });
                    if (takeTeamSignIn(app)) |taken| {
                        var request = taken;
                        defer request.deinit(app.alloc);
                        sign_in_trace.record(.team_sso, true, "outcome=failed err={s}", .{@errorName(err)});
                    }
                    _ = app.auth.popPickerStage(app.alloc);
                    if (requestWaitsForSignIn(app, agent)) if (expiredWhileWaitingNotice(sign_in_source, err)) |body| {
                        debug_trace.logf("auth", "sign-in code expired; the waiting request tries its saved login source={t}", .{sign_in_source});
                        try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
                        if (comptime @hasDecl(@TypeOf(agent.worker), "requestRecoverySignInClosed")) {
                            agent.worker.requestRecoverySignInClosed();
                        }
                        return;
                    };
                    try writeLoginError(app, sign_in_source, err);
                },
                .succeeded => |completed| {
                    var owned = completed;
                    defer owned.deinit(app.alloc);
                    switch (owned) {
                        .vercel => |*selection| {
                            if (takeTeamSignIn(app)) |taken| {
                                var request = taken;
                                defer request.deinit(app.alloc);
                                try finishTeamSignIn(app, agent, &request, selection);
                                return;
                            }
                            if (selection.teams.items.len == 0) {
                                _ = app.auth.popPickerStage(app.alloc);
                                try writeAuthNotice(app, .{
                                    .topic = "auth",
                                    .tone = .@"error",
                                    .body = "Signed in to Vercel, but no Vercel teams could be loaded. The current credential is unchanged.",
                                });
                                cancelPromptRetryAfterAuth(app, agent);
                                return;
                            }
                            try app.auth.refreshSourceInventory(app.alloc);
                            app.auth.openTeamPicker(app.alloc, selection);
                            try writeAuthNotice(app, .{
                                .topic = "auth",
                                .tone = .neutral,
                                .body = "Signed in to Vercel. Choose a team to finish setup.",
                            });
                        },
                        .chatgpt => {
                            try finishSubscriptionSignIn(app, agent, .codex);
                            return;
                        },
                        .grok => {
                            try finishSubscriptionSignIn(app, agent, .grok);
                            return;
                        },
                        .google => |account| {
                            var safe_email = try text_utils.encodeTerminalSafe(app.alloc, account.email, 256);
                            defer safe_email.deinit(app.alloc);
                            try finishGoogleSignIn(app, agent, safe_email.bytes);
                            return;
                        },
                    }
                },
            }
        }

        fn takeTeamSignIn(app: *App) ?auth_runtime.TeamSignInRequest {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeTeamSignIn")) return null;
            return app.auth.takeTeamSignIn();
        }

        fn finishGoogleSignIn(
            app: *App,
            agent: *AppAgent,
            safe_email: []const u8,
        ) !void {
            try app.auth.refreshSourceInventory(app.alloc);
            const connected_body = if (safe_email.len > 0)
                try app.alloc.print("Google AI Ultra plan connected ({s}).", .{safe_email})
            else
                try app.alloc.dupe(u8, "Google AI Ultra plan connected.");
            defer app.alloc.free(connected_body);

            switch (auth_transition.signInCompletion(
                .google,
                (comptime provider_runtime.supported(App)) and !renewsWaitingRequest(app, agent, .google),
            )) {
                .vercel => unreachable,
                .switch_provider => |target| {
                    app.auth.closePicker(app.alloc);
                    clearStickyGeminiApiKeyPreference(app);
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = connected_body,
                        .detail = "Requests follow the Gemini API Unpaid Services Terms: https://ai.google.dev/gemini-api/terms#unpaid-services",
                    });
                    try switchProvider(app, agent, target, false, .post_oauth);
                },
                .activate_source => |source| {
                    if (!try selectCredentialSource(app, source)) {
                        cancelPromptRetryAfterAuth(app, agent);
                        _ = app.auth.popPickerStage(app.alloc);
                        try writeAuthNotice(app, .{
                            .topic = "auth",
                            .tone = .@"error",
                            .body = "Signed in, but the Google AI Ultra plan credential could not be loaded.",
                        });
                        return;
                    }
                    clearStickyGeminiApiKeyPreference(app);
                    app.auth.closePicker(app.alloc);
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = connected_body,
                    });
                    try resumePromptAfterAuth(app, agent);
                },
            }
        }

        fn clearStickyGeminiApiKeyPreference(app: *App) void {
            if (comptime !@hasField(App, "workspace_root")) return;
            var settings = config_runtime.loadMergedSettings(app.alloc, app.workspace_root) catch return;
            defer settings.deinit(app.alloc);
            if (settings.credential_source == .gemini_api_key or settings.credential_source == .google_subscription) {
                forgetCredentialSource(app);
            }
        }

        fn finishSubscriptionSignIn(
            app: *App,
            agent: *AppAgent,
            provider: model_provider.ProviderId,
        ) !void {
            try app.auth.refreshSourceInventory(app.alloc);
            switch (auth_transition.signInCompletion(
                provider,
                (comptime provider_runtime.supported(App)) and !renewsWaitingRequest(app, agent, provider),
            )) {
                .vercel => unreachable,
                .switch_provider => |target| {
                    app.auth.closePicker(app.alloc);
                    try switchProvider(app, agent, target, false, .post_oauth);
                },
                .activate_source => |source| {
                    if (!try selectCredentialSource(app, source)) {
                        cancelPromptRetryAfterAuth(app, agent);
                        _ = app.auth.popPickerStage(app.alloc);
                        try writeAuthNotice(app, .{
                            .topic = "auth",
                            .tone = .@"error",
                            .body = if (provider == .codex)
                                "Signed in, but the Codex subscription credential could not be loaded."
                            else
                                "Signed in, but the Grok subscription credential could not be loaded.",
                        });
                        return;
                    }
                    app.auth.closePicker(app.alloc);
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = if (provider == .codex)
                            "Signed in with Codex."
                        else
                            "Signed in with Grok.",
                    });
                    try resumePromptAfterAuth(app, agent);
                },
            }
        }

        fn prepareApiKeyInputBoundary(app: *App) void {
            if (comptime @hasDecl(App, "prepareApiKeyInputBoundary")) {
                app.prepareApiKeyInputBoundary();
            }
        }

        fn submitApiKeyEntry(app: *App) !void {
            if (app.auth.pickerView().api_key_mask_count == 0) return;
            switch (app.auth.beginApiKeySave(app.alloc)) {
                .started => app.shell.render_requests.request(.footer),
                .empty => {},
                .busy => try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Still saving the previous API key. Nothing was stored for this one; try again in a moment.",
                }, true),
            }
        }

        pub fn collectApiKeySaveFacts(app: *App, agent: *AppAgent) !void {
            defer provider_picker_runtime.Runtime(App).closeKeyColumn(app);
            const result = app.auth.takeApiKeySaveResult(app.alloc) orelse return;
            try applyApiKeySaveResult(app, agent, result);
        }

        fn applyApiKeySaveResult(app: *App, agent: *AppAgent, result: auth_runtime.ApiKeySaveResult) !void {
            switch (result) {
                .empty => return,
                .saved => |changed| {
                    applyCredentialChange(app, changed);
                    rememberCredentialSource(app, .stored_key);
                    const body = try app.alloc.print(
                        "Saved the API key to {s} and made it active.",
                        .{credentials.stored_key_backend_label},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = body,
                    }, true);
                    if (comptime provider_runtime.supported(App) and provider_picker_runtime.supported(App)) {
                        if (app.input_runtime.picker.provider_picker_stage == .api_key and
                            provider_runtime.providerOf(app, agent) != .gateway)
                        {
                            try switchProvider(app, agent, .gateway, false, .manual);
                        }
                    }
                },
                .gateway_refused => try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "The AI Gateway refused that API key. Nothing was stored.",
                }, true),
                .gateway_unavailable => try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not verify that API key with AI Gateway. Nothing was stored.",
                }, true),
                .store_failed => {
                    const body = try app.alloc.print(
                        "Could not save the API key to {s}. Nothing was stored.",
                        .{credentials.stored_key_backend_label},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = body,
                    }, true);
                },
                .reload_failed => {
                    const body = try app.alloc.print(
                        "Saved the API key to {s}, but could not make it active.",
                        .{credentials.stored_key_backend_label},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .warning,
                        .body = body,
                    }, true);
                },
                .gemini_saved => |changed| {
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .neutral,
                        .body = "Gemini API key saved.",
                    }, true);
                    rememberCredentialSource(app, .gemini_api_key);
                    if (comptime provider_runtime.supported(App)) {
                        if (provider_runtime.providerOf(app, agent) != .google) {
                            try switchProviderWithPreferredSource(app, agent, .google, false, .manual, .gemini_api_key);
                        } else {
                            applyCredentialChange(app, changed);
                        }
                    } else {
                        applyCredentialChange(app, changed);
                    }
                },
                .gemini_store_failed => {
                    const body = try app.alloc.print(
                        "Could not save the Gemini API key to {s}. Nothing was stored.",
                        .{gemini_api_key.backendLabel()},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = body,
                    }, true);
                },
                .gemini_reload_failed => {
                    const body = try app.alloc.print(
                        "Saved the Gemini API key to {s}, but could not make it active.",
                        .{gemini_api_key.backendLabel()},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .warning,
                        .body = body,
                    }, true);
                },
            }
        }

        fn applyAutomaticCredential(app: *App, agent: *AppAgent) !void {
            forgetCredentialSource(app);
            app.auth.closePicker(app.alloc);
            applyCredentialChange(app, try app.auth.reselectByPrecedence(app.alloc));
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .neutral,
                .body = "Using automatic credential precedence again.",
            }, true);
            try resumePromptAfterAuth(app, agent);
        }

        fn forgetCredentialSource(app: *App) void {
            var attempt = config_runtime.attemptUserPreferences(
                app.alloc,
                .{ .clear_credential_source = true },
            );
            defer attempt.deinit(app.alloc);
            switch (attempt) {
                .outcome => debug_trace.logf("auth", "credential choice cleared", .{}),
                .failure => |failure| debug_trace.logf(
                    "auth",
                    "credential choice not cleared err={s}",
                    .{@errorName(failure.err)},
                ),
            }
        }

        pub fn applySourceChoice(app: *App, agent: *AppAgent, source: credentials.Source) !bool {
            if (try rejectPendingPreparation(app)) return false;
            const body = try app.alloc.print(
                "Switched credential to {s}.",
                .{credentials.sourceLabel(source)},
            );
            defer app.alloc.free(body);

            if (!try selectCredentialSource(app, source)) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "That credential is no longer available. The current source is unchanged.",
                }, true);
                return false;
            }

            rememberCredentialSource(app, source);
            if (source == .google_subscription) clearStickyGeminiApiKeyPreference(app);
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .neutral,
                .body = body,
            }, true);
            try resumePromptAfterAuth(app, agent);
            return true;
        }

        fn rememberCredentialSource(app: *App, source: credentials.Source) void {
            if (source == .chatgpt_subscription or source == .grok_subscription or source == .google_subscription) return;
            if (comptime @hasDecl(App, "persistCredentialSourcePreference")) {
                app.persistCredentialSourcePreference(source);
                return;
            }

            var attempt = config_runtime.attemptUserPreferences(
                app.alloc,
                .{ .credential_source = source },
            );
            defer attempt.deinit(app.alloc);
            switch (attempt) {
                .outcome => debug_trace.logf("auth", "credential choice persisted source={t}", .{source}),
                .failure => |failure| debug_trace.logf(
                    "auth",
                    "credential choice not persisted source={t} err={s}",
                    .{ source, @errorName(failure.err) },
                ),
            }
        }

        fn beginChatGptSignIn(app: *App, agent: *AppAgent) !void {
            if (comptime provider_runtime.supported(App)) {
                if (!renewsWaitingRequest(app, agent, .codex)) {
                    const decision = decideProviderSwitch(.{
                        .current = provider_runtime.providerOf(app, agent),
                        .target = .codex,
                        .target_credential_ready = false,
                        .intent = .post_oauth,
                        .stream_active = agent.stream.active,
                        .queued_prompts = agent.worker.queuedPromptCount(),
                    });
                    if (decision == .busy) {
                        try app.writeDomainNotice(.{
                            .topic = "auth",
                            .tone = .warning,
                            .body = "Codex sign-in is unavailable until active and queued work finishes.",
                        }, true);
                        return;
                    }
                }
            }
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openChatGptSignInPickerFromRoot(app.alloc);
            if (started catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "ChatGPT login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .chatgpt_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        fn beginGrokSignIn(app: *App, agent: *AppAgent) !void {
            if (comptime provider_runtime.supported(App)) {
                if (!renewsWaitingRequest(app, agent, .grok)) {
                    const decision = decideProviderSwitch(.{
                        .current = provider_runtime.providerOf(app, agent),
                        .target = .grok,
                        .target_credential_ready = false,
                        .intent = .post_oauth,
                        .stream_active = agent.stream.active,
                        .queued_prompts = agent.worker.queuedPromptCount(),
                    });
                    if (decision == .busy) {
                        try app.writeDomainNotice(.{
                            .topic = "auth",
                            .tone = .warning,
                            .body = "Grok sign-in is unavailable until active and queued work finishes.",
                        }, true);
                        return;
                    }
                }
            }
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openGrokSignInPickerFromRoot(app.alloc);
            if (started catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "Grok login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .grok_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        fn beginCodexSignInForProviderSwitch(app: *App) !void {
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openChatGptSignInPickerForProviderSwitch(app.alloc);
            if (started catch |err| {
                debug_trace.logf("auth", "Codex login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .chatgpt_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        fn beginGrokSignInForProviderSwitch(app: *App) !void {
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openGrokSignInPickerForProviderSwitch(app.alloc);
            if (started catch |err| {
                debug_trace.logf("auth", "Grok login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .grok_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        fn beginGoogleSignIn(app: *App, agent: *AppAgent) !void {
            if (comptime provider_runtime.supported(App)) {
                if (!renewsWaitingRequest(app, agent, .google)) {
                    const decision = decideProviderSwitch(.{
                        .current = provider_runtime.providerOf(app, agent),
                        .target = .google,
                        .target_credential_ready = false,
                        .intent = .post_oauth,
                        .stream_active = agent.stream.active,
                        .queued_prompts = agent.worker.queuedPromptCount(),
                    });
                    if (decision == .busy) {
                        try app.writeDomainNotice(.{
                            .topic = "auth",
                            .tone = .warning,
                            .body = "Google sign-in is unavailable until active and queued work finishes.",
                        }, true);
                        return;
                    }
                }
            }
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openGoogleSignInPickerFromRoot(app.alloc);
            if (started catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "Google login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .google_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        pub fn beginGoogleSignInForProviderPicker(app: *App, agent: *AppAgent) !void {
            if (comptime provider_runtime.supported(App)) {
                if (!renewsWaitingRequest(app, agent, .google)) {
                    const decision = decideProviderSwitch(.{
                        .current = provider_runtime.providerOf(app, agent),
                        .target = .google,
                        .target_credential_ready = false,
                        .intent = .post_oauth,
                        .stream_active = agent.stream.active,
                        .queued_prompts = agent.worker.queuedPromptCount(),
                    });
                    if (decision == .busy) {
                        try app.writeDomainNotice(.{
                            .topic = "auth",
                            .tone = .warning,
                            .body = "Google sign-in is unavailable until active and queued work finishes.",
                        }, true);
                        return;
                    }
                }
            }
            try app.flushBeforeBlockingExternalWork();
            const started = app.auth.openGoogleSignInPickerForProviderSwitch(app.alloc);
            if (started catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "Google login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .google_subscription, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        fn switchProvider(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            allow_login: bool,
            intent: ProviderSwitchIntent,
        ) !void {
            try startProviderSwitch(app, agent, target, allow_login, intent, null, null);
        }

        fn switchProviderWithPreferredSource(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            allow_login: bool,
            intent: ProviderSwitchIntent,
            preferred_source: credentials.Source,
        ) !void {
            try startProviderSwitch(app, agent, target, allow_login, intent, null, preferred_source);
        }

        fn startProviderSwitch(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            allow_login: bool,
            intent: ProviderSwitchIntent,
            fallback: ?model_provider.ProviderId,
            explicit_preferred_source: ?credentials.Source,
        ) !void {
            if (comptime !provider_runtime.supported(App) or
                !@hasDecl(App, "providerCatalog") or
                !@hasDecl(@TypeOf(app.auth), "beginProviderPreparation") or host_target.is_wasm)
            {
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .warning,
                    .body = "Provider switching is unavailable in this host.",
                }, true);
                return;
            }
            if (try rejectPendingPreparation(app)) return;
            switch (decideProviderSwitch(.{
                .current = provider_runtime.providerOf(app, agent),
                .target = target,
                .target_credential_ready = model_provider.authorizesCredential(target, app.auth.credentialSource()),
                .intent = intent,
                .stream_active = agent.stream.active or pendingPromptBlocksPreparation(app, agent),
                .queued_prompts = agent.worker.queuedPromptCount(),
            })) {
                .prepare => {},
                .no_change => {
                    const label = if (target == .configured) target.label() else provider_catalog.label(target);
                    const body = try app.alloc.print("Already using {s}.", .{label});
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "provider",
                        .tone = .neutral,
                        .body = body,
                    }, true);
                    return;
                },
                .busy => {
                    try app.writeDomainNotice(.{
                        .topic = "provider",
                        .tone = .warning,
                        .body = providerFailureMessage(intent, provider_busy_message, "Subscription sign-in completed, but provider activation is unavailable until active and queued work finishes. The current provider is unchanged."),
                    }, true);
                    return;
                },
            }
            var settings = config_runtime.loadMergedSettings(app.alloc, app.workspace_root) catch |err| {
                debug_trace.logf("provider", "settings load failed err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = "Could not load the saved provider selection. The current provider is unchanged.",
                }, true);
                return;
            };
            defer settings.deinit(app.alloc);
            if (comptime @hasField(App, "provider_selection")) {
                if (target == .configured) {
                    try switchToConfiguredProvider(app, agent, target, &settings);
                    return;
                }
            }
            const catalog_provider = app.providerCatalog(target) orelse {
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = "The target provider catalog is unavailable. The current provider is unchanged.",
                }, true);
                return;
            };
            try beginPreparation(app, .{
                .intent = .{ .provider = .{ .target = target, .allow_login = allow_login, .origin = intent, .fallback = fallback } },
                .catalog_provider = catalog_provider,
                .models_path = app.model_cache.models_path,
                .preferred_source = if (explicit_preferred_source) |source|
                    source
                else if (target == .google and intent == .post_oauth)
                    .google_subscription
                else if ((target == .gateway or target == .google) and model_provider.authorizesCredential(target, settings.credential_source))
                    settings.credential_source
                else
                    null,
                .primary_model = if (intent == .post_oauth and provider_runtime.providerOf(app, agent).eql(target)) provider_runtime.modelOf(app, agent) else null,
                .preferred_model = if (intent == .post_oauth) settings.models.get(target) else io_mod.getenv("FX_MODEL") orelse settings.models.get(target),
            });
        }

        fn persistAndAnnounceSwitch(app: *App, agent: *AppAgent, target: model_provider.ProviderId, body: []const u8) !void {
            if (comptime @hasDecl(App, "persistRuntimePreferences")) {
                var persistence = app.persistRuntimePreferences(agent, .{
                    .provider = target,
                    .model = provider_runtime.modelOf(app, agent),
                });
                defer persistence.deinit(app.alloc);
                if (persistence.settings_error != null or persistence.session_error != null) {
                    debug_trace.logf(
                        "provider",
                        "runtime switch persistence failed settings={s} session={s}",
                        .{
                            if (persistence.settings_error) |err| @errorName(err) else "none",
                            if (persistence.session_error) |err| @errorName(err) else "none",
                        },
                    );
                    try app.writeDomainNotice(.{
                        .topic = "provider",
                        .tone = .warning,
                        .body = "Provider switched for this run, but the selection could not be saved.",
                    }, true);
                } else {
                    try app.writeDomainNotice(.{
                        .topic = "provider",
                        .tone = .neutral,
                        .body = body,
                    }, true);
                }
            } else {
                var persistence = config_runtime.attemptUserPreferences(app.alloc, .{
                    .provider = target,
                    .model_preference = .{
                        .provider = target,
                        .model = provider_runtime.modelOf(app, agent),
                    },
                });
                defer persistence.deinit(app.alloc);
                switch (persistence) {
                    .outcome => try app.writeDomainNotice(.{ .topic = "provider", .tone = .neutral, .body = body }, true),
                    .failure => |failure| {
                        debug_trace.logf("provider", "runtime switch persistence failed err={s}", .{@errorName(failure.err)});
                        try app.writeDomainNotice(.{
                            .topic = "provider",
                            .tone = .warning,
                            .body = "Provider switched for this run, but the selection could not be saved.",
                        }, true);
                    },
                }
            }
        }

        fn switchToConfiguredProvider(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            settings: *config_runtime.Settings,
        ) !void {
            const definition = app.provider_selection.definitions.get(target.label()) orelse {
                const body = try app.alloc.print(
                    "Configured provider {s} is no longer defined. The current provider is unchanged.",
                    .{target.label()},
                );
                defer app.alloc.free(body);
                try app.writeDomainNotice(.{ .topic = "provider", .tone = .@"error", .body = body }, true);
                return;
            };
            const model = settings.models.get(target) orelse configured_provider.firstDeclaredModel(definition) orelse {
                const body = try app.alloc.print(
                    "{s} declares no models; save one under \"models\" in {s}, or add models to the connection.",
                    .{ definition.id, profile_paths.displayText("~/.fx/settings.json") },
                );
                defer app.alloc.free(body);
                try app.writeDomainNotice(.{ .topic = "provider", .tone = .warning, .body = body }, true);
                return;
            };

            const previous = provider_runtime.providerOf(app, agent);
            const selection = selectProviderCredential(app, target) catch |err| {
                if (err == error.OutOfMemory) return err;
                debug_trace.logf("auth", "configured switch credential load failed err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Could not load authentication settings. The current provider is unchanged.",
                }, true);
                return;
            };
            switch (selection) {
                .selected, .unchanged => {},
                .missing => {
                    const body = try app.alloc.print(
                        "Configured provider authentication is unavailable. Check the connection's auth in {s}. The current provider is unchanged.",
                        .{profile_paths.displayText("~/.fx/settings.json")},
                    );
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = body }, true);
                    return;
                },
                .failed => |failure| {
                    debug_trace.logf("auth", "configured switch credential unavailable source={t} err={s}", .{ failure.source, @errorName(failure.err) });
                    const reason = if (config_runtime.switchConnectionNotice(failure.err)) |notice|
                        try app.alloc.print("{s}: {s}", .{ target.label(), notice })
                    else
                        try credentialFailureText(app.alloc, failure);
                    defer app.alloc.free(reason);
                    const body = try app.alloc.print("{s} The current provider is unchanged.", .{reason});
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "auth", .tone = .@"error", .body = body }, true);
                    return;
                },
            }

            if (!previous.same_authority(target)) app.auth.cancelPromptCredentialRefresh();
            try adoptProviderSwitch(app, agent, target, model);
            app.model_cache.resetForProviderChange();

            const body = try app.alloc.print(
                "Switched to {f} with {f}.",
                .{ text_utils.terminalSafe(target.label()), text_utils.terminalSafe(provider_runtime.modelOf(app, agent)) },
            );
            defer app.alloc.free(body);
            try persistAndAnnounceSwitch(app, agent, target, body);
            try resumePromptAfterPreparation(app, agent);
        }

        fn resumePromptAfterPreparation(app: *App, agent: *AppAgent) !void {
            if (comptime agents.hasAgentField(App, "submission")) {
                if (agent.submission.pending) |pending| {
                    if (pending.phase == .awaiting_auth) requestPromptRetryAfterAuth(app, agent);
                }
            }
            try resumePromptAfterAuth(app, agent);
        }

        fn credentialFailureText(alloc: std.mem.Allocator, failure: credentials.LoadFailure) ![]u8 {
            const classified = auth_runtime.classifyCredentialFailure(failure.source, failure.err);
            if (classified.source == .google_subscription and classified.damaged_google_session) {
                return alloc.dupe(u8, credentials.google_session_damaged_message);
            }
            const message = if (failure.err == error.ConfiguredProviderChanged or failure.err == error.ConfiguredProviderRemoved)
                auth_runtime.preparationFailureNotice(failure.err).?
            else if (auth_runtime.preparationError(classified)) |err|
                auth_runtime.preparationFailureNotice(err).?
            else
                "Authentication is unavailable. Run /provider to repair this source.";
            return alloc.print("{s}: {s}", .{ credentials.sourceLabel(failure.source), message });
        }

        fn pendingPromptBlocksPreparation(_: *const App, agent: *const AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            const pending = agent.submission.pending orelse return false;
            return pending.credential_admitted or pending.phase == .queued;
        }

        fn pendingPromptNeedsAdoption(_: *const App, agent: *const AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            const pending = agent.submission.pending orelse return false;
            return pending.phase == .awaiting_frame or pending.phase == .awaiting_adoption;
        }

        fn rejectPendingPreparation(app: *App) !bool {
            if (comptime !@hasDecl(@TypeOf(app.auth), "providerPreparationPending")) return false;
            if (!app.auth.providerPreparationPending()) return false;
            try app.writeDomainNotice(.{
                .topic = "provider",
                .tone = .neutral,
                .body = "Provider preparation is still in progress. ctrl+c cancels.",
            }, true);
            return true;
        }

        fn rejectFinishingSignInRefresh(app: *App) !bool {
            if (comptime !@hasDecl(@TypeOf(app.auth), "signInRefreshFinishing")) return false;
            if (!app.auth.signInRefreshFinishing()) return false;
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .neutral,
                .body = "A sign-in refresh is still finishing. Try again in a moment.",
            }, true);
            return true;
        }

        fn beginPreparation(app: *App, input: auth_runtime.ProviderPreparationInput) !void {
            app.auth.beginProviderPreparation(app.alloc, input) catch |err| {
                debug_trace.logf("provider", "preparation start failed err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = "Could not start provider preparation. The current provider is unchanged.",
                }, true);
                return;
            };
        }

        pub fn collectProviderPreparationFacts(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeProviderPreparation") or host_target.is_wasm) return;
            if (pendingPromptNeedsAdoption(app, agent)) return;
            if (app.auth.takeCancelledProviderPreparation()) {
                holdPromptAfterPreparationFailure(app, agent);
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .neutral,
                    .body = "Provider preparation cancelled. The current provider is unchanged.",
                }, true);
                return;
            }
            const task = app.auth.takeProviderPreparation() orelse return;
            defer task.deinit();
            const applied = switch (task.input.intent) {
                .provider => try finishProviderSwitch(app, agent, task),
                .team => try finishTeamPreparation(app, agent, task),
            };
            if (applied) {
                try resumePromptAfterPreparation(app, agent);
                return;
            }
            if (task.input.intent == .provider) {
                if (task.input.intent.provider.fallback) |target| {
                    try startProviderSwitch(app, agent, target, false, .manual, null, null);
                    if (app.auth.providerPreparationPending()) return;
                }
            }
            holdPromptAfterPreparationFailure(app, agent);
        }

        fn holdPromptAfterPreparationFailure(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            if (agent.submission.pending) |*pending| {
                if (pending.phase == .adopted) {
                    pending.phase = .awaiting_auth;
                    agent.submission.retry_after_auth = app.auth.signInEntryActive();
                    debug_trace.logf("provider", "pending prompt retained after preparation failure", .{});
                    sign_in_trace.recordPromptWaitsForSignIn(agent, pending.draft.turn_id);
                }
            }
        }

        fn adoptProviderSwitch(
            app: *App,
            agent: *AppAgent,
            target: model_provider.ProviderId,
            model: []const u8,
        ) !void {
            if (comptime provider_runtime.supported(App) and @hasField(App, "screen_owner")) {
                if (agent.role == .subagent) return provider_runtime.replaceSelectionFor(app, agent, target, model);
            }
            var owned = try app.alloc.dupe(u8, model);
            app.provider_selection.adoptOwned(target, &owned);
        }

        fn finishProviderSwitch(app: *App, agent: *AppAgent, task: *auth_runtime.ProviderPreparation) !bool {
            const request = task.input.intent.provider;
            const target = request.target;
            const intent = request.origin;
            if (task.failure) |err| {
                debug_trace.logf("provider", "preparation failed target={t} err={s}", .{ target, @errorName(err) });
                if (task.credential == null and !hostManagesAuth(app)) {
                    const body = try auth_runtime.preparationFailureText(app.alloc, target, err);
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = body,
                    }, true);
                } else {
                    const failure: model_catalog.Failure = .{ .category = if (err == error.OutOfMemory) .resource_exhausted else .runtime };
                    const body = try providerCatalogFailureText(app.alloc, target, intent == .post_oauth, failure, null);
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "provider", .tone = .@"error", .body = body }, true);
                }
                return false;
            }
            if (task.credential == null and !hostManagesAuth(app)) {
                if (request.allow_login) {
                    switch (target) {
                        .codex => try beginCodexSignInForProviderSwitch(app),
                        .grok => try beginGrokSignInForProviderSwitch(app),
                        .google => {
                            prepareApiKeyInputBoundary(app);
                            app.auth.openGoogleApiKeyPicker(app.alloc);
                        },
                        .gateway, .configured => {},
                    }
                }
                if (target == .gateway or !request.allow_login) {
                    try app.writeDomainNotice(.{
                        .topic = "provider",
                        .tone = .warning,
                        .body = if (intent == .post_oauth)
                            "Subscription sign-in completed, but its saved credential is unavailable. The current provider is unchanged."
                        else if (target == .codex)
                            "Run fx login codex, then try switching again."
                        else if (target == .grok)
                            "Run fx login grok, then try switching again."
                        else if (target == .google)
                            "Google authentication is unavailable."
                        else
                            credentials.missing_interactive_credential_message,
                    }, true);
                }
                return false;
            }
            const fetched = task.catalog orelse return false;
            task.catalog = null;
            var catalog = switch (fetched) {
                .catalog => |catalog| catalog,
                .failure => |failure| {
                    debug_trace.logf("provider", "catalog rejected provider={t} category={t} http_status={d}", .{ target, failure.category, if (failure.http_status) |code| @backingInt(code) else 0 });
                    const source: ?credentials.Source = if (hostManagesAuth(app)) .host_managed else if (task.credential) |credential| credential.source else null;
                    const body = try providerCatalogFailureText(app.alloc, target, intent == .post_oauth, failure, source);
                    defer app.alloc.free(body);
                    try app.writeDomainNotice(.{ .topic = "provider", .tone = .@"error", .body = body }, true);
                    return false;
                },
            };
            defer model_catalog.freeModelCatalog(app.alloc, &catalog);
            const selected_model = selectCatalogModel(catalog.items, task.input.primary_model, task.input.preferred_model) orelse {
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .@"error",
                    .body = providerFailureMessage(intent, "The target provider returned no supported models. The current provider is unchanged.", "Subscription sign-in completed, but its model catalog returned no supported models. The current provider is unchanged."),
                }, true);
                return false;
            };
            var credential = task.credential;
            task.credential = null;
            defer if (credential) |*value| value.deinit(app.alloc);
            const access: credentials.CatalogAccess = if (hostManagesAuth(app)) .host_managed else credentials.catalogAccessForCredentialAndAccount(credential.?.source, credential.?.token, credential.?.gatewayTeam(), credential.?.accountId());
            const owned_model = try app.alloc.dupe(u8, selected_model);
            defer app.alloc.free(owned_model);

            const turn_busy = agent.stream.active and !requestWaitsForSignIn(app, agent);
            if (auth_transition.provider_work_busy(turn_busy, agent.worker.queuedPromptCount())) {
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .warning,
                    .body = providerFailureMessage(
                        intent,
                        provider_busy_message,
                        "Subscription sign-in completed, but provider activation is unavailable until active and queued work finishes. The current provider is unchanged.",
                    ),
                }, true);
                return false;
            }

            app.model_cache.adoptOwnedCatalog(access, &catalog, task.input.catalog_provider.shows_display_names, task.input.catalog_provider.provider_id);
            try adoptProviderSwitch(app, agent, target, owned_model);
            if (credential) |*value| _ = app.auth.adoptCredential(app.alloc, value);

            const body = try app.alloc.print(
                "Switched to {s} with {f}.",
                .{ provider_catalog.label(target), text_utils.terminalSafe(provider_runtime.modelOf(app, agent)) },
            );
            defer app.alloc.free(body);
            try persistAndAnnounceSwitch(app, agent, target, body);
            app.shell.render_requests.request(.footer);
            return true;
        }

        pub const TeamColumn = enum {
            ready,
            needs_sign_in,
            unavailable,
            blocked,
        };

        pub fn beginTeamsForProviderPicker(app: *App) !?TeamColumn {
            const view = app.auth.pickerView();
            if (view.unavailable_sources.contains(.fx_login)) {
                const body = try auth_runtime.preparationFailureText(app.alloc, .gateway, error.CredentialStorageUnavailable);
                defer app.alloc.free(body);
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
                return .blocked;
            }
            if (comptime @hasDecl(@TypeOf(app.auth), "credentialFailure")) {
                if (app.auth.credentialFailure()) |failure| {
                    if (failure.source == .fx_login and failure.requiresSignIn()) {
                        return .needs_sign_in;
                    }
                }
            }
            if (!view.fx_login_session_available) return .needs_sign_in;
            if (comptime @import("builtin").single_threaded or !@hasDecl(@TypeOf(app.auth), "beginTeamList")) {
                return try finishTeamsForProviderPicker(app, login_flow.loadTeamSelection(app.alloc, app.auth.oauthTransport()));
            }
            try app.auth.beginTeamList(app.alloc, .provider_picker, teamCheckFor(app));
            return null;
        }

        pub fn finishTeamsForProviderPicker(app: *App, loaded: anyerror!login_flow.TeamSelection) !TeamColumn {
            var selection = loaded catch |err| {
                debug_trace.logf("auth", "provider picker team load failed err={s}", .{@errorName(err)});
                if (err == error.NoSession or auth_runtime.classifyCredentialFailure(.fx_login, err).requiresSignIn()) {
                    return .needs_sign_in;
                }
                if (err != error.NoTeams and err != error.TeamRequestFailed) {
                    if (err == error.OutOfMemory) return err;
                    const body = try auth_runtime.preparationFailureText(app.alloc, .gateway, err);
                    defer app.alloc.free(body);
                    try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = body });
                    return .blocked;
                }
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = if (err == error.NoTeams) .neutral else .@"error",
                    .body = switch (err) {
                        error.NoTeams => "No Vercel teams are available for this account.",
                        else => "Could not reach Vercel to list teams. The current team is unchanged.",
                    },
                }, true);
                return .unavailable;
            };
            defer selection.deinit(app.alloc);
            if (selection.teams.items.len == 0) {
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .neutral,
                    .body = "No Vercel teams are available for this account.",
                }, true);
                return .unavailable;
            }
            try writeNoUsableTeamNotice(app, selection.teams.items);
            app.auth.adoptTeamSelection(app.alloc, &selection);
            return .ready;
        }

        fn writeNoUsableTeamNotice(app: *App, teams: []const login_flow.Team) !void {
            const body = (try noUsableTeamText(app.alloc, teams)) orelse return;
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = body }, true);
        }

        fn teamCheckFor(app: *App) ?auth_runtime.GatewayTeamCheck {
            if (comptime !@hasDecl(App, "providerCatalog") or !@hasField(App, "model_cache")) return null;
            const provider = app.providerCatalog(.gateway) orelse return null;
            return .{ .catalog_provider = provider, .models_path = app.model_cache.models_path };
        }

        fn beginTeamPicker(app: *App) !void {
            if (!app.auth.pickerView().fx_login_session_available) return;
            if (comptime @import("builtin").single_threaded or !@hasDecl(@TypeOf(app.auth), "beginTeamList")) {
                return finishTeamPicker(app, login_flow.loadTeamSelection(app.alloc, app.auth.oauthTransport()));
            }
            try app.auth.beginTeamList(app.alloc, .change_team, teamCheckFor(app));
            app.shell.render_requests.request(.footer);
        }

        pub fn collectTeamListFacts(app: *App) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeTeamList")) return;
            try provider_picker_runtime.Runtime(App).collectProviderPickerTeams(app);
            const loaded = app.auth.takeTeamList(.change_team) orelse return;
            if (!app.auth.picker_active) {
                debug_trace.logf("auth", "team list dropped reason=picker_closed", .{});
                var dropped = loaded;
                if (dropped) |*selection| selection.deinit(app.alloc) else |_| {}
                if (provider_picker_runtime.Runtime(App).hasQuery(app)) app.shell.render_requests.request(.footer);
                return;
            }
            try finishTeamPicker(app, loaded);
        }

        fn finishTeamPicker(app: *App, loaded: anyerror!login_flow.TeamSelection) !void {
            var selection = loaded catch |err| {
                debug_trace.logf("auth", "team picker load failed err={s}", .{@errorName(err)});
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = switch (err) {
                        error.NoSession => "The fx login session is no longer available. Sign in to change teams.",
                        error.NoTeams => "No Vercel teams are available for this account.",
                        else => "Could not load Vercel teams. The current team is unchanged.",
                    },
                }, true);
                return;
            };
            defer selection.deinit(app.alloc);
            try writeNoUsableTeamNotice(app, selection.teams.items);
            app.auth.openTeamPicker(app.alloc, &selection);
            app.shell.render_requests.request(.footer);
        }

        pub fn teamPickPlan(app: *App, index: usize) ?team_readiness.PickPlan {
            const selection = app.auth.loadedTeamSelection() orelse return null;
            if (index >= selection.teams.items.len) return null;
            return team_readiness.pickPlan(selection.teams.items[index].state);
        }

        pub const TeamPickOutcome = enum {
            switched,
            not_switched,
            refusal_shown,
            sign_in_started,
        };

        pub fn chooseTeam(app: *App, agent: *AppAgent, index: usize) !TeamPickOutcome {
            const plan = teamPickPlan(app, index) orelse return .not_switched;
            switch (plan) {
                .switch_now, .switch_with_warning, .check_first => {
                    return if (try applyTeamChoice(app, agent, index)) .switched else .not_switched;
                },
                .show_refusal => {
                    const team = app.auth.loadedTeamSelection().?.teams.items[index];
                    const refusal = try teamRefusalText(app.alloc, team);
                    defer app.alloc.free(refusal);
                    try app.writeDomainNotice(.{ .topic = "auth", .tone = .@"error", .body = refusal }, true);
                    return .refusal_shown;
                },
                .sign_in_to_team => {
                    try beginTeamSignIn(app, agent, index);
                    return .sign_in_started;
                },
            }
        }

        fn beginTeamSignIn(app: *App, agent: *AppAgent, index: usize) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "openTeamSignIn")) return;
            if (pendingPromptBlocksPreparation(app, agent)) {
                try app.writeDomainNotice(.{ .topic = "provider", .tone = .neutral, .body = provider_busy_message }, true);
                return;
            }
            try app.flushBeforeBlockingExternalWork();
            const selection = app.auth.loadedTeamSelection() orelse return;
            if (index >= selection.teams.items.len) return;
            const team = selection.teams.items[index];
            const notice = try teamSignInStartText(app.alloc, team);
            defer app.alloc.free(notice);
            var request = try auth_runtime.TeamSignInRequest.init(app.alloc, team, selection.teams.items);
            const started = app.auth.openTeamSignIn(app.alloc, &request, teamCheckFor(app)) catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "team sign-in failed to start err={s}", .{@errorName(err)});
                try writeLoginError(app, .fx_login, err);
                return;
            };
            if (!started) return;
            app.shell.render_requests.request(.footer);
            try writeAuthNotice(app, .{ .topic = "auth", .tone = .neutral, .body = notice });
            if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
        }

        fn finishTeamSignIn(
            app: *App,
            agent: *AppAgent,
            request: *const auth_runtime.TeamSignInRequest,
            selection: *login_flow.TeamSelection,
        ) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "adoptTeamSelection")) return;
            const new_teams = selection.teams.items;
            const target_index: ?usize = for (new_teams, 0..) |team, index| {
                if (std.mem.eql(u8, team.id, request.target.id)) break index;
            } else null;
            const target_now = if (target_index) |index| new_teams[index] else null;
            const plan = team_readiness.afterTeamSignIn(if (target_now) |team| team.state else null);
            _ = app.auth.popPickerStage(app.alloc);
            if (!team_readiness.savesNewLogin(plan) or selection.session == null) {
                cancelPromptRetryAfterAuth(app, agent);
                const body = try teamSignInKeptText(app.alloc, request.target, target_now);
                defer app.alloc.free(body);
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .@"error", .body = body });
                return;
            }
            try app.auth.refreshSourceInventory(app.alloc);
            if (try teamsLostText(app.alloc, request.old_teams.items, new_teams)) |lost| {
                defer app.alloc.free(lost);
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .warning, .body = lost });
            }
            app.auth.adoptTeamSelection(app.alloc, selection);
            sign_in_trace.record(.team_sso, false, "outcome=selected", .{});
            _ = try applyTeamChoice(app, agent, target_index.?);
        }

        pub fn applyTeamChoice(app: *App, agent: *AppAgent, index: usize) !bool {
            if (pendingPromptBlocksPreparation(app, agent)) {
                try app.writeDomainNotice(.{ .topic = "provider", .tone = .neutral, .body = provider_busy_message }, true);
                return false;
            }
            if (try rejectPendingPreparation(app)) return false;
            if (try rejectFinishingSignInRefresh(app)) return false;
            if (try reject_provider_picker_if_busy(app, agent)) return false;
            const selection = app.auth.loadedTeamSelection() orelse return false;
            if (index >= selection.teams.items.len) return false;
            var candidate = selection.validationCredential(app.alloc, index) catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                if (err == error.OutOfMemory) return err;
                debug_trace.logf("auth", "team validation credential failed err={s}", .{@errorName(err)});
                app.auth.closePicker(app.alloc);
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = if (err == error.NoSession)
                        "The fx login for this team list is no longer available. Run /login to sign in again. The current team is unchanged."
                    else
                        "That Vercel team is no longer in the team list. Open the team list again and choose a team. The current team is unchanged.",
                }, true);
                return false;
            };
            defer candidate.deinit(app.alloc);
            if (comptime @hasDecl(@TypeOf(app.auth), "beginProviderPreparation") and @hasDecl(App, "providerCatalog") and !host_target.is_wasm) {
                const catalog_provider = app.providerCatalog(.gateway) orelse return false;
                var settings = config_runtime.loadMergedSettings(app.alloc, app.workspace_root) catch |err| {
                    debug_trace.logf("auth", "team preparation settings failed err={s}", .{@errorName(err)});
                    try app.writeDomainNotice(.{ .topic = "auth", .tone = .@"error", .body = "Could not load provider preferences. The current team is unchanged." }, true);
                    return false;
                };
                defer settings.deinit(app.alloc);
                try beginPreparation(app, .{
                    .intent = .{ .team = .{ .index = index, .activate_gateway = provider_runtime.providerOf(app, agent) != .gateway } },
                    .preferred_model = io_mod.getenv("FX_MODEL") orelse settings.models.get(.gateway),
                    .catalog_provider = catalog_provider,
                    .credits_provider = if (comptime @hasDecl(App, "providerCredits"))
                        app.providerCredits(.gateway)
                    else if (comptime @hasDecl(App, "creditsProvider"))
                        app.creditsProvider()
                    else
                        null,
                    .models_path = app.model_cache.models_path,
                    .candidate = candidate,
                });
                return false;
            } else {
                var validation = try validateTeamCredential(app, candidate);
                defer validation.deinit(app.alloc);
                return finishTeamChoice(app, agent, index, validation, null, false);
            }
        }

        fn finishTeamPreparation(app: *App, agent: *AppAgent, task: *auth_runtime.ProviderPreparation) !bool {
            const request = task.input.intent.team;
            if (try reject_provider_picker_if_busy(app, agent)) return false;
            if (task.failure) |err| debug_trace.logf("auth", "team preparation failed err={s}", .{@errorName(err)});
            const selection = app.auth.loadedTeamSelection() orelse {
                debug_trace.logf("auth", "team preparation discarded reason=selection_closed", .{});
                return false;
            };
            const candidate = task.credential orelse return false;
            if (request.index >= selection.teams.items.len or
                !std.mem.eql(u8, selection.teams.items[request.index].id, candidate.team_id orelse ""))
            {
                debug_trace.logf("auth", "team preparation discarded reason=selection_changed", .{});
                return false;
            }
            var validation: TeamCatalogValidation = if (task.catalog) |catalog| try validateTeamCatalog(app, catalog) else .{ .accepted = .{ .unanswered_status = 0 } };
            defer validation.deinit(app.alloc);
            return finishTeamChoice(app, agent, request.index, validation, task, request.activate_gateway);
        }

        fn finishTeamChoice(
            app: *App,
            agent: *AppAgent,
            index: usize,
            validation: TeamCatalogValidation,
            prepared: ?*auth_runtime.ProviderPreparation,
            activate_gateway: bool,
        ) !bool {
            const selection = app.auth.loadedTeamSelection() orelse return false;
            if (index >= selection.teams.items.len) return false;
            const team = selection.teams.items[index];
            const body = try teamChoiceText(app.alloc, team, teamInUse(app, team));
            defer app.alloc.free(body);
            if (validation == .rejected) {
                cancelPromptRetryAfterAuth(app, agent);
                selection.teams.items[index].state = validation.rejected;
                login_flow.traceTeamCheck(index, selection.teams.items[index], 1);
                const refusal = try teamRefusalText(app.alloc, selection.teams.items[index]);
                defer app.alloc.free(refusal);
                app.auth.closePicker(app.alloc);
                try app.writeDomainNotice(.{ .topic = "auth", .tone = .@"error", .body = refusal }, true);
                return false;
            }
            if (activate_gateway) if (validation.accepted.unanswered_status) |status| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "team choice kept reason=provider_switch_unanswered http_status={d}", .{status});
                const refusal = try login_flow.teamUnansweredSwitchText(app.alloc, team.name, status);
                defer app.alloc.free(refusal);
                app.auth.closePicker(app.alloc);
                try app.writeDomainNotice(.{ .topic = "auth", .tone = .@"error", .body = refusal }, true);
                return false;
            };
            const unanswered_warning = if (validation.accepted.unanswered_status) |status|
                try login_flow.teamUnansweredText(app.alloc, team.name, status)
            else
                null;
            defer if (unanswered_warning) |text| app.alloc.free(text);

            var selected_team = selection.select(app.alloc, index) catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "team change failed err={s}", .{@errorName(err)});
                app.auth.closePicker(app.alloc);
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = switch (err) {
                        error.SessionChanged, error.NoSession => "The fx login session changed before the team could be saved.",
                        else => "Could not change the Vercel team. The current team is unchanged.",
                    },
                }, true);
                return false;
            };
            defer selected_team.deinit(app.alloc);

            const catalog_has_marks = validation.accepted.has_token_pass_marks;
            const credits_snapshot = if (prepared) |task| task.credits else null;
            const credits_answer = if (credits_snapshot) |snapshot| token_pass_check.answerOf(snapshot) else null;
            const remaining = if (credits_snapshot) |snapshot|
                if (snapshot.token_pass) |credit| credit.remaining else null
            else
                null;
            const team_notice = token_pass.resolveTeamNotice(credits_answer, remaining, catalog_has_marks);
            const detail = try token_pass.formatTeamNotice(app.alloc, team_notice, .osc8);
            defer if (detail) |line| app.alloc.free(line);

            if (comptime provider_runtime.supported(App) and @hasDecl(App, "providerCatalog") and @hasDecl(@TypeOf(app.auth), "beginProviderPreparation")) {
                if (activate_gateway) {
                    if (prepared) |task| {
                        task.input.intent = .{ .provider = .{ .target = .gateway, .allow_login = false, .origin = .manual } };
                        if (!try finishProviderSwitch(app, agent, task)) return false;
                        rememberCredentialSource(app, .fx_login);
                        app.auth.closePicker(app.alloc);
                        try app.writeDomainNotice(.{ .topic = "", .tone = .neutral, .body = body, .detail = detail orelse "" }, true);
                        if (unanswered_warning) |text| try app.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = text }, true);
                        try token_pass_runtime.Runtime(App).adoptPrepared(app, credits_answer, catalog_has_marks);
                        return true;
                    }
                }
            }

            var model_persistence_failed = false;
            if (comptime provider_runtime.supported(App)) {
                if (validation.accepted.model) |selected_model| {
                    try provider_runtime.replaceModel(app, selected_model);
                    if (comptime @hasDecl(App, "persistRuntimePreferences")) {
                        var persistence = app.persistRuntimePreferences(agent, .{
                            .provider = .gateway,
                            .model = provider_runtime.modelOf(app, agent),
                        });
                        defer persistence.deinit(app.alloc);
                        model_persistence_failed = persistence.settings_error != null or
                            persistence.session_error != null;
                    } else {
                        var persistence = config_runtime.attemptUserPreferences(app.alloc, .{
                            .model_preference = .{
                                .provider = .gateway,
                                .model = provider_runtime.modelOf(app, agent),
                            },
                        });
                        defer persistence.deinit(app.alloc);
                        model_persistence_failed = persistence == .failure;
                    }
                }
            }

            if (!try selectCredentialSource(app, .fx_login)) {
                cancelPromptRetryAfterAuth(app, agent);
                app.auth.closePicker(app.alloc);
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .@"error",
                    .body = "Changed the Vercel team, but the fx login credential could not be loaded.",
                }, true);
                return false;
            }
            rememberCredentialSource(app, .fx_login);
            app.auth.closePicker(app.alloc);
            try app.writeDomainNotice(if (model_persistence_failed) .{
                .topic = "auth",
                .tone = .warning,
                .body = "The Vercel team changed and a valid model was selected for this run, but the model preference could not be saved.",
            } else .{
                .topic = "",
                .tone = .neutral,
                .body = body,
                .detail = detail orelse "",
            }, true);
            if (unanswered_warning) |text| try app.writeDomainNotice(.{ .topic = "auth", .tone = .warning, .body = text }, true);
            try token_pass_runtime.Runtime(App).adoptPrepared(app, credits_answer, catalog_has_marks);
            try resumePromptAfterAuth(app, agent);
            return true;
        }

        fn teamInUse(app: *App, team: anytype) bool {
            if (comptime !@hasField(@TypeOf(app.auth), "selected_credential")) return false;
            const credential = app.auth.selected_credential orelse return false;
            if (credential.source != .fx_login) return false;
            const current = credential.gatewayTeam() orelse return false;
            if (comptime @hasField(@TypeOf(team), "id")) {
                if (std.mem.eql(u8, current, team.id)) return true;
            }
            return std.mem.eql(u8, current, team.slug);
        }

        pub fn beginSignInForProviderPicker(app: *App, agent: *AppAgent) !void {
            try beginSignIn(app, agent, false);
        }

        fn validateTeamCredential(
            app: *App,
            candidate: credentials.Credential,
        ) std.mem.Allocator.Error!TeamCatalogValidation {
            if (comptime !@hasDecl(App, "providerCatalog")) {
                return .{ .accepted = .{} };
            }
            const access = credentials.catalogAccessAt(candidate, io_mod.milliTimestamp());
            if (access.authorizationCredential() == null) return .{ .accepted = .{ .unanswered_status = 0 } };
            const provider = app.providerCatalog(.gateway) orelse return .{ .accepted = .{ .unanswered_status = 0 } };
            var cancelled = std.atomic.Value(bool).init(false);
            const fetched = provider.fetch(app.alloc, .{
                .access = access,
                .endpoint = app.model_cache.models_path,
                .cancel_flag = &cancelled,
                .view = .picker,
            }) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                debug_trace.logf("auth", "team catalog validation failed err={s}", .{@errorName(err)});
                return .{ .accepted = .{ .unanswered_status = 0 } };
            };
            defer if (fetched == .catalog) {
                var owned = fetched.catalog;
                model_catalog.freeModelCatalog(app.alloc, &owned);
            };
            return validateTeamCatalog(app, fetched);
        }

        fn validateTeamCatalog(app: *App, fetched: model_catalog.ProviderResult) std.mem.Allocator.Error!TeamCatalogValidation {
            return switch (fetched) {
                .failure => |failure| result: {
                    debug_trace.logf("auth", "team catalog failed category={t} http_status={d}", .{ failure.category, if (failure.http_status) |code| @backingInt(code) else 0 });
                    const last_try = team_readiness.max_tries_per_team - 1;
                    break :result switch (team_readiness.afterAnswer(last_try, auth_runtime.answerOfCatalogFailure(failure))) {
                        .settled => |state| switch (state) {
                            .refused => .{ .rejected = state },
                            .busy => |busy| .{ .accepted = .{ .unanswered_status = busy.http_status } },
                            .usable, .unchecked, .needs_team_sign_in => .{ .accepted = .{ .unanswered_status = 0 } },
                        },
                        .retry_after_ms => .{ .accepted = .{ .unanswered_status = 0 } },
                    };
                },
                .catalog => |catalog_value| result: {
                    const catalog = catalog_value;
                    if (catalog.items.len == 0) break :result .{ .rejected = .{ .refused = .{ .reason = .no_models, .http_status = 200 } } };
                    var has_token_pass_marks = false;
                    for (catalog.items) |entry| {
                        if (entry.token_pass) {
                            has_token_pass_marks = true;
                            break;
                        }
                    }
                    if (comptime provider_runtime.supported(App)) {
                        const current_model = provider_runtime.model(app);
                        for (catalog.items) |entry| {
                            if (std.mem.eql(u8, entry.id, current_model)) {
                                break :result .{ .accepted = .{ .has_token_pass_marks = has_token_pass_marks } };
                            }
                        }
                        break :result .{
                            .accepted = .{
                                .model = try app.alloc.dupe(u8, catalog.items[0].id),
                                .has_token_pass_marks = has_token_pass_marks,
                            },
                        };
                    }
                    break :result .{ .accepted = .{ .has_token_pass_marks = has_token_pass_marks } };
                },
            };
        }

        fn beginSignIn(app: *App, agent: *AppAgent, from_root: bool) !void {
            try app.flushBeforeBlockingExternalWork();

            const started = if (from_root)
                app.auth.openSignInPickerFromRoot(app.alloc)
            else
                app.auth.openSignInPicker(app.alloc);
            if (started catch |err| {
                cancelPromptRetryAfterAuth(app, agent);
                debug_trace.logf("auth", "login failed err={s}", .{@errorName(err)});
                try writeLoginError(app, .fx_login, err);
                return;
            }) {
                app.shell.render_requests.request(.footer);
                if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
            }
        }

        fn openPreparedSignInBrowser(app: *App) !void {
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeSignInBrowserPending")) return;
            if (!app.auth.takeSignInBrowserPending()) return;
            app.shell.render_requests.request(.footer);
            if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) try openSignInBrowser(app);
        }

        fn openSignInBrowser(app: *App) !void {
            const url = (try app.auth.signInBrowserUrlAlloc(app.alloc)) orelse return;
            defer app.alloc.free(url);
            if (!try app.urlOpener().open(app.alloc, url)) {
                debug_trace.logf("auth", "login browser launcher failed", .{});
            }
        }

        pub fn selectCredentialSource(app: *App, source: credentials.Source) !bool {
            const changed = (try app.auth.selectSource(app.alloc, source)) orelse return false;
            applyCredentialChange(app, changed);
            return true;
        }

        fn refreshFxLoginCredentialIfNeeded(app: *App) !void {
            const change = try app.auth.refreshSelectedCredentialIfNeeded(app.alloc);
            applyCredentialRefreshChange(app, change);
        }

        pub fn adoptRenewedCredential(app: *App, renewed: *const credentials.Credential) !void {
            if (app.auth.preparedCredentialChange(renewed.*) == .authority) {
                debug_trace.logf("auth", "renewed credential dropped reason=authority_changed source={t}", .{renewed.source});
                return;
            }
            var owned = try renewed.clone(app.alloc);
            defer owned.deinit(app.alloc);
            applyCredentialRefreshChange(app, app.auth.adoptPreparedCredential(app.alloc, &owned));
        }

        fn applyCredentialRefreshChange(
            app: *App,
            change: auth_transition.CredentialChange,
        ) void {
            if (change == .none) return;
            if (app.auth.modelCatalogAccess().authorizationCredential() == null) return;
            if (change == .authority) app.model_cache.reset();
            if (comptime @hasDecl(App, "startModelCacheWarmup")) {
                app.startModelCacheWarmup();
            }
        }

        pub fn admitPromptCredential(app: *App, agent: *AppAgent) !bool {
            if (comptime !oauthAuthEnabled(App)) {
                if (app.auth.apiKey() != null) return true;
                if (compactionOwnsCredentialFeedback(app, agent)) return false;
                try app.writeDomainNotice(.{
                    .topic = "auth",
                    .tone = .warning,
                    .body = "Missing FX_API_KEY. Supply it through createFxTerminal().",
                }, true);
                return false;
            }
            if (!try ensurePromptCredential(app, agent)) return false;
            return preparePromptCredential(app, agent);
        }

        pub fn admitQueuedPromptCredential(app: *App, agent: *AppAgent) !bool {
            if (comptime host_target.is_wasm or !oauthAuthEnabled(App)) return admitPromptCredential(app, agent);
            if (!try ensurePromptCredential(app, agent)) return false;
            if (comptime @hasDecl(@TypeOf(app.auth), "credentialFailure")) {
                if (app.auth.credentialFailure()) |failure| {
                    if (failure.requiresSignIn()) {
                        try beginCredentialRepair(app, agent, failure);
                        return false;
                    }
                }
            }
            if (app.auth.queuedPromptCredential() != null) return true;
            return recoverPromptCredentialRefreshFailure(app, agent, error.CredentialRefreshUnavailable);
        }

        pub fn startPromptCredentialPrewarm(app: *App) void {
            if (comptime @hasDecl(@TypeOf(app.auth), "providerPreparationPending")) {
                if (app.auth.providerPreparationPending()) return;
            }
            if (comptime !@hasDecl(@TypeOf(app.auth), "beginPromptCredentialRefresh")) return;
            if (comptime provider_runtime.supported(App)) {
                if (!model_provider.authorizesCredential(provider_runtime.provider(app), app.auth.credentialSource())) return;
            }
            const outcome = app.auth.beginPromptCredentialRefresh();
            debug_trace.logf(
                "auth",
                "prompt credential prewarm start outcome={s}",
                .{@tagName(outcome)},
            );
        }

        pub fn collectPendingPromptCredential(
            app: *App,
            agent: *AppAgent,
        ) !PendingPromptCredentialReadiness {
            if (startupCredentialPending(app)) return .pending;
            if (comptime @hasDecl(@TypeOf(app.auth), "providerPreparationPending")) {
                if (app.auth.providerPreparationPending()) return .pending;
            }
            if (comptime host_target.is_wasm) {
                return if (try admitPromptCredential(app, agent)) .current else .rejected;
            }
            if (!try ensurePromptCredential(app, agent)) return .rejected;
            const source = app.auth.credentialSource() orelse return .rejected;
            if (!credentials.sourceRefreshable(source)) {
                return if (app.auth.gatewayCredential() != null) .current else .rejected;
            }

            var refresh = app.auth.pollPromptCredentialRefresh();
            defer refresh.deinit();
            switch (refresh) {
                .idle => {
                    return switch (app.auth.beginPromptCredentialRefresh()) {
                        .started, .pending => .pending,
                        .not_needed => if (app.auth.gatewayCredential() != null) .current else .rejected,
                        .failed => return refreshTaskUnavailable(app, agent),
                    };
                },
                .pending => return .pending,
                .failed => |failure| {
                    _ = try recoverCredentialFailure(app, agent, failure.source, failure.err);
                    return .rejected;
                },
                .ready => |*refreshed| {
                    var owned = try refreshed.clone(app.alloc);
                    defer owned.deinit(app.alloc);
                    const change = app.auth.adoptPreparedCredential(app.alloc, &owned);
                    applyCredentialRefreshChange(app, change);
                    return if (app.auth.gatewayCredential() != null) .current else .pending;
                },
            }
        }

        pub fn retryPendingPromptCredential(
            app: *App,
            agent: *AppAgent,
        ) !PendingPromptCredentialReadiness {
            if (startupCredentialPending(app)) return .pending;
            if (comptime @hasDecl(@TypeOf(app.auth), "providerPreparationPending")) {
                if (app.auth.providerPreparationPending()) return .pending;
            }
            if (comptime host_target.is_wasm) {
                return if (try admitPromptCredential(app, agent)) .current else .rejected;
            }
            if (!try ensurePromptCredential(app, agent)) return .rejected;
            if (comptime @hasDecl(@TypeOf(app.auth), "credentialFailure")) {
                if (app.auth.credentialFailure()) |failure| {
                    if (!failure.retryable() and
                        (failure.requiresSignIn() or !credentials.sourceRefreshable(failure.source)))
                    {
                        return if (try preparePromptCredential(app, agent)) .current else .rejected;
                    }
                }
            }
            app.auth.cancelPromptCredentialRefresh();
            return switch (app.auth.beginPromptCredentialRefresh()) {
                .started, .pending => .pending,
                .not_needed => if (app.auth.gatewayCredential() != null) .current else .rejected,
                .failed => refreshTaskUnavailable(app, agent),
            };
        }

        fn refreshTaskUnavailable(app: *App, agent: *AppAgent) !PendingPromptCredentialReadiness {
            _ = try recoverPromptCredentialRefreshFailure(app, agent, error.CredentialRefreshTaskUnavailable);
            return .rejected;
        }

        fn preparePromptCredential(app: *App, agent: *AppAgent) !bool {
            if (comptime @hasDecl(@TypeOf(app.auth), "credentialFailure")) {
                if (app.auth.credentialFailure()) |failure| {
                    if (failure.requiresSignIn()) {
                        try beginCredentialRepair(app, agent, failure);
                        return false;
                    }
                }
            }
            for (0..2) |_| {
                refreshFxLoginCredentialIfNeeded(app) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return recoverPromptCredentialRefreshFailure(app, agent, err),
                };
                if (app.auth.gatewayCredential() != null) return true;
            }
            return recoverPromptCredentialRefreshFailure(app, agent, error.CredentialRefreshUnavailable);
        }

        fn beginCredentialRepair(
            app: *App,
            agent: *AppAgent,
            failure: auth_runtime.CredentialFailure,
        ) !void {
            requestPromptRetryAfterAuth(app, agent);
            switch (failure.source) {
                .fx_login => try beginSignIn(app, agent, false),
                .chatgpt_subscription => try beginChatGptSignIn(app, agent),
                .grok_subscription => try beginGrokSignIn(app, agent),
                .google_subscription => try beginGoogleSignIn(app, agent),
                .vercel_oidc_token,
                .ai_gateway_api_key,
                .stored_key,
                .gemini_api_key,
                .host_managed,
                .configured,
                => {},
            }
        }

        fn requestPromptRetryAfterAuth(app: *App, agent: *AppAgent) void {
            if (comptime @hasDecl(App, "requestPromptRetryAfterAuth")) {
                app.requestPromptRetryAfterAuth(agent);
            }
        }

        fn cancelPromptRetryAfterAuth(app: *App, agent: *AppAgent) void {
            if (comptime @hasDecl(App, "cancelPromptRetryAfterAuth")) {
                app.cancelPromptRetryAfterAuth(agent);
            }
        }

        fn resumePromptAfterAuth(app: *App, agent: *AppAgent) !void {
            if (comptime @hasDecl(@TypeOf(app.shell), "worker_status_state") and
                @hasDecl(@TypeOf(agent.worker), "requestRecoveryContinue"))
            {
                if (requestWaitsForSignIn(app, agent)) {
                    debug_trace.logf("auth", "signed in; continuing the waiting request", .{});
                    agent.worker.requestRecoveryContinue();
                }
            }
            if (comptime @hasDecl(App, "resumePromptAfterAuth")) {
                try app.resumePromptAfterAuth(agent);
            }
        }

        fn requestWaitsForSignIn(app: *App, agent: *AppAgent) bool {
            if (comptime @hasDecl(App, "agentWaitsForSignIn")) return app.agentWaitsForSignIn(agent);
            if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
            return app.shell.worker_status_state().waitsForSignIn();
        }

        fn renewsWaitingRequest(app: *App, agent: *AppAgent, provider: model_provider.ProviderId) bool {
            if (comptime !provider_runtime.supported(App)) return false;
            return requestWaitsForSignIn(app, agent) and provider_runtime.providerOf(app, agent).eql(provider);
        }

        pub fn beginRecoverySignIn(app: *App, agent: *AppAgent) !void {
            const source = app.auth.credentialSource() orelse return;
            debug_trace.logf("auth", "request waits for sign-in source={t}", .{source});
            switch (source) {
                .fx_login => try beginSignIn(app, agent, false),
                .chatgpt_subscription => try beginChatGptSignIn(app, agent),
                .grok_subscription => try beginGrokSignIn(app, agent),
                .google_subscription => try beginGoogleSignIn(app, agent),
                .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key, .host_managed, .configured => {},
            }
        }

        pub fn closeRecoverySignInForStoredLogin(app: *App, source: credentials.Source) !void {
            if (!app.auth.signInEntryActive()) return;
            if (comptime @hasDecl(@TypeOf(app.auth), "pickerView")) {
                if (app.auth.pickerView().sign_in_source != source) return;
            }
            debug_trace.logf("auth", "sign-in closed: the waiting request took the login another fx saved, and this sign-in's device code is dropped", .{});
            _ = app.auth.popPickerStage(app.alloc);
            try writeAuthNotice(app, .{
                .topic = "auth",
                .tone = .neutral,
                .body = "Signed in from another fx session. Continuing with that login.",
            });
            app.shell.render_requests.request(.footer);
        }

        fn recoverPromptCredentialRefreshFailure(app: *App, agent: *AppAgent, err: anyerror) !bool {
            const active_source = app.auth.credentialSource();
            const source = if (active_source) |active|
                if (credentials.sourceRefreshable(active)) active else .fx_login
            else
                .fx_login;
            return recoverCredentialFailure(app, agent, source, err);
        }

        fn noticeScreen(app: *App, agent: *AppAgent) auth_runtime.NoticeScreen {
            if (comptime !@hasField(App, "main_agent")) return auth_runtime.main_notice_screen;
            if (agent == &app.main_agent) return auth_runtime.main_notice_screen;
            if (comptime !agents.hasAgentField(App, "screen_id")) return @intFromPtr(agent);
            return agent.screen_id;
        }

        fn recoverCredentialFailure(app: *App, agent: *AppAgent, source: credentials.Source, err: anyerror) !bool {
            debug_trace.logf("auth", "prompt credential refresh failed source={t} err={s}", .{ source, @errorName(err) });
            if (config_runtime.sessionConnectionNotice(err)) |notice| {
                if (compactionOwnsCredentialFeedback(app, agent)) return false;
                try app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = notice }, true);
                app.shell.render_requests.request(.footer);
                return false;
            }
            const failure = auth_runtime.classifyCredentialFailure(source, err);
            debug_trace.logf(
                "auth",
                "credential failure source={t} reason={t} retryable={s}",
                .{ failure.source, failure.reason, if (failure.retryable()) "true" else "false" },
            );
            const notify = !compactionOwnsCredentialFeedback(app, agent);
            const should_notify = if (app.auth.credentialSource() == source and
                comptime @hasDecl(@TypeOf(app.auth), "recordCredentialFailure"))
                app.auth.recordCredentialFailure(failure, .{ .notify = notify, .screen = noticeScreen(app, agent) })
            else
                notify;
            sign_in_trace.record(.prompt, true, "outcome=credential_failed screen={s} source={t} reason={t} retryable={} err={s} notice={s}", .{
                sign_in_trace.screenName(agent),
                failure.source,
                failure.reason,
                failure.retryable(),
                @errorName(err),
                if (should_notify) "shown" else "not_shown",
            });
            if (!should_notify) return false;
            const recovery = try credentialRecoveryText(app.alloc, failure);
            defer app.alloc.free(recovery);
            try app.writeDomainNotice(.{
                .topic = "auth",
                .tone = .@"error",
                .body = recovery,
            }, true);
            app.shell.render_requests.request(.footer);
            return false;
        }

        fn credentialRecoveryText(
            alloc: std.mem.Allocator,
            failure: auth_runtime.CredentialFailure,
        ) ![]u8 {
            if (failure.source == .google_subscription and failure.damaged_google_session) {
                return alloc.dupe(u8, credentials.google_session_damaged_message);
            }
            const source_label = credentials.sourceLabel(failure.source);
            return switch (failure.reason) {
                .invalid_credential => alloc.print(
                    "{s} sign-in expired.\npress enter to sign in again. Your prompt is saved.",
                    .{source_label},
                ),
                .invalid_storage => alloc.print(
                    "{s}: Saved credential storage is unavailable.\nCheck credential storage, then press enter to retry. Your prompt is saved.",
                    .{source_label},
                ),
                .persistence_uncertain => alloc.print(
                    "{s} refresh could not be saved.\npress enter to sign in again. Your prompt is saved.",
                    .{source_label},
                ),
                .authority_changed => alloc.print(
                    "{s} account or team changed during refresh.\nReview authentication before retrying. Your prompt is saved.",
                    .{source_label},
                ),
                .temporary_unavailable => alloc.print(
                    "{s} credential refresh failed.\npress enter to retry. Your prompt is saved.",
                    .{source_label},
                ),
            };
        }

        fn applyCredentialChange(app: *App, changed: bool) void {
            if (!changed) return;
            if (comptime @hasDecl(@TypeOf(app.auth), "cancelPromptCredentialRefresh")) {
                app.auth.cancelPromptCredentialRefresh();
            }
            app.model_cache.reset();
            if (comptime @hasDecl(App, "startModelCacheWarmup")) {
                app.startModelCacheWarmup();
            }
        }

        fn expiredWhileWaitingNotice(source: credentials.Source, err: anyerror) ?[]const u8 {
            return switch (source) {
                .chatgpt_subscription => switch (err) {
                    error.ChatGptLoginTimedOut, error.LoginTimedOut => "Codex sign-in expired. Your current login is unchanged, and fx keeps trying it every few minutes. Press Enter to retry with your current login, or run /login to sign in again.",
                    else => null,
                },
                .grok_subscription => switch (err) {
                    error.GrokLoginTimedOut, error.LoginTimedOut => "Grok sign-in expired. Your current login is unchanged, and fx keeps trying it every few minutes. Press Enter to retry with your current login, or run /login to sign in again.",
                    else => null,
                },
                .google_subscription => switch (err) {
                    error.LoginTimedOut => "Google sign-in timed out. Your current login is unchanged. Press Enter to retry with your current login, or run /login to sign in again.",
                    else => null,
                },
                else => switch (err) {
                    error.ExpiredToken, error.LoginTimedOut => "The Vercel sign-in code expired. Your current login is unchanged, and fx keeps trying it every few minutes. Press Enter to retry with your current login, or run /login to sign in again.",
                    else => null,
                },
            };
        }

        fn writeLoginError(app: *App, source: credentials.Source, err: anyerror) !void {
            const failure = auth_runtime.classifyCredentialFailure(source, err);
            if (failure.reason == .invalid_storage or failure.reason == .persistence_uncertain) {
                if (source == .google_subscription and err == error.GoogleClientNotConfigured) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = "This build has no Google client secret, so it cannot sign in with Google. Use Gemini API key.",
                    });
                    return;
                }
                if (failure.source == .google_subscription and failure.damaged_google_session) {
                    try writeAuthNotice(app, .{
                        .topic = "auth",
                        .tone = .@"error",
                        .body = credentials.google_session_damaged_message,
                    });
                    return;
                }
                const notice = auth_runtime.preparationFailureNotice(auth_runtime.preparationError(failure).?).?;
                const body = try app.alloc.print("{s}: {s}", .{ credentials.sourceLabel(source), notice });
                defer app.alloc.free(body);
                try writeAuthNotice(app, .{ .topic = "auth", .tone = .@"error", .body = body });
                return;
            }
            const notice: types.SemanticNotice = if (source == .chatgpt_subscription)
                switch (err) {
                    error.ChatGptAuthorizationFailed => .{ .topic = "auth", .tone = .@"error", .body = "Codex sign-in was denied. The current credential is unchanged." },
                    error.ChatGptLoginTimedOut, error.LoginTimedOut => .{ .topic = "auth", .tone = .warning, .body = "Codex sign-in expired. The current credential is unchanged; run /login to try again." },
                    else => .{ .topic = "auth", .tone = .@"error", .body = "Codex sign-in failed. The current credential is unchanged." },
                }
            else if (source == .grok_subscription)
                switch (err) {
                    error.GrokAuthorizationFailed => .{ .topic = "auth", .tone = .@"error", .body = "Grok sign-in was denied. The current credential is unchanged." },
                    error.GrokLoginTimedOut, error.LoginTimedOut => .{ .topic = "auth", .tone = .warning, .body = "Grok sign-in expired. The current credential is unchanged; run /login to try again." },
                    else => .{ .topic = "auth", .tone = .@"error", .body = "Grok sign-in failed. The current credential is unchanged." },
                }
            else if (source == .google_subscription)
                switch (err) {
                    error.GoogleClientNotConfigured => .{ .topic = "auth", .tone = .@"error", .body = "This build has no Google client secret, so it cannot sign in with Google. Use Gemini API key." },
                    error.GoogleScopeMissing => .{ .topic = "auth", .tone = .@"error", .body = "Google did not grant permission to run Gemini models on your Google AI Ultra plan." },
                    error.GoogleOAuthStateMismatch => .{ .topic = "auth", .tone = .@"error", .body = "Google sign-in could not be verified. The current credential is unchanged." },
                    error.GoogleAuthorizationFailed => .{ .topic = "auth", .tone = .@"error", .body = "Google sign-in was denied. The current credential is unchanged." },
                    error.LoginTimedOut => .{ .topic = "auth", .tone = .warning, .body = "Google sign-in timed out. The current credential is unchanged; run /login to try again." },
                    else => .{ .topic = "auth", .tone = .@"error", .body = "Google sign-in failed. The current credential is unchanged." },
                }
            else switch (err) {
                error.ClientIdMissing => .{ .topic = "auth", .tone = .@"error", .body = "fx login is not configured yet. The current credential is unchanged." },
                error.AccessDenied => .{ .topic = "auth", .tone = .@"error", .body = "Vercel sign-in was denied. The current credential is unchanged." },
                error.TeamRequestFailed => .{ .topic = "auth", .tone = .@"error", .body = "Your Vercel teams could not be loaded. The current credential is unchanged." },
                error.ExpiredToken, error.LoginTimedOut => .{ .topic = "auth", .tone = .warning, .body = "The Vercel sign-in code expired. The current credential is unchanged; run /login to try again." },
                else => .{ .topic = "auth", .tone = .@"error", .body = "Vercel sign-in failed. The current credential is unchanged." },
            };
            try writeAuthNotice(app, notice);
        }

        fn writeAuthNotice(app: *App, notice: types.SemanticNotice) !void {
            try app.writeDomainNotice(notice, true);
            app.shell.render_requests.request(.first_frame);
            try app.flushBeforeBlockingExternalWork();
        }
    };
}

const ProviderSwitchFakeApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: agents.Agent = .{},
    child_agent: agents.Agent = .{},
    screen_owner: ?*agents.Agent = null,
    provider_selection: provider_runtime.Runtime,

    fn init(alloc: std.mem.Allocator) ProviderSwitchFakeApp {
        return .{ .alloc = alloc, .provider_selection = provider_runtime.Runtime.init(alloc) };
    }

    fn deinit(self: *ProviderSwitchFakeApp) void {
        self.provider_selection.deinit();
        if (self.child_agent.session_persistence.session_preferences) |*preferences| preferences.deinit(self.alloc);
    }

    pub fn agent(self: *ProviderSwitchFakeApp) *agents.Agent {
        return &self.main_agent;
    }
};

const TestModelCache = struct {
    models_path: []const u8 = "/models",
    reset_count: usize = 0,

    fn reset(self: *TestModelCache) void {
        self.reset_count += 1;
    }

    fn resetForProviderChange(self: *TestModelCache) void {
        self.reset_count += 1;
    }
};

const BusySignInAuth = struct {
    start_count: usize = 0,

    fn openChatGptSignInPickerFromRoot(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        self.start_count += 1;
        return true;
    }

    fn openGrokSignInPickerFromRoot(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        self.start_count += 1;
        return true;
    }

    fn openGoogleSignInPickerFromRoot(self: *BusySignInAuth, _: std.mem.Allocator) !bool {
        self.start_count += 1;
        return true;
    }

    fn signInBrowserUrlAlloc(_: *BusySignInAuth, _: std.mem.Allocator) !?[]u8 {
        return null;
    }
};

const BusySignInApp = struct {
    pub const host_profile = runtime_profile.native;

    alloc: std.mem.Allocator = std.testing.allocator,
    selected_provider: model_provider.ProviderId = .gateway,
    selected_model: std.ArrayList(u8) = .empty,
    auth: BusySignInAuth = .{},
    main_agent: struct {
        stream: struct { active: bool = false } = .{},
        worker: struct {
            queued_prompts: usize = 0,

            fn queuedPromptCount(self: @This()) usize {
                return self.queued_prompts;
            }
        } = .{},
    } = .{},
    shell: struct { render_requests: TestRenderRequests = .{} } = .{},
    notice_count: usize = 0,
    flush_count: usize = 0,

    fn deinit(self: *BusySignInApp) void {
        self.selected_model.deinit(self.alloc);
    }

    fn writeDomainNotice(self: *BusySignInApp, _: types.SemanticNotice, _: bool) !void {
        self.notice_count += 1;
    }

    fn flushBeforeBlockingExternalWork(self: *BusySignInApp) !void {
        self.flush_count += 1;
    }

    fn urlOpener(_: *BusySignInApp) host.UrlOpener {
        return host.unavailable_url_opener;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const TestSelectedTeam = struct {
    fn deinit(_: *TestSelectedTeam, _: std.mem.Allocator) void {}
};

const TestTeamSelection = struct {
    rows: [1]login_flow.Team = .{testTeam("team_labs", "vercel-labs", "Vercel Labs", .unchecked)},
    teams: struct {
        items: []login_flow.Team = &.{},
    } = .{},
    select_count: usize = 0,
    validation_error: ?error{ NoSession, InvalidTeamSelection } = null,

    fn validationCredential(
        self: *const TestTeamSelection,
        alloc: std.mem.Allocator,
        index: usize,
    ) !credentials.Credential {
        if (self.validation_error) |err| return err;
        if (index >= self.teams.items.len) return error.InvalidTeamSelection;
        return .{
            .token = try alloc.dupe(u8, "candidate-token"),
            .source = .fx_login,
            .team_slug = try alloc.dupe(u8, self.teams.items[index].slug),
        };
    }

    fn select(
        self: *TestTeamSelection,
        _: std.mem.Allocator,
        index: usize,
    ) error{ InvalidTeamSelection, SessionChanged, NoSession }!TestSelectedTeam {
        if (index >= self.teams.items.len) return error.InvalidTeamSelection;
        self.select_count += 1;
        return .{};
    }
};

const TestAuth = struct {
    revocation_outcomes: [4]?auth_runtime.RemoteRevocationOutcome = @splat(null),
    kept_sign_outs_dropped: u32 = 0,
    startup_pending: bool = false,
    select_result: ?bool = false,
    sign_in_transition: login_flow.SignInTransition = .none,
    logout_changed: bool = false,
    logout_reconcile_error: ?anyerror = null,
    refresh_change: auth_transition.CredentialChange = .none,
    refresh_error: ?anyerror = null,
    selected_source: ?credentials.Source = null,
    active_source: ?credentials.Source = .ai_gateway_api_key,
    onboarding_skipped: bool = false,
    refresh_count: usize = 0,
    logout_reconcile_count: usize = 0,
    source_inventory_refresh_count: usize = 0,
    credential_failure: ?auth_runtime.CredentialFailure = null,
    credential_notice_screens: auth_runtime.NoticeScreens = .{},
    picker_opened: bool = false,
    picker_provider: model_provider.ProviderId = .gateway,
    picker_closed: bool = false,
    gateway_ready: bool = true,
    catalog_ready: bool = true,
    gateway_ready_after_refresh_count: ?usize = null,
    credential_due: bool = false,
    team_selection: TestTeamSelection = .{},
    sign_in_url: ?[]const u8 = null,
    picker_pop_count: usize = 0,
    sign_in_entry_active: bool = false,
    sign_in_start_count: usize = 0,
    sign_in_code_entry_active: bool = false,
    sign_in_code_toggle_count: usize = 0,
    sign_in_code_toggle_succeeds: bool = true,
    sign_in_code_submit_count: usize = 0,
    sign_in_code_submit_succeeds: bool = true,
    sign_in_code_submit_error: ?anyerror = null,
    api_key_entry_active: bool = false,
    api_key_save_count: usize = 0,
    google_logout_reconcile_count: usize = 0,
    remote_revocation_count: usize = 0,
    inventory_refresh_action: ?auth_runtime.InventoryRefreshAction = null,
    inventory_refresh_fails: bool = false,
    prompt_refresh_start: auth_runtime.PromptCredentialRefreshStart = .not_needed,
    prompt_refresh_start_count: usize = 0,

    fn takeRemoteRevocation(self: *TestAuth) ?auth_runtime.RemoteRevocationOutcome {
        for (&self.revocation_outcomes) |*slot| {
            if (slot.*) |outcome| {
                slot.* = null;
                return outcome;
            }
        }
        return null;
    }

    fn takeKeptSignOutsDropped(self: *TestAuth) u32 {
        defer self.kept_sign_outs_dropped = 0;
        return self.kept_sign_outs_dropped;
    }

    fn credentialSource(self: *const TestAuth) ?credentials.Source {
        return self.active_source;
    }

    fn view(self: *const TestAuth) auth_runtime.View {
        return .{
            .active_source = self.active_source,
            .available_inactive_sources = .empty,
            .selected_team = null,
            .refreshable = if (self.active_source) |source|
                credentials.sourceRefreshable(source)
            else
                false,
            .stored_key_status = .not_attempted,
            .fx_login_status = .not_attempted,
            .onboarding_skipped = self.onboarding_skipped,
        };
    }

    pub fn beginPromptCredentialRefresh(self: *TestAuth) auth_runtime.PromptCredentialRefreshStart {
        self.prompt_refresh_start_count += 1;
        return self.prompt_refresh_start;
    }

    fn pollPromptCredentialRefresh(_: *TestAuth) auth_runtime.PromptCredentialRefreshPoll {
        return .idle;
    }

    pub fn cancelPromptCredentialRefresh(_: *TestAuth) void {}

    fn selectSource(self: *TestAuth, _: std.mem.Allocator, source: credentials.Source) !?bool {
        self.selected_source = source;
        if (self.select_result != null) self.active_source = source;
        return self.select_result;
    }

    fn pollSignInTransition(self: *TestAuth, _: std.mem.Allocator) login_flow.SignInTransition {
        const transition = self.sign_in_transition;
        self.sign_in_transition = .none;
        return transition;
    }

    fn pulseSignIn(_: *TestAuth, _: std.mem.Allocator) void {}

    fn popPickerStage(self: *TestAuth, _: std.mem.Allocator) bool {
        self.picker_pop_count += 1;
        return true;
    }

    fn signInEntryActive(self: *const TestAuth) bool {
        return self.sign_in_entry_active;
    }

    fn openSignInPicker(self: *TestAuth, _: std.mem.Allocator) !bool {
        if (self.sign_in_entry_active) return false;
        self.sign_in_entry_active = true;
        self.sign_in_start_count += 1;
        return true;
    }

    fn openSignInPickerFromRoot(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    pub fn startupCredentialPending(self: *const TestAuth) bool {
        return self.startup_pending;
    }

    fn openChatGptSignInPickerFromRoot(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    fn openGrokSignInPickerFromRoot(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    fn openGoogleSignInPickerFromRoot(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    fn openGoogleSignInPickerForProviderSwitch(self: *TestAuth, alloc: std.mem.Allocator) !bool {
        return self.openSignInPicker(alloc);
    }

    fn signInCodeEntryActive(self: *const TestAuth) bool {
        return self.sign_in_code_entry_active;
    }

    fn toggleSignInCodeEntry(self: *TestAuth) bool {
        self.sign_in_code_toggle_count += 1;
        if (!self.sign_in_code_toggle_succeeds) return false;
        self.sign_in_code_entry_active = !self.sign_in_code_entry_active;
        return true;
    }

    fn submitSignInCode(self: *TestAuth, _: std.mem.Allocator) !bool {
        self.sign_in_code_submit_count += 1;
        if (self.sign_in_code_submit_error) |err| return err;
        return self.sign_in_code_submit_succeeds;
    }

    fn deleteSignInCodeByte(_: *TestAuth) bool {
        return true;
    }

    fn appendSignInCodeByte(_: *TestAuth, _: std.mem.Allocator, _: u8) !bool {
        return true;
    }

    fn teamPickerActive(_: *const TestAuth) bool {
        return false;
    }

    fn deleteTeamQueryByte(_: *TestAuth) bool {
        return false;
    }

    fn appendTeamQueryByte(_: *TestAuth, _: std.mem.Allocator, _: u8) !bool {
        return false;
    }

    fn apiKeyEntryActive(self: *const TestAuth) bool {
        return self.api_key_entry_active;
    }

    fn deleteApiKeyByte(_: *TestAuth) bool {
        return false;
    }

    fn appendApiKeyByte(_: *TestAuth, _: std.mem.Allocator, _: u8) !bool {
        return false;
    }

    pub fn pickerView(self: *const TestAuth) auth_runtime.PickerView {
        return .{
            .active = false,
            .available_sources = .empty,
            .selected_choice = null,
            .active_source = null,
            .include_skip = false,
            .api_key_mask_count = if (self.api_key_entry_active) 1 else 0,
        };
    }

    fn beginApiKeySave(self: *TestAuth, _: std.mem.Allocator) auth_runtime.ApiKeySaveStart {
        self.api_key_save_count += 1;
        return .empty;
    }

    fn openTeamPicker(_: *TestAuth, _: std.mem.Allocator, _: *login_flow.TeamSelection) void {}

    fn refreshSelectedCredentialIfNeeded(
        self: *TestAuth,
        _: std.mem.Allocator,
    ) !auth_transition.CredentialChange {
        self.refresh_count += 1;
        if (self.refresh_error) |err| return err;
        if (self.gateway_ready_after_refresh_count == self.refresh_count) self.gateway_ready = true;
        return self.refresh_change;
    }

    fn gatewayCredential(self: *const TestAuth) ?TestGatewayCredential {
        return if (self.gateway_ready) .{ .api_key = "refreshed-key" } else null;
    }

    fn queuedPromptCredential(self: *const TestAuth) ?TestGatewayCredential {
        if (self.gateway_ready) return .{ .api_key = "refreshed-key" };
        return if (self.credential_due) .{ .api_key = "due-key" } else null;
    }

    fn adoptPreparedCredential(
        self: *TestAuth,
        _: std.mem.Allocator,
        _: *credentials.Credential,
    ) auth_transition.CredentialChange {
        return self.refresh_change;
    }

    fn modelCatalogAccess(self: *const TestAuth) credentials.CatalogAccess {
        return if (self.catalog_ready)
            credentials.catalogAccessForCredential(.fx_login, "refreshed-key", "team_123")
        else
            .{ .public_only = .fx_login_team_required };
    }

    fn reconcileAfterFxLoginLogout(self: *TestAuth, _: std.mem.Allocator) !bool {
        self.logout_reconcile_count += 1;
        if (self.logout_reconcile_error) |err| return err;
        return self.logout_changed;
    }

    pub fn reconcileAfterGoogleLogout(self: *TestAuth, _: std.mem.Allocator) !bool {
        self.google_logout_reconcile_count += 1;
        return self.logout_changed;
    }

    pub fn beginRemoteRevocation(self: *TestAuth, target: auth_runtime.RemoteRevocation, _: ?pending_revocation.Lease) bool {
        var owned = target;
        owned.deinit();
        self.remote_revocation_count += 1;
        return true;
    }

    fn refreshSourceInventory(self: *TestAuth, _: std.mem.Allocator) !void {
        self.source_inventory_refresh_count += 1;
    }

    fn openOnboardingPicker(self: *TestAuth, _: std.mem.Allocator) void {
        self.picker_opened = true;
    }

    fn beginSourceInventoryRefresh(
        self: *TestAuth,
        _: std.mem.Allocator,
        action: auth_runtime.InventoryRefreshAction,
    ) auth_runtime.InventoryRefreshStart {
        if (self.inventory_refresh_action != null) return .busy;
        self.source_inventory_refresh_count += 1;
        self.inventory_refresh_action = action;
        return .started;
    }

    fn takeSourceInventoryRefresh(
        self: *TestAuth,
    ) ?auth_runtime.InventoryRefreshResult {
        const action = self.inventory_refresh_action orelse return null;
        self.inventory_refresh_action = null;
        return if (self.inventory_refresh_fails)
            .{ .failed = action }
        else
            .{ .ready = action };
    }

    pub fn recordCredentialFailure(
        self: *TestAuth,
        failure: auth_runtime.CredentialFailure,
        options: struct { notify: bool = true, screen: auth_runtime.NoticeScreen = auth_runtime.main_notice_screen },
    ) bool {
        const same_failure = if (self.credential_failure) |current|
            current.source == failure.source and current.reason == failure.reason
        else
            false;
        if (!same_failure) {
            self.credential_failure = failure;
            self.credential_notice_screens = .{};
        }
        if (!options.notify or self.credential_notice_screens.contains(options.screen)) return false;
        self.credential_notice_screens.add(options.screen);
        return true;
    }

    pub fn credentialFailure(self: *const TestAuth) ?auth_runtime.CredentialFailure {
        return self.credential_failure;
    }

    fn openPickerForProvider(
        self: *TestAuth,
        _: std.mem.Allocator,
        provider: model_provider.ProviderId,
    ) void {
        self.picker_opened = true;
        self.picker_provider = provider;
    }

    fn loadedTeamSelection(self: *TestAuth) ?*TestTeamSelection {
        self.team_selection.teams.items = &self.team_selection.rows;
        return &self.team_selection;
    }

    fn closePicker(self: *TestAuth, _: std.mem.Allocator) void {
        self.picker_closed = true;
    }

    fn signInBrowserUrlAlloc(self: *TestAuth, alloc: std.mem.Allocator) !?[]u8 {
        const url = self.sign_in_url orelse return null;
        return try alloc.dupe(u8, url);
    }
};

const TestGatewayCredential = struct {
    api_key: []const u8,
};

const TestRenderRequests = struct {
    footer_requested: bool = false,

    fn request(self: *TestRenderRequests, _: anytype) void {
        self.footer_requested = true;
    }
};

const LogoutCommandArgs = struct {
    provider: ?model_provider.ProviderId = null,
    disconnect: bool = false,
};

const LogoutCommandFlag = enum { disconnect };
const logout_command_flag_ids = cli_flags.idTable(LogoutCommandFlag, builtin_commands.google_logout_options);

fn parseLogoutCommandArgs(alloc: std.mem.Allocator, raw: []const u8) !LogoutCommandArgs {
    var tokens: std.ArrayList([:0]const u8) = .empty;
    defer {
        for (tokens.items) |tok| alloc.free(tok);
        tokens.deinit(alloc);
    }
    var it = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    while (it.next()) |word| {
        if (tokens.items.len >= 4) return error.InvalidLogoutArgs;
        try tokens.append(alloc, try alloc.dupeSentinel(u8, word, 0));
    }
    var parsed: LogoutCommandArgs = .{};
    var provider_arg: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.google_logout_options, tokens.items);
    while (parser.next() catch return error.InvalidLogoutArgs) |item| switch (item) {
        .positional => |arg| {
            if (provider_arg != null) return error.InvalidLogoutArgs;
            provider_arg = arg;
        },
        .option => |match| switch (logout_command_flag_ids[match.index].?) {
            .disconnect => parsed.disconnect = true,
        },
    };
    if (provider_arg) |name| {
        parsed.provider = provider_catalog.parse(name) orelse return error.InvalidLogoutArgs;
    }
    if (parsed.disconnect and parsed.provider != null and parsed.provider.? != .google) {
        return error.DisconnectNeedsGoogle;
    }
    return parsed;
}

const TestUrlOpener = struct {
    calls: usize = 0,
    succeeds: bool = true,
    error_on_open: bool = false,
    opened_url: [256]u8 = undefined,
    opened_url_len: usize = 0,

    fn opener(self: *TestUrlOpener) host.UrlOpener {
        return .{
            .context = self,
            .open_fn = open,
        };
    }

    fn open(
        raw_context: ?*anyopaque,
        _: std.mem.Allocator,
        url: []const u8,
    ) host.UrlOpenError!bool {
        const self: *TestUrlOpener = @ptrCast(@alignCast(raw_context.?));
        self.calls += 1;
        if (url.len > self.opened_url.len) return error.OutOfMemory;
        @memcpy(self.opened_url[0..url.len], url);
        self.opened_url_len = url.len;
        if (self.error_on_open) return error.OutOfMemory;
        return self.succeeds;
    }

    fn openedUrl(self: *const TestUrlOpener) []const u8 {
        return self.opened_url[0..self.opened_url_len];
    }
};

const TestApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: struct {
        submission: @import("input_submit_runtime.zig").State = .{},
        stream: struct { active: bool = false } = .{},
        worker: struct {
            queued_prompts: usize = 0,

            fn queuedPromptCount(self: @This()) usize {
                return self.queued_prompts;
            }

            fn tryHoldTurnStart(_: @This()) bool {
                return true;
            }

            fn releaseTurnStartHold(_: @This()) void {}
        } = .{},
    } = .{},
    selected_provider: model_provider.ProviderId = .gateway,
    auth: TestAuth = .{},
    input_runtime: @import("../input/runtime.zig").Runtime = .{},
    model_cache: TestModelCache = .{},
    model_cache_warmup_count: usize = 0,
    notice_write_count: usize = 0,
    transcript: std.ArrayList(u8) = .empty,
    test_url_opener: TestUrlOpener = .{},
    preference_write_count: usize = 0,
    last_preference_source: ?credentials.Source = null,
    preference_write_succeeds: bool = true,
    team_catalog_accepted: bool = true,
    team_catalog_failure: ?model_catalog.Failure = null,
    team_catalog_fetches: usize = 0,
    shell: struct {
        render_requests: TestRenderRequests = .{},
    } = .{},

    fn deinit(self: *TestApp) void {
        self.input_runtime.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
    }

    pub fn startModelCacheWarmup(self: *TestApp) void {
        self.model_cache_warmup_count += 1;
    }

    fn writeTranscriptClassified(self: *TestApp, text: []const u8, _: bool, _: anytype) !void {
        try self.transcript.appendSlice(self.alloc, text);
    }

    fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        self.notice_write_count += 1;
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }

    fn flushBeforeBlockingExternalWork(_: *TestApp) !void {}

    fn urlOpener(self: *TestApp) host.UrlOpener {
        return self.test_url_opener.opener();
    }

    pub fn persistCredentialSourcePreference(self: *TestApp, source: credentials.Source) void {
        self.preference_write_count += 1;
        if (self.preference_write_succeeds) self.last_preference_source = source;
    }

    pub fn providerCatalog(self: *TestApp, _: model_provider.ProviderId) ?model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetchTestCatalog };
    }

    fn fetchTestCatalog(raw: ?*anyopaque, _: std.mem.Allocator, _: model_catalog.FetchInput) std.mem.Allocator.Error!model_catalog.ProviderResult {
        const self: *TestApp = @ptrCast(@alignCast(raw.?));
        self.team_catalog_fetches += 1;
        if (!self.team_catalog_accepted) {
            return .{ .failure = self.team_catalog_failure orelse .{ .category = .authentication } };
        }
        var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        errdefer model_catalog.freeModelCatalog(self.alloc, &entries);
        try entries.append(self.alloc, .{
            .id = try self.alloc.dupe(u8, "test/model"),
            .model_type = try self.alloc.dupe(u8, "language"),
        });
        return .{ .catalog = entries };
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const StartupCredentialTestEnv = struct {
    map: std.process.Environ.Map,

    fn install(alloc: std.mem.Allocator, entries: []const [2][]const u8) !*StartupCredentialTestEnv {
        const self = try alloc.create(StartupCredentialTestEnv);
        errdefer alloc.destroy(self);
        self.* = .{ .map = std.process.Environ.Map.init(alloc) };
        errdefer self.map.deinit();
        try self.map.put("FX_DISABLE_KEYCHAIN", "1");
        for (entries) |entry| try self.map.put(entry[0], entry[1]);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *StartupCredentialTestEnv, alloc: std.mem.Allocator) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        alloc.destroy(self);
    }
};

const ConfiguredSwitchApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    auth: auth_runtime.Runtime = .{},
    provider_selection: provider_runtime.Runtime,
    main_agent: struct {
        submission: @import("input_submit_runtime.zig").State = .{},
        stream: struct { active: bool = false } = .{},
        worker: struct {
            queued: usize = 0,

            fn queuedPromptCount(self: @This()) usize {
                return self.queued;
            }
        } = .{},
    } = .{},
    model_cache: struct {
        models_path: []const u8 = "/models",
        resets: usize = 0,

        fn reset(self: *@This()) void {
            self.resets += 1;
        }

        fn resetForProviderChange(self: *@This()) void {
            self.resets += 1;
        }
    } = .{},
    shell: struct { render_requests: TestRenderRequests = .{} } = .{},
    transcript: std.ArrayList(u8) = .empty,
    prompt_retries: usize = 0,
    prompt_resumes: usize = 0,

    fn deinit(self: *ConfiguredSwitchApp) void {
        self.auth.deinit(self.alloc);
        self.provider_selection.deinit();
        self.transcript.deinit(self.alloc);
    }

    fn writeDomainNotice(self: *ConfiguredSwitchApp, notice: types.SemanticNotice, _: bool) !void {
        try self.transcript.appendSlice(self.alloc, notice.body);
        try self.transcript.append(self.alloc, '\n');
    }

    fn flushBeforeBlockingExternalWork(_: *ConfiguredSwitchApp) !void {}

    fn urlOpener(_: *ConfiguredSwitchApp) host.UrlOpener {
        return host.unavailable_url_opener;
    }

    pub fn startModelCacheWarmup(_: *ConfiguredSwitchApp) void {}

    pub fn providerCatalog(_: *ConfiguredSwitchApp, _: model_provider.ProviderId) ?model_catalog.Provider {
        return null;
    }

    pub fn requestPromptRetryAfterAuth(self: *ConfiguredSwitchApp, _: anytype) void {
        self.prompt_retries += 1;
    }

    pub fn resumePromptAfterAuth(self: *ConfiguredSwitchApp, _: anytype) !void {
        self.prompt_resumes += 1;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};
