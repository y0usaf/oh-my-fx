const std = @import("std");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const agents = @import("../agents/agents.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const configured_provider = @import("../config/configured_provider.zig");
const credentials = @import("../auth/credentials.zig");
const mod_manifest = @import("../mods/manifest.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const provider_picker_catalog = @import("../auth/provider_picker_catalog.zig");
const model_provider = @import("../config/model_provider.zig");
const picker_state = @import("../input/picker_state.zig");
const list_window = @import("../shared/list_window.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const provider_runtime = @import("provider_runtime.zig");

const ProviderPickerStage = picker_state.ProviderPickerStage;
const max_options = provider_picker_catalog.max_column_options;
const max_configured_annotation_bytes = "mod ".len + mod_manifest.max_name_bytes + " · current".len;

const ProviderRow = union(enum) {
    builtin: model_provider.ProviderId,
    configured: usize,
};

pub const ColumnBuffer = struct {
    labels: [max_options][]const u8 = undefined,
    annotations: [max_options][]const u8 = undefined,
    provider_rows: [max_options]ProviderRow = undefined,
    count: usize = 0,
    field: [provider_picker_catalog.max_key_field_bytes]u8 = undefined,
    configured_annotations: [configured_provider.max_providers][max_configured_annotation_bytes]u8 = undefined,
};

pub fn supported(comptime App: type) bool {
    return runtime_profile.allows(App, .native_auth) and
        @hasField(App, "input_runtime") and
        @hasField(App, "auth") and
        provider_runtime.supported(App);
}

const ColumnStatus = enum {
    checking_credentials,
    loading_teams,

    fn label(self: ColumnStatus) []const u8 {
        return switch (self) {
            .checking_credentials => "checking credentials...",
            .loading_teams => auth_runtime.team_list_loading_label,
        };
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};

        fn columnStatus(app: *App) ?ColumnStatus {
            if (app.auth.sourceInventoryRefreshActive()) return .checking_credentials;
            if (comptime @hasDecl(@TypeOf(app.auth), "teamListLoading")) {
                if (app.auth.teamListLoading()) return .loading_teams;
            }
            return null;
        }
        pub fn columnOptions(
            app: *App,
            query: picker_state.ProviderPickerQuery,
            column: *ColumnBuffer,
        ) usize {
            column.count = 0;
            if (comptime !supported(App)) return 0;
            if (columnStatus(app)) |status| {
                column.labels[0] = status.label();
                column.annotations[0] = "";
                column.count = 1;
                return column.count;
            }
            const active_provider = provider_runtime.provider(app);
            var count: usize = 0;
            switch (query.stage) {
                .provider => {
                    var slugs: [provider_picker_catalog.max_provider_options][]const u8 = undefined;
                    count = provider_picker_catalog.providerOptions(&slugs);
                    for (slugs[0..count], 0..) |slug, i| {
                        column.labels[i] = slug;
                        const id = provider_catalog.parse(slug) orelse .gateway;
                        column.provider_rows[i] = .{ .builtin = id };
                        const is_current = id.eql(active_provider) and
                            model_provider.authorizesCredential(id, app.auth.credentialSource());
                        column.annotations[i] = providerAnnotation(id, is_current, app.auth.credentialSource());
                    }
                    if (comptime @hasField(App, "provider_selection")) {
                        for (app.provider_selection.definitions.definitions, 0..) |definition, def_index| {
                            if (count >= max_options or def_index >= column.configured_annotations.len) break;
                            column.labels[count] = definition.id;
                            column.provider_rows[count] = .{ .configured = def_index };
                            const is_current = active_provider == .configured and
                                std.mem.eql(u8, active_provider.label(), definition.id);
                            column.annotations[count] = configuredProviderAnnotation(
                                &column.configured_annotations[def_index],
                                definition.mod_name,
                                is_current,
                            );
                            count += 1;
                        }
                    }
                },
                .method => {
                    const pending = app.input_runtime.picker.provider_picker_pending_provider.items;
                    const provider = provider_catalog.parse(pending) orelse return 0;
                    const active_source = app.auth.credentialSource();
                    const view = app.auth.pickerView();
                    const methods = provider_picker_catalog.providerMethods(provider);
                    for (methods, 0..) |method, i| {
                        column.labels[i] = provider_picker_catalog.methodSlug(method);
                        const in_use = provider.eql(active_provider) and
                            if (active_source) |source| provider_picker_catalog.methodMatchesSource(method, source) else false;
                        column.annotations[i] = methodAnnotation(provider, method, in_use, view);
                    }
                    count = methods.len;
                },
                .key_source => {
                    const view = app.auth.pickerView();
                    const active = if (active_provider == .gateway) app.auth.credentialSource() else null;
                    inline for (@typeInfo(provider_picker_catalog.KeySource).@"enum".field_names) |field_name| {
                        const key_source = @field(provider_picker_catalog.KeySource, field_name);
                        const credential = provider_picker_catalog.keySourceCredential(key_source);
                        const detected = if (credential) |value| view.available_sources.contains(value) else true;
                        if (detected) {
                            column.labels[count] = provider_picker_catalog.keySourceSlug(key_source);
                            column.annotations[count] = provider_picker_catalog.keySourceAnnotation(
                                key_source,
                                credential != null and credential == active,
                            );
                            count += 1;
                        }
                    }
                },
                .api_key => {
                    column.labels[0] = if (app.auth.apiKeySaveInFlight())
                        "saving the key..."
                    else
                        provider_picker_catalog.writeKeyField(&column.field, app.auth.apiKeyMaskCount());
                    column.annotations[0] = "";
                    column.count = 1;
                    return 1;
                },
                .team => {
                    const selection = app.auth.loadedTeamSelection() orelse return 0;
                    const oauth_inference_active = active_provider == .gateway and
                        app.auth.credentialSource() == .fx_login;
                    const current = if (oauth_inference_active) selection.currentTeam() else null;
                    for (selection.teams.items) |team| {
                        if (count >= provider_picker_catalog.max_team_options) break;
                        column.labels[count] = team.slug;
                        const is_current = if (current) |slug|
                            std.mem.eql(u8, slug, team.slug) or std.mem.eql(u8, slug, team.id)
                        else
                            false;
                        const mark = team_readiness.rowMark(team.state);
                        column.annotations[count] = if (mark.len > 0) mark else if (is_current) "current" else "";
                        count += 1;
                    }
                },
            }
            column.count = if (query.stage == .provider)
                picker_state.filterAnnotatedLabelRows(
                    ProviderRow,
                    query.query,
                    &column.labels,
                    &column.annotations,
                    &column.provider_rows,
                    count,
                )
            else
                picker_state.filterAnnotatedLabels(
                    query.query,
                    &column.labels,
                    &column.annotations,
                    count,
                );
            return column.count;
        }

        pub fn selectedDetailLines(
            app: *App,
            query: picker_state.ProviderPickerQuery,
            column: *const ColumnBuffer,
            selected_index: usize,
        ) []const []const u8 {
            if (comptime !supported(App)) return &.{};
            if (query.stage != .method or column.count == 0) return &.{};
            const pending = app.input_runtime.picker.provider_picker_pending_provider.items;
            const provider = provider_catalog.parse(pending) orelse return &.{};
            const selected_label = column.labels[selected_index % column.count];
            return app.auth.pickerView().methodDetailLines(provider, selected_label);
        }

        pub fn hasQuery(app: *App) bool {
            if (comptime !supported(App)) return false;
            return app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) != null;
        }

        pub fn navigate(app: *App, delta: i32, rows: u16) void {
            if (comptime !supported(App)) return;
            if (!hasQuery(app)) return;
            if (columnStatus(app)) |status| {
                debug_trace.logf("provider", "provider picker ignored navigate reason={t}", .{status});
                return;
            }
            const query = app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) orelse return;
            var column: ColumnBuffer = .{};
            const count = columnOptions(app, query, &column);
            const picker = &app.input_runtime.picker;
            switch (query.stage) {
                .provider => list_window.advanceSelectionWithin(&picker.provider_column_index, &picker.provider_column_window_start, count, delta, rows),
                .method => list_window.advanceSelectionWithin(&picker.method_column_index, &picker.method_column_window_start, count, delta, rows),
                .team => list_window.advanceSelectionWithin(&picker.team_column_index, &picker.team_column_window_start, count, delta, rows),
                .key_source => list_window.advanceSelectionWithin(&picker.key_source_column_index, &picker.key_source_column_window_start, count, delta, rows),
                .api_key => {},
            }
        }

        pub fn autocomplete(app: *App) !void {
            if (comptime !supported(App)) return;
            if (!hasQuery(app)) return;
            if (columnStatus(app)) |status| {
                debug_trace.logf("provider", "provider picker ignored tab reason={t}", .{status});
                return;
            }
            const query = app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) orelse return;
            const stage = query.stage;
            if (stage == .api_key) return;
            var column: ColumnBuffer = .{};
            _ = columnOptions(app, query, &column);
            const picked = selectedIndex(app, query, &column) orelse return;
            const selected = column.labels[picked];

            const picker = &app.input_runtime.picker;
            const prefix = try app.alloc.dupe(u8, query.prefix);
            defer app.alloc.free(prefix);
            const provider_slug = try app.alloc.dupe(u8, picker.provider_picker_pending_provider.items);
            defer app.alloc.free(provider_slug);
            const method_slug = try app.alloc.dupe(u8, picker.provider_picker_pending_method.items);
            defer app.alloc.free(method_slug);

            switch (stage) {
                .provider => {
                    try setComposerText(app, "{s}{s}", .{ prefix, selected });
                    const row = column.provider_rows[picked];
                    switch (row) {
                        .builtin => {},
                        .configured => highlightProviderRow(app, row),
                    }
                },
                .method => {
                    try setComposerText(app, "{s}{s} {s}", .{ prefix, provider_slug, selected });
                    try picker.beginProviderPickerFlow(app.alloc, provider_slug, "", .method);
                },
                .team, .key_source => {
                    try setComposerText(app, "{s}{s} {s} {s}", .{ prefix, provider_slug, method_slug, selected });
                    try picker.beginProviderPickerFlow(app.alloc, provider_slug, method_slug, stage);
                },
                .api_key => unreachable,
            }
            app.shell.render_requests.request(.footer);
        }

        const SpaceAction = enum { types, consumed, submits };

        fn spaceAction(app: *App) SpaceAction {
            if (comptime !supported(App)) return .types;
            if (columnStatus(app) != null) return .types;
            if (!hasQuery(app)) return .types;
            const query = app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) orelse return .types;
            if (app.input_runtime.edit_state.cursor != app.input_runtime.edit_state.input.items.len) return .types;
            if (std.mem.trim(u8, query.query, " \t").len == 0) return .types;

            var column: ColumnBuffer = .{};
            _ = columnOptions(app, query, &column);
            const index = typedIndex(app, query, &column) orelse return .types;
            switch (query.stage) {
                .provider => switch (column.provider_rows[index]) {
                    .configured => {
                        debug_trace.logf("provider", "provider picker ignored space reason=connection_row", .{});
                        return .consumed;
                    },
                    .builtin => if (!providerRowOpensMethods(column.provider_rows[index])) return .types,
                },
                .method => {
                    if (provider_picker_catalog.parseMethod(column.labels[index]) != .api_key) return .types;
                },
                .team, .key_source, .api_key => return .types,
            }
            return .submits;
        }

        pub fn advanceOnSpace(app: *App) !bool {
            return switch (spaceAction(app)) {
                .types => false,
                .consumed => true,
                .submits => try submit(app),
            };
        }

        pub fn submit(app: *App) !bool {
            if (comptime !supported(App)) return false;
            if (!hasQuery(app)) return false;
            if (columnStatus(app)) |status| {
                debug_trace.logf("provider", "provider picker ignored enter reason={t}", .{status});
                return true;
            }
            const query = app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) orelse return false;
            var column: ColumnBuffer = .{};
            _ = columnOptions(app, query, &column);
            const picked = selectedIndex(app, query, &column) orelse return false;
            const selected = column.labels[picked];

            switch (query.stage) {
                .provider => switch (column.provider_rows[picked]) {
                    .builtin => |provider| {
                        if (provider_picker_catalog.providerMethods(provider).len == 0) {
                            try commit(app, .{ .provider = provider });
                            return true;
                        }
                        const slug = provider_catalog.find(provider).slug;
                        try setComposerText(app, "{s}{s} ", .{ query.prefix, slug });
                        try app.input_runtime.picker.beginProviderPickerFlow(app.alloc, slug, "", .method);
                        app.shell.render_requests.request(.footer);
                        return true;
                    },
                    .configured => |definition_index| return try submitConfiguredProvider(app, definition_index),
                },
                .method => {
                    const method = provider_picker_catalog.parseMethod(selected) orelse return false;
                    try app.auth.refreshSourceInventory(app.alloc);
                    const provider = provider_catalog.parse(
                        app.input_runtime.picker.provider_picker_pending_provider.items,
                    ) orelse .gateway;
                    if (method == .plan) {
                        const view = app.auth.pickerView();
                        if (view.available_sources.contains(.google_subscription)) {
                            if (try commitGooglePlanSource(app, agents.screenAgentOf(app))) return true;
                        }
                        app.input_runtime.picker.clearProviderPickerFlow();
                        app.input_runtime.inputResetState().clearCurrent(app.alloc);
                        try app_auth_runtime.Runtime(App).beginGoogleSignInForProviderPicker(app, agents.screenAgentOf(app));
                        app.shell.render_requests.request(.footer);
                        return true;
                    }
                    if (method == .api_key) {
                        if (provider == .google) {
                            try openKeyStageForProvider(app, query.prefix, .api_key, .google);
                            return true;
                        }
                        const view = app.auth.pickerView();
                        if (view.available_sources.contains(.ai_gateway_api_key) or
                            view.available_sources.contains(.stored_key))
                        {
                            try openKeyStage(app, query.prefix, .key_source);
                            return true;
                        }
                        try openKeyStage(app, query.prefix, .api_key);
                        return true;
                    }
                    const teams = (try app_auth_runtime.Runtime(App).beginTeamsForProviderPicker(app)) orelse {
                        app.shell.render_requests.request(.footer);
                        return true;
                    };
                    try continueOauthChoice(app, query.prefix, provider, teams);
                    return true;
                },
                .key_source => {
                    const key_source = provider_picker_catalog.parseKeySource(selected) orelse return false;
                    const pending_provider = provider_catalog.parse(
                        app.input_runtime.picker.provider_picker_pending_provider.items,
                    ) orelse .gateway;
                    if (provider_picker_catalog.keySourceCredential(key_source)) |credential| {
                        try commitSource(app, agents.screenAgentOf(app), credential, pending_provider);
                    } else {
                        try openKeyStage(app, query.prefix, .api_key);
                    }
                    return true;
                },
                .api_key => return false,
                .team => {
                    const index = teamIndex(app, selected) orelse return false;
                    const provider = provider_catalog.parse(
                        app.input_runtime.picker.provider_picker_pending_provider.items,
                    ) orelse .gateway;
                    try commitTeam(app, agents.screenAgentOf(app), index, provider);
                    return true;
                },
            }
        }

        pub fn openGoogleApiKeyPrompt(app: *App) !void {
            if (comptime !supported(App)) return;
            const provider_slug = provider_catalog.find(.google).slug;
            const method_slug = provider_picker_catalog.methodSlug(.api_key);
            try setComposerText(app, "{s}{s} {s} ", .{ picker_state.provider_prefix, provider_slug, method_slug });
            try app.input_runtime.picker.beginProviderPickerFlow(app.alloc, provider_slug, method_slug, .api_key);
            app.auth.openGoogleApiKeyPickerInline(app.alloc);
            app.shell.render_requests.request(.footer);
        }

        fn openKeyStage(app: *App, prefix: []const u8, stage: ProviderPickerStage) !void {
            try openKeyStageForProvider(app, prefix, stage, .gateway);
        }

        fn openKeyStageForProvider(
            app: *App,
            prefix: []const u8,
            stage: ProviderPickerStage,
            target: auth_runtime.ApiKeyTarget,
        ) !void {
            const provider_slug = try app.alloc.dupe(u8, app.input_runtime.picker.provider_picker_pending_provider.items);
            defer app.alloc.free(provider_slug);
            const method_slug = provider_picker_catalog.methodSlug(.api_key);
            const stable_prefix = try app.alloc.dupe(u8, prefix);
            defer app.alloc.free(stable_prefix);

            try setComposerText(app, "{s}{s} {s} ", .{ stable_prefix, provider_slug, method_slug });
            try app.input_runtime.picker.beginProviderPickerFlow(app.alloc, provider_slug, method_slug, stage);
            if (stage == .api_key) {
                switch (target) {
                    .gateway => app.auth.openApiKeyPickerInline(app.alloc),
                    .google => app.auth.openGoogleApiKeyPickerInline(app.alloc),
                }
            }
            app.shell.render_requests.request(.footer);
        }

        pub fn stepBack(app: *App) !bool {
            if (comptime !supported(App)) return false;
            if (!hasQuery(app)) return false;
            const query = app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) orelse return false;
            if (query.stage == .provider) return false;

            const picker = &app.input_runtime.picker;
            const prefix = try app.alloc.dupe(u8, query.prefix);
            defer app.alloc.free(prefix);
            const provider_slug = try app.alloc.dupe(u8, picker.provider_picker_pending_provider.items);
            defer app.alloc.free(provider_slug);

            switch (query.stage) {
                .provider => return false,
                .api_key => return false,
                .method => {
                    try setComposerText(app, "{s}", .{prefix});
                    picker.clearProviderPickerFlow();
                    syncProviderSelection(app, provider_slug);
                },
                .team, .key_source => {
                    const method_slug = try app.alloc.dupe(u8, picker.provider_picker_pending_method.items);
                    defer app.alloc.free(method_slug);
                    try setComposerText(app, "{s}{s} ", .{ prefix, provider_slug });
                    try picker.beginProviderPickerFlow(app.alloc, provider_slug, "", .method);
                    syncMethodSelection(app, provider_slug, method_slug);
                },
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn abandon(app: *App) void {
            if (comptime !supported(App)) return;
            app.auth.releaseLoadedTeamSelection(app.alloc);
            if (app.input_runtime.picker.provider_picker_stage == .provider) return;
            app.auth.cancelInlineApiKeyEntry(app.alloc);
            app.input_runtime.picker.clearProviderPickerFlow();
        }

        pub fn closeKeyColumn(app: *App) void {
            if (comptime !supported(App)) return;
            if (app.input_runtime.picker.provider_picker_stage != .api_key) return;
            if (app.auth.apiKeyInlineActive()) return;
            if (app.auth.apiKeySaveInFlight()) return;
            app.input_runtime.picker.clearProviderPickerFlow();
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            app.shell.render_requests.request(.footer);
        }

        fn submitConfiguredProvider(app: *App, definition_index: usize) !bool {
            if (comptime !@hasField(App, "provider_selection")) return false;
            const definitions = app.provider_selection.definitions;
            if (definition_index >= definitions.definitions.len) return false;
            const definition = definitions.definitions[definition_index];
            const raw_id = model_provider.parse(definition.id) orelse return false;
            const bound = raw_id.bind(definitions) catch return false;
            try commit(app, .{ .provider = bound });
            return true;
        }

        fn commit(app: *App, choice: auth_runtime.Choice) !void {
            app.input_runtime.picker.clearProviderPickerFlow();
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            try app_auth_runtime.Runtime(App).applyPickerChoice(app, agents.screenAgentOf(app), choice);
            app.shell.render_requests.request(.footer);
        }

        pub fn collectProviderPickerTeams(app: *App) !void {
            if (comptime !supported(App)) return;
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeTeamList")) return;
            const loaded = app.auth.takeTeamList(.provider_picker) orelse return;
            const active = app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state);
            const query = if (active) |value| if (value.stage == .method) value else null else null;
            if (query == null) {
                debug_trace.logf("provider", "team list dropped reason=picker_moved", .{});
                var dropped = loaded;
                if (dropped) |*selection| selection.deinit(app.alloc) else |_| {}
                if (active != null) app.shell.render_requests.request(.footer);
                return;
            }
            const provider = provider_catalog.parse(
                app.input_runtime.picker.provider_picker_pending_provider.items,
            ) orelse .gateway;
            const teams = try app_auth_runtime.Runtime(App).finishTeamsForProviderPicker(app, loaded);
            try continueOauthChoice(app, query.?.prefix, provider, teams);
        }

        fn continueOauthChoice(
            app: *App,
            query_prefix: []const u8,
            provider: model_provider.ProviderId,
            teams: app_auth_runtime.Runtime(App).TeamColumn,
        ) !void {
            const prefix = try app.alloc.dupe(u8, query_prefix);
            defer app.alloc.free(prefix);
            const provider_slug = try app.alloc.dupe(u8, app.input_runtime.picker.provider_picker_pending_provider.items);
            defer app.alloc.free(provider_slug);

            switch (teams) {
                .ready => {},
                .needs_sign_in, .blocked => {
                    if (ambientOauthSource(app)) |source| {
                        try commitSource(app, agents.screenAgentOf(app), source, provider);
                        return;
                    }
                    if (teams == .blocked) return;
                    app.input_runtime.picker.clearProviderPickerFlow();
                    app.input_runtime.inputResetState().clearCurrent(app.alloc);
                    try app_auth_runtime.Runtime(App).beginSignInForProviderPicker(app, agents.screenAgentOf(app));
                    app.shell.render_requests.request(.footer);
                    return;
                },
                .unavailable => {
                    try commitSource(app, agents.screenAgentOf(app), .fx_login, provider);
                    return;
                },
            }
            const method_slug = provider_picker_catalog.methodSlug(.oauth);
            try setComposerText(app, "{s}{s} {s} ", .{ prefix, provider_slug, method_slug });
            try app.input_runtime.picker.beginProviderPickerFlow(app.alloc, provider_slug, method_slug, .team);
            selectCurrentTeam(app);
            app.shell.render_requests.request(.footer);
        }

        fn ambientOauthSource(app: *App) ?credentials.Source {
            const view = app.auth.pickerView();
            if (!view.available_sources.contains(.vercel_oidc_token)) return null;
            if (app.auth.credentialSource() == .vercel_oidc_token) return null;
            return .vercel_oidc_token;
        }

        fn commitGooglePlanSource(app: *App, agent: *AppAgent) !bool {
            app.input_runtime.picker.clearProviderPickerFlow();
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            const auth_rt = app_auth_runtime.Runtime(App);
            const switched = auth_rt.applySourceChoice(app, agent, .google_subscription) catch |err| switch (err) {
                error.GoogleSignInRequired => return false,
                else => return err,
            };
            if (!switched) return false;
            if (!provider_runtime.providerOf(app, agent).eql(.google)) {
                try auth_rt.applyPickerChoice(app, agent, .{ .provider = .google });
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn commitSource(app: *App, agent: *AppAgent, source: credentials.Source, provider: model_provider.ProviderId) !void {
            app.input_runtime.picker.clearProviderPickerFlow();
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            const auth_rt = app_auth_runtime.Runtime(App);
            if (try auth_rt.applySourceChoice(app, agent, source)) {
                if (!provider_runtime.providerOf(app, agent).eql(provider)) {
                    try auth_rt.applyPickerChoice(app, agent, .{ .provider = provider });
                }
            }
            app.shell.render_requests.request(.footer);
        }

        fn commitTeam(app: *App, agent: *AppAgent, index: usize, provider: model_provider.ProviderId) !void {
            const auth_rt = app_auth_runtime.Runtime(App);
            if (auth_rt.teamPickPlan(app, index) != .show_refusal) {
                app.input_runtime.picker.clearProviderPickerFlow();
                app.input_runtime.inputResetState().clearCurrent(app.alloc);
            }
            if (try auth_rt.chooseTeam(app, agent, index) == .switched) {
                if (!provider_runtime.providerOf(app, agent).eql(provider)) {
                    try auth_rt.applyPickerChoice(app, agent, .{ .provider = provider });
                }
            }
            app.shell.render_requests.request(.footer);
        }

        fn highlightProviderRow(app: *App, row: ProviderRow) void {
            const query = app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state) orelse return;
            if (query.stage != .provider) return;
            var column: ColumnBuffer = .{};
            const count = columnOptions(app, query, &column);
            for (column.provider_rows[0..count], 0..) |candidate, index| {
                if (!std.meta.eql(candidate, row)) continue;
                pinProviderHighlight(app, index, count);
                return;
            }
        }

        fn pinProviderHighlight(app: *App, index: usize, count: usize) void {
            const picker = &app.input_runtime.picker;
            picker.provider_column_index = index;
            picker.provider_column_window_start = list_window.updateEdgeStart(
                0,
                count,
                index,
                list_window.default_max_picker_rows,
            );
        }

        fn selectedIndex(
            app: *App,
            query: picker_state.ProviderPickerQuery,
            column: *const ColumnBuffer,
        ) ?usize {
            if (column.count == 0) return null;
            return typedIndex(app, query, column) orelse currentIndex(app, query.stage) % column.count;
        }

        fn typedIndex(
            app: *App,
            query: picker_state.ProviderPickerQuery,
            column: *const ColumnBuffer,
        ) ?usize {
            if (column.count == 0) return null;
            const highlighted = currentIndex(app, query.stage) % column.count;
            if (typedLabelMatches(query.query, column.labels[highlighted])) return highlighted;
            return exactIndex(query.query, column);
        }

        fn currentIndex(app: *App, stage: ProviderPickerStage) usize {
            const picker = &app.input_runtime.picker;
            return switch (stage) {
                .provider => picker.provider_column_index,
                .method => picker.method_column_index,
                .team => picker.team_column_index,
                .key_source => picker.key_source_column_index,
                .api_key => 0,
            };
        }

        fn teamIndex(app: *App, slug: []const u8) ?usize {
            const selection = app.auth.loadedTeamSelection() orelse return null;
            for (selection.teams.items, 0..) |team, index| {
                if (std.mem.eql(u8, team.slug, slug)) return index;
            }
            return null;
        }

        fn selectCurrentTeam(app: *App) void {
            const picker = &app.input_runtime.picker;
            picker.team_column_index = 0;
            picker.team_column_window_start = 0;

            const selection = app.auth.loadedTeamSelection() orelse return;
            const shown = selection.teams.items[0..@min(selection.teams.items.len, provider_picker_catalog.max_team_options)];
            const saved = if (savedTeamIndex(selection)) |found| (if (found < shown.len) found else null) else null;
            const index = team_readiness.defaultIndex(shown, saved);
            if (index >= shown.len) return;
            picker.team_column_index = index;
            picker.team_column_window_start = list_window.updateEdgeStart(
                0,
                shown.len,
                index,
                list_window.default_max_picker_rows,
            );
        }

        fn savedTeamIndex(selection: anytype) ?usize {
            const current = selection.currentTeam() orelse return null;
            for (selection.teams.items, 0..) |team, index| {
                if (std.mem.eql(u8, current, team.slug) or std.mem.eql(u8, current, team.id)) return index;
            }
            return null;
        }

        fn syncMethodSelection(app: *App, provider_slug: []const u8, method_slug: []const u8) void {
            const provider = provider_catalog.parse(provider_slug) orelse return;
            for (provider_picker_catalog.providerMethods(provider), 0..) |method, index| {
                if (!std.mem.eql(u8, provider_picker_catalog.methodSlug(method), method_slug)) continue;
                app.input_runtime.picker.method_column_index = index;
                return;
            }
        }

        fn syncProviderSelection(app: *App, slug: []const u8) void {
            var slugs: [provider_picker_catalog.max_provider_options][]const u8 = undefined;
            const count = provider_picker_catalog.providerOptions(&slugs);
            for (slugs[0..count], 0..) |candidate, index| {
                if (!std.mem.eql(u8, candidate, slug)) continue;
                pinProviderHighlight(app, index, count);
                return;
            }
        }

        fn setComposerText(app: *App, comptime fmt: []const u8, args: anytype) !void {
            const text = try app.alloc.print(fmt, args);
            defer app.alloc.free(text);
            try app.input_runtime.textReplacementState().replace(app.alloc, text);
        }
    };
}

