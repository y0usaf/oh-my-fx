const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("../auth/credentials.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const token_pass_memory = @import("../gateway/token_pass_memory.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const output_contracts = @import("../output/output_contracts.zig");
const provider_runtime = @import("provider_runtime.zig");
const session_commands = @import("../session/session_commands.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");

const Allocator = std.mem.Allocator;
const State = token_pass_check.State;
const Readiness = token_pass_check.Readiness;
const first_prompt_wait_ms = token_pass_check.first_prompt_wait_ms;
const name = token_pass_check.name;
const answerOf = token_pass_check.answerOf;
const saveAnswer = token_pass_check.saveAnswer;
const answerLabel = token_pass_check.answerLabel;

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};

        pub fn start(app: *App) void {
            if (comptime builtin.single_threaded or !@hasField(App, "token_pass_check")) return;
            if (!gatewayInUse(app)) return;
            const credential = app.auth.queuedPromptCredential() orelse return;
            if (credentials.sourceRefreshable(credential.source) and app.auth.credentialNeedsRefresh()) {
                debug_trace.logf("token_pass", "check deferred reason=credential_refresh_required", .{});
                return;
            }
            const named = name(app.alloc, credential.source, credential.api_key, credential.account orelse app.auth.accountId(), credential.gateway_team) orelse return;
            const state = &app.token_pass_check;
            if (state.asked) |asked| if (std.mem.eql(u8, &asked, &named.asked)) {
                const has_pass = state.answer == .has_pass;
                if ((app.model_cache.tokenPassStatus() == .active) != has_pass) app.model_cache.adoptSavedTokenPass(state.answer);
                return;
            };

            if (state.lookup.task != null) debug_trace.logf("token_pass", "check dropped reason=credential_changed", .{});
            state.lookup.deinit();
            state.asked = named.asked;
            state.saved_as = named.saved_as;
            state.started_ms = null;
            state.heard = false;
            const saved: ?token_pass.Answer = if (io_mod.homeDir()) |home|
                if (named.saved_as) |id| token_pass_memory.load(app.alloc, home, &id) else null
            else
                null;
            state.had_saved = saved != null;
            state.answer = saved;
            app.model_cache.adoptSavedTokenPass(saved);
            applyStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model not applied source=saved err={s}", .{@errorName(err)});
            };

            const input: gateway_provider.CreditsLookupInput = .{
                .credential = credential.api_key,
                .credential_source = credential.source,
                .tenant = credential.gateway_team,
            };
            _ = state.lookup.start(gatewayCredits(app), input, null, 0) catch |err| {
                debug_trace.logf("token_pass", "check start failed err={s}", .{@errorName(err)});
                settleStart(app);
                return;
            };
            state.started_ms = io_mod.awakeMilliTimestamp();
            debug_trace.logf("token_pass", "check started saved={s}", .{answerLabel(saved)});
        }

        pub fn collect(app: *App) !bool {
            if (comptime !@hasField(App, "token_pass_check")) return false;
            const state = &app.token_pass_check;
            var result = state.lookup.take() orelse return false;
            defer result.deinit();
            state.started_ms = null;
            const answer = answerOf(result.snapshot);
            if (answer) |fresh| record(app, fresh, "credits_check");
            debug_trace.logf("token_pass", "check answered answer={s}", .{answerLabel(answer)});
            try applyStartModel(app);
            try noteStartModel(app);
            if (answer != null) settleStart(app);
            return true;
        }

        fn gatewayInUse(app: *App) bool {
            const first_on_gateway = app_agents_runtime.Runtime(App).firstOpen(app) and
                provider_runtime.providerOf(app, &app.main_agent) == .gateway;
            return first_on_gateway or provider_runtime.provider(app) == .gateway;
        }

        fn gatewayCredits(app: *App) gateway_provider.CreditsProvider {
            if (comptime @hasDecl(App, "providerCredits")) {
                return app.providerCredits(.gateway) orelse gateway_provider.unavailable_credits_provider;
            }
            return app.creditsProvider();
        }

        fn settleStart(app: *App) void {
            if (provider_runtime.providerOf(app, &app.main_agent) == .gateway) app.token_pass_check.start_settled = true;
        }

        pub fn adoptPrepared(
            app: *App,
            credits_answer: ?token_pass.Answer,
            catalog_has_marks: bool,
        ) !void {
            if (comptime !@hasField(App, "model_cache") or !@hasDecl(@FieldType(App, "model_cache"), "observeTokenPassAnswer")) return;
            if (!gatewayInUse(app)) return;

            if (credits_answer) |fresh| {
                if (comptime @hasField(App, "token_pass_check")) {
                    const state = &app.token_pass_check;
                    if (app.auth.queuedPromptCredential()) |credential| {
                        if (name(app.alloc, credential.source, credential.api_key, credential.account orelse app.auth.accountId(), credential.gateway_team)) |named| {
                            const same_team = if (state.asked) |asked| std.mem.eql(u8, &asked, &named.asked) else false;
                            state.lookup.deinit();
                            state.asked = named.asked;
                            state.saved_as = named.saved_as;
                            state.started_ms = null;
                            if (!same_team) {
                                state.had_saved = false;
                                state.answer = null;
                                state.heard = false;
                            }
                        }
                    }
                    record(app, fresh, "credits_check");
                    try applyStartModel(app);
                    try noteStartModel(app);
                    settleStart(app);
                    return;
                }
                app.model_cache.observeTokenPassAnswer(fresh, "credits_check");
                return;
            }

            if (catalog_has_marks) {
                if (comptime @hasField(App, "token_pass_check")) {
                    start(app);
                    record(app, .has_pass, token_pass_team.catalog_source);
                    try applyStartModel(app);
                    try noteStartModel(app);
                    return;
                }
                app.model_cache.observeTokenPassAnswer(.has_pass, token_pass_team.catalog_source);
                return;
            }

            if (comptime @hasField(App, "token_pass_check")) start(app);
        }

        pub fn record(app: *App, answer: token_pass.Answer, source: []const u8) void {
            app.model_cache.observeTokenPassAnswer(answer, source);
            if (comptime !@hasField(App, "token_pass_check")) return;
            const state = &app.token_pass_check;
            state.heard = true;
            if (state.answer == answer) return;
            state.answer = answer;
            if (state.saved_as) |id| if (io_mod.homeDir()) |home| saveAnswer(app.alloc, home, &id, answer);
        }

        pub fn observeCatalog(app: *App) void {
            if (comptime !@hasField(App, "model_cache") or !@hasField(App, "token_pass_check")) return;
            if (!gatewayInUse(app)) return;
            if (app.model_cache.tokenPassStatus() == .active or !token_pass_team.catalogAnswers()) return;
            record(app, .has_pass, token_pass_team.catalog_source);
            applyStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model not applied source=catalog err={s}", .{@errorName(err)});
            };
            noteStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model notice not written source=catalog err={s}", .{@errorName(err)});
            };
        }

        pub fn observeServedBy(app: *App, served_by: []const u8) void {
            if (token_pass.isTokenPassProvider(served_by)) record(app, .has_pass, "served_by");
        }

        pub fn observeErrorText(app: *App, text: []const u8) void {
            if (token_pass.deniedCause(text) == .no_active_pass) record(app, .no_pass, "denied");
        }

        pub fn collectPendingPrompt(app: *App, agent: *AppAgent) Readiness {
            if (comptime !@hasField(App, "token_pass_check")) return .current;
            const state = &app.token_pass_check;
            if (state.start_settled) return .current;
            if (agent != &app.main_agent) return .current;
            if (provider_runtime.providerOf(app, agent) != .gateway) return .current;
            if (agent.session.agent.history.items.len != 0 or state.start_model_source != .compiled_default) {
                state.start_settled = true;
                return .current;
            }
            if (state.holdsFirstPrompt(io_mod.awakeMilliTimestamp())) return .pending;
            if (state.started_ms != null and state.answer == null) {
                debug_trace.logf("token_pass", "first prompt sent before the check answered wait_ms={d}", .{first_prompt_wait_ms});
            }
            state.start_settled = true;
            return .current;
        }

        fn applyStartModel(app: *App) !void {
            const state = &app.token_pass_check;
            if (state.start_settled) return;
            if (state.start_model_source != .compiled_default) return;
            const agent = &app.main_agent;
            if (provider_runtime.providerOf(app, agent) != .gateway) return;
            if (!app_agents_runtime.Runtime(App).firstOpen(app)) {
                debug_trace.logf("token_pass", "start model dropped reason=first_instance_closed", .{});
                return;
            }
            const seed = &app.instances.seed;
            if (agent.session.agent.history.items.len != 0) return;
            const has_pass = app.model_cache.tokenPassStatus() == .active;
            const current = provider_runtime.modelOf(app, agent);
            const target = token_pass.startModelFor(current, seed.configured_model, has_pass) orelse return;
            if (std.mem.eql(u8, current, target)) return;
            debug_trace.logf("token_pass", "start model={s}", .{target});
            try session_commands.Commands(App).adoptStartModel(app, agent, target, if (has_pass) false else seed.fast_mode);
            state.fx_moved_to_default = has_pass;
            if (!has_pass and state.default_noted) {
                const body = try app.alloc.print("Token Pass is not active, so fx uses {s}. Change it with /model.", .{target});
                defer app.alloc.free(body);
                try pushFirstInstanceNotice(app, body);
                state.default_noted = false;
            }
            try noteStartModel(app);
        }

        fn pushFirstInstanceNotice(app: *App, body: []const u8) !void {
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, &app.main_agent, .{
                .topic = "",
                .tone = .neutral,
                .body = body,
            });
        }

        fn noteStartModel(app: *App) !void {
            const state = &app.token_pass_check;
            if (!app_agents_runtime.Runtime(App).firstOpen(app)) {
                if (state.shouldNoteDefault(state.lookup.task != null, app.model_cache.tokenPassStatus() == .active, true)) {
                    debug_trace.logf("token_pass", "start model note dropped reason=first_instance_closed", .{});
                }
                return;
            }
            const model_is_default = std.mem.eql(u8, provider_runtime.modelOf(app, &app.main_agent), token_pass.default_model);
            if (!state.shouldNoteDefault(state.lookup.task != null, app.model_cache.tokenPassStatus() == .active, model_is_default)) return;
            try pushFirstInstanceNotice(app, token_pass.default_model_notice);
            state.default_noted = true;
            debug_trace.logf("token_pass", "start model noted model={s}", .{token_pass.default_model});
        }
    };
}

const TokenPassTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: std.mem.Allocator) !TokenPassTrace {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(dir_path);
        const path = try std.Io.Dir.path.join(alloc, &.{ dir_path, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "token_pass");
        return .{ .tmp = tmp, .path = path };
    }

    fn finish(self: *const TokenPassTrace, alloc: std.mem.Allocator) ![]u8 {
        debug_trace.shutdown();
        var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return alloc.dupe(u8, ""),
            else => return err,
        };
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, 4096);
    }

    fn deinit(self: *TokenPassTrace, alloc: std.mem.Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

const FakeCredential = struct {
    source: credentials.Source,
    api_key: []const u8,
    account: ?[]const u8 = null,
    gateway_team: ?[]const u8 = null,
};

const FakeAuth = struct {
    credential: ?FakeCredential = null,
    needs_refresh: bool = false,

    pub fn queuedPromptCredential(self: *const FakeAuth) ?FakeCredential {
        return self.credential;
    }

    pub fn credentialNeedsRefresh(self: *const FakeAuth) bool {
        return self.needs_refresh;
    }

    pub fn accountId(_: *const FakeAuth) ?[]const u8 {
        return null;
    }
};

const GatewayCreditsFake = struct {
    calls: std.atomic.Value(u32) = .init(0),

    fn provider(self: *GatewayCreditsFake) gateway_provider.CreditsProvider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn fetch(context: ?*anyopaque, _: std.mem.Allocator, _: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
        const self: *GatewayCreditsFake = @ptrCast(@alignCast(context.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        return .{ .token_pass = .{} };
    }
};

const TempHome = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    map: std.process.Environ.Map,

    fn install(self: *TempHome, alloc: std.mem.Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.path = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "");
        errdefer alloc.free(self.path);
        self.map = std.process.Environ.Map.init(alloc);
        errdefer self.map.deinit();
        try self.map.put("HOME", self.path);
        io_mod.setEnvironMap(&self.map);
    }

    fn deinit(self: *TempHome, alloc: std.mem.Allocator) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};