fn providerAnnotation(
    id: model_provider.ProviderId,
    is_current: bool,
    active_source: ?credentials.Source,
) []const u8 {
    if (!is_current) return "";
    if (id == .google) {
        return if (active_source == .google_subscription)
            "Google AI Ultra plan · current"
        else
            "Gemini API key · current";
    }
    return "current";
}

fn configuredProviderAnnotation(
    buf: *[max_configured_annotation_bytes]u8,
    mod_name: ?[]const u8,
    is_current: bool,
) []const u8 {
    if (mod_name) |name| {
        var writer = std.Io.Writer.fixed(buf);
        const printed = if (is_current)
            writer.print("mod {s} · current", .{name})
        else
            writer.print("mod {s}", .{name});
        printed catch return if (is_current) "mod · current" else "mod";
        return writer.buffered();
    }
    return if (is_current) "settings · current" else "settings";
}

fn methodAnnotation(
    provider: model_provider.ProviderId,
    method: provider_picker_catalog.Method,
    in_use: bool,
    view: auth_runtime.PickerView,
) []const u8 {
    if (provider == .google) {
        return switch (method) {
            .plan => if (in_use) view.googlePlanCurrentLabel() else view.googlePlanLabel(),
            .api_key => if (in_use) "Gemini API key · current" else "Gemini API key",
            .oauth => "",
        };
    }
    return if (in_use) "current" else "";
}

fn typedLabelMatches(raw_query: []const u8, label: []const u8) bool {
    const query = std.mem.trim(u8, raw_query, " \t");
    return query.len > 0 and std.ascii.eqlIgnoreCase(label, query);
}

fn exactIndex(raw_query: []const u8, column: *const ColumnBuffer) ?usize {
    for (column.labels[0..column.count], 0..) |candidate, index| {
        if (typedLabelMatches(raw_query, candidate)) return index;
    }
    return null;
}

fn providerRowOpensMethods(row: ProviderRow) bool {
    return switch (row) {
        .builtin => |id| provider_picker_catalog.providerMethods(id).len > 0,
        .configured => false,
    };
}

const core_input_runtime = @import("../input/runtime.zig");
const ColumnTestApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    provider_selection: provider_runtime.Runtime,
    auth: TestAuth = .{},
    shell: struct {
        render_requests: struct {
            fn request(_: *@This(), _: enum { footer }) void {}
        } = .{},
    } = .{},

    const TestAuth = struct {
        source: ?credentials.Source = null,
        mask_count: usize = 0,
        save_in_flight: bool = false,
        inventory_refresh_active: bool = false,
        team_list_loading: bool = false,
        available: auth_runtime.SourceSet = .empty,
        google_plan_label: []const u8 = "",
        google_plan_current_label: []const u8 = "",

        fn sourceInventoryRefreshActive(self: *const TestAuth) bool {
            return self.inventory_refresh_active;
        }

        pub fn teamListLoading(self: *const TestAuth) bool {
            return self.team_list_loading;
        }

        fn credentialSource(self: *const TestAuth) ?credentials.Source {
            return self.source;
        }

        fn pickerView(self: *const TestAuth) auth_runtime.PickerView {
            return .{
                .active = false,
                .available_sources = self.available,
                .selected_choice = null,
                .active_source = self.source,
                .include_skip = false,
                .google_plan_label = self.google_plan_label,
                .google_plan_current_label = self.google_plan_current_label,
            };
        }

        fn apiKeyMaskCount(self: *const TestAuth) usize {
            return self.mask_count;
        }

        fn apiKeyInlineActive(_: *const TestAuth) bool {
            return true;
        }

        fn apiKeySaveInFlight(self: *const TestAuth) bool {
            return self.save_in_flight;
        }

        fn loadedTeamSelection(_: *TestAuth) ?*@import("../auth/login_flow.zig").TeamSelection {
            return null;
        }
    };

    fn init(alloc: std.mem.Allocator) ColumnTestApp {
        return .{ .alloc = alloc, .provider_selection = .{ .alloc = alloc } };
    }

    fn deinit(self: *ColumnTestApp) void {
        self.input_runtime.deinit(self.alloc);
        self.provider_selection.deinit();
    }
};
