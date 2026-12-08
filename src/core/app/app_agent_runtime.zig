const std = @import("std");
const agents = @import("../agents/agents.zig");
const profiles = @import("../profiles/profiles.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const runtime_deps = @import("../agent/runtime/deps.zig");
const agent_stream_provider = @import("../agent/stream_provider.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const command_admission = @import("../permissions/command_admission.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const shared_theme = @import("../shared/theme.zig");
const code_highlight = @import("../agent/presentation/code_highlight.zig");
const code_highlight_languages = @import("../agent/presentation/code_highlight_languages.zig");
const app_callbacks = @import("app_callbacks.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const runtime_lifecycle = @import("../agent/runtime/lifecycle.zig");
const runtime_user_hooks = @import("../agent/runtime/user_hooks.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_hook_gate_runtime = @import("app_hook_gate_runtime.zig");
const setting_change = @import("../config/setting_change.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const hooks = @import("../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const mcp_elicitation_interaction = @import("../mcp/elicitation_interaction.zig");
const permissions = @import("../permissions/permissions.zig");
const prompt_policy_contract = @import("../config/prompt_policy.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const session_runtime = @import("../session/session.zig");
const result_store = @import("../session/result_store.zig");
const session_child_store = @import("../session/session_child_store.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const subagent_agent_adapter = @import("../subagent/agent_adapter.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const subagent_domain = @import("../subagent/domain.zig");
const subagent_execution = @import("../subagent/execution.zig");
const subagent_authority = @import("../subagent/authority.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const diff = @import("../output/diff.zig");
const tool_args = @import("../tooling/tool_args.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_projection_mod = @import("../tooling/tool_projection.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const context_contract = @import("../workspace/context_contract.zig");
const provider_set = @import("../gateway/provider_set.zig");
const test_builtin_gateway = if (@import("builtin").is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const tool_presentation = @import("../tooling/tool_presentation.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const mcp_call_capability = @import("../tooling/mcp_call_capability.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const permission_request = @import("../permissions/permission_request.zig");
const toolbox = @import("../tooling/toolbox.zig");
const skill_invocation = @import("../skills/skill_invocation.zig");
const web_fetch_runtime = @import("../tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("../tooling/web_search_runtime.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const js_host_workspace = @import("../hosts/js_host_workspace.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const ToolPermissionDecision = types.ToolPermissionDecision;

pub fn holdConfigChange(app: anytype, agent: anytype, change: setting_change.SettingChange) !bool {
    if (comptime !@hasField(@TypeOf(app.*), "hook_gate")) return false;
    const lifecycle = Runtime(@TypeOf(app.*)).lifecycleContext(app, agent);
    const session_id = app_session_runtime.Runtime(@TypeOf(app.*)).activeSessionId(agent);
    const started = app.hook_gate.begin(lifecycle, .{ .setting = change }, @intFromPtr(agent), session_id) catch |err| {
        switch (err) {
            error.HookGateBusy => app_permission_runtime.Runtime(@TypeOf(app.*)).writeChangeNotice(app, "A hook check is still running. Press Esc twice to stop it."),
            else => {
                debug_trace.logf("hooks", "refused the setting change: its hook check could not start: {s}", .{@errorName(err)});
                app_permission_runtime.Runtime(@TypeOf(app.*)).writeChangeNotice(app, "The setting change was refused: its hook check could not start.");
            },
        }
        return true;
    };
    return started;
}

pub fn holdScreenConfigChange(app: anytype, change: setting_change.SettingChange) !bool {
    if (comptime !@hasField(@TypeOf(app.*), "hook_gate")) return false;
    return holdConfigChange(app, agents.screenAgentOf(app), change);
}

pub fn holdOnOffSetting(app: anytype, setting: settings_catalog.SettingId, enabled: bool) !bool {
    return holdScreenConfigChange(app, setting_change.onOffSettingChange(setting, enabled));
}

pub fn showHookNotices(app: anytype, notices: []const runtime_user_hooks.HookNotice, change: []const u8) void {
    for (notices) |notice| {
        app.writeDomainNotice(.{
            .topic = "hooks",
            .tone = switch (notice.tone) {
                .neutral => .neutral,
                .warning => .warning,
            },
            .body = notice.text,
        }, true) catch |err| {
            debug_trace.logf("hooks", "dropped {s} hook notice: tone={s} bytes={d}: {s}", .{ change, @tagName(notice.tone), notice.text.len, @errorName(err) });
        };
    }
}

pub fn announceModelSwitch(app: anytype, agent: anytype, old_model: []const u8, new_model: []const u8) void {
    if (comptime !@hasField(@TypeOf(app.*), "hook_gate")) return;
    const lifecycle = Runtime(@TypeOf(app.*)).lifecycleContext(app, agent);
    const session_id = app_session_runtime.Runtime(@TypeOf(app.*)).activeSessionId(agent);
    const change: app_hook_gate_runtime.Change = .{ .model_switched = .{ .from = old_model, .to = new_model } };
    _ = app.hook_gate.begin(lifecycle, change, @intFromPtr(agent), session_id) catch |err| {
        debug_trace.logf("hooks", "could not start the PostModelSwitch check: {s}", .{@errorName(err)});
        return;
    };
}

pub fn GatedTarget(comptime Agent: type) type {
    return union(enum) {
        agent: Agent,
        dropped: app_hook_gate_runtime.Reach,
    };
}

pub fn gatedTarget(app: anytype, taken: *const app_hook_gate_runtime.Taken) GatedTarget(@TypeOf(agents.screenAgentOf(app))) {
    const App = @TypeOf(app.*);
    const owner = taken.change.owner();
    const key = taken.agent_key orelse return .{ .dropped = .agent_closed };
    const screen = agents.screenAgentOf(app);
    const agent = switch (owner) {
        .screen => screen,
        .pick, .switched => (if (comptime @hasDecl(App, "openAgentAt"))
            app.openAgentAt(key)
        else if (@intFromPtr(screen) == key) screen else null) orelse return .{ .dropped = .agent_closed },
    };
    if (@intFromPtr(agent) != key) return .{ .dropped = .screen_changed };
    if (comptime @hasField(App, "main_agent")) {
        if (owner == .pick and agent == &app.main_agent and agent != screen) return .{ .dropped = .screen_changed };
    }
    if (!app_hook_gate_runtime.sameSession(taken, app_session_runtime.Runtime(App).activeSessionId(agent))) {
        return .{ .dropped = .session_changed };
    }
    return .{ .agent = agent };
}

pub fn instructionFilterState(app: anytype, agent: anytype) runtime_user_hooks.InstructionFilterState {
    if (comptime !@hasField(@TypeOf(app.*), "user_hooks")) return .{};
    return .{ .lifecycle = Runtime(@TypeOf(app.*)).lifecycleContext(app, agent) };
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        const ToolAuthorityView = struct {
            mode: PermissionMode,
            grants: []const PermissionGrant,
            rules: types.PermissionRuleSet,
        };

        fn appAccessScope(app: *const App) ?workspace_access.AccessScope {
            if (comptime @hasDecl(App, "workspaceAccessScope")) {
                return app.workspaceAccessScope();
            }
            return null;
        }

        fn appHostWorkspaceInfo(app: *const App) ?*const js_host_workspace.Info {
            if (comptime @hasDecl(App, "workspaceHostInfo")) {
                return app.workspaceHostInfo();
            }
            return null;
        }

        const TurnWorkspace = struct {
            root: []const u8,
            access_scope: ?workspace_access.AccessScope,
        };

        fn turnWorkspace(app: *const App) TurnWorkspace {
            if (appHostWorkspaceInfo(app)) |info| return .{
                .root = info.root(),
                .access_scope = workspace_access.AccessScope.primaryOnly(info.root()),
            };
            return .{ .root = app.workspace_root, .access_scope = appAccessScope(app) };
        }

        fn modelVisibleProjectContext(app: *App, agent: *AppAgent) []const u8 {
            if (comptime @hasField(App, "context_enabled")) {
                if (!app.context_enabled) return "";
            }
            if (agent.worker.active_context_snapshot) |snapshot| return snapshot.modelVisibleBytes();
            return agent.context_snapshot.modelVisibleBytes();
        }

        fn childToolContext(root_context: tool_runtime.Context) tool_runtime.Context {
            var child_context = root_context;
            child_context.tracker = null;
            return child_context;
        }

        pub fn toolContext(
            app: *App,
            agent: *AppAgent,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) tool_runtime.Context {
            return toolContextWithAuthority(
                app,
                agent,
                ignored_list_entries,
                max_list_entries,
                max_read_file_bytes,
                max_read_file_lines,
                max_read_file_line_len,
                max_command_output_bytes,
                gateway_retry_count,
                gateway_chat_url,
                childToolAuthority(agent),
            );
        }

        fn turnToolProjection(
            app: *App,
            agent: *AppAgent,
            alloc: Allocator,
            permission_mode: types.PermissionMode,
        ) !tool_projection_mod.EffectiveToolProjection {
            if (comptime @hasDecl(App, "snapshotSubagentModelToolProjection")) {
                if (childRun(agent)) |run| return app.snapshotSubagentModelToolProjection(
                    agent,
                    alloc,
                    run.admission.permission_mode,
                    run.admission.rules,
                );
            }
            return app.snapshotModelToolProjection(agent, alloc, permission_mode);
        }

        fn admittedTool(run: *const agents.ChildRun, name: []const u8) bool {
            for (run.admission.tool_names) |tool| if (std.mem.eql(u8, tool, name)) return true;
            return false;
        }

        fn childRun(agent: *AppAgent) ?*agents.ChildRun {
            if (comptime !agents.hasAgentField(App, "child_run")) return null;
            return if (agent.child_run) |*run| run else null;
        }

        pub fn mergeLiveGrants(app: *App, agent: *AppAgent, arena: Allocator, own: []const PermissionGrant) []const PermissionGrant {
            if (childToolAuthority(agent) != null) return own;
            return app_permission_runtime.Runtime(App).copyGrantsAfter(app, agent, arena, own) catch own;
        }

        fn requestForExecution(app: *App, agent: *AppAgent, arena: Allocator, request: agent_runtime.ToolExecutionRequest) agent_runtime.ToolExecutionRequest {
            var execution = request;
            execution.session_grants = mergeLiveGrants(app, agent, arena, request.session_grants);
            return execution;
        }

        fn childToolAuthority(agent: *AppAgent) ?ToolAuthorityView {
            const run = childRun(agent) orelse return null;
            return .{
                .mode = (if (comptime agents.hasAgentField(App, "permission_mode")) agent.permission_mode else null) orelse
                    run.admission.permission_mode,
                .grants = run.admission.grants,
                .rules = run.admission.rules,
            };
        }

        fn applyChildToolContext(app: *App, ctx: *tool_runtime.Context, run: *agents.ChildRun) void {
            ctx.remote_setup_allowed = false;
            ctx.session_grants = run.admission.grants;
            ctx.permission_state_override = &run.admission.permission_state;
            ctx.advertised_dynamic_tool_names = run.admission.integration_names;
            ctx.mcp_access = if (run.admission.mcp_view) |*view|
                .{ .scoped = .{ .captured = view } }
            else
                .disabled;
            if (run.turn) |turn| {
                if (run.startedByParent()) ctx.permission_prompter = turn.permissionPrompter();
            }
            ctx.interactive = false;
            ctx.questions_go_to_parent = true;
            ctx.provider = run.admission.provider;
            ctx.model = run.admission.model;
            if (comptime @hasDecl(App, "providerSet")) {
                const bundle = app.providerSet().select(run.admission.provider);
                ctx.provider_capabilities = bundle.capabilities;
                ctx.agent_stream_provider = bundle.agent_stream_or_unavailable();
                ctx.permission_reviewer_provider = bundle.permission_reviewer;
            }
            if (run.credential) |credential| {
                ctx.api_key = credential.token;
                ctx.gateway_team = credential.gatewayTeam();
                ctx.credential_source = credential.source;
                ctx.account_id = credential.accountId();
            }
            if (!ctx.provider_capabilities.fx_search) {
                ctx.web_search_backend = null;
                ctx.web_search_runtime_ready = false;
            }
        }

        fn childLiveToolAuthority(run: *agents.ChildRun) runtime_deps.LiveToolAuthorityProvider {
            return .{ .context = run, .resolve_fn = resolveChildLiveToolAction };
        }

        fn userPermissionMode(run: *const agents.ChildRun) ?types.PermissionMode {
            return if (run.inFlight()) null else run.admission.permission_mode;
        }

        fn resolveChildLiveToolAction(
            raw: *anyopaque,
            alloc: Allocator,
            call: ToolCall,
            workspace_root: []const u8,
            target: []const u8,
            target_kind: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const run: *agents.ChildRun = @ptrCast(@alignCast(raw));
            return subagent_execution.resolveLiveToolActionFor(
                run.authority_resolver,
                run.child_id,
                userPermissionMode(run),
                alloc,
                call,
                workspace_root,
                target,
                target_kind,
            );
        }

        pub fn toolContextForSubagent(
            app: *App,
            agent: *AppAgent,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
            admission: subagent_domain.AdmissionSnapshot,
        ) tool_runtime.Context {
            return toolContextWithAuthority(
                app,
                agent,
                ignored_list_entries,
                max_list_entries,
                max_read_file_bytes,
                max_read_file_lines,
                max_read_file_line_len,
                max_command_output_bytes,
                gateway_retry_count,
                gateway_chat_url,
                .{
                    .mode = admission.permission_mode,
                    .grants = admission.grants,
                    .rules = admission.rules,
                },
            );
        }

        fn toolContextWithAuthority(
            app: *App,
            agent: *AppAgent,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
            authority: ?ToolAuthorityView,
        ) tool_runtime.Context {
            const host_workspace = appHostWorkspaceInfo(app);
            const workspace = turnWorkspace(app);
            const agent_settings = agent.worker.effectiveAgentTurnSettings();
            const permission_snapshot = if (authority) |snapshot|
                worker_runtime.PermissionSnapshot{
                    .mode = snapshot.mode,
                }
            else
                app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent);
            const permission_grants: []const PermissionGrant = if (authority) |snapshot|
                snapshot.grants
            else
                &.{};
            const permission_rules = if (authority) |snapshot|
                snapshot.rules
            else
                app.permission_engine.rules;
            const child_capability =
                if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.Runtime(App).childCapability(agent)
                else
                    null;
            const selected_provider = provider_runtime.providerOf(app, agent);
            const provider_capabilities = if (comptime @hasDecl(App, "providerSet"))
                app.providerSet().select(selected_provider).capabilities
            else if (selected_provider == .gateway)
                provider_set.Bundle.Capabilities{ .fx_search = true, .vision_fallback = true }
            else
                provider_set.Bundle.Capabilities{};
            var ctx: tool_runtime.Context = .{
                .workspace_root = workspace.root,
                .sandbox_policy = if (comptime @hasField(App, "sandbox_policy")) app.sandbox_policy else null,
                .access_scope = workspace.access_scope,
                .ignored_list_entries = ignored_list_entries,
                .max_list_entries = max_list_entries,
                .max_read_file_bytes = max_read_file_bytes,
                .max_read_file_lines = max_read_file_lines,
                .max_read_file_line_len = max_read_file_line_len,
                .max_command_output_bytes = max_command_output_bytes,
                .max_tool_result_bytes = agent_settings.max_tool_result_bytes,
                .auto_compact_percent = agent_settings.auto_compact_percent,
                .api_key = "",
                .agent_stream_provider = if (comptime @hasDecl(App, "agentStreamProvider"))
                    app.agentStreamProvider(agent)
                else
                    agent_stream_provider.unavailable_provider,
                .gateway_team = null,
                .credential_source = app.auth.credentialSource(),
                .account_id = null,
                .provider = selected_provider,
                .provider_capabilities = provider_capabilities,
                .oauth_transport = app.auth.oauthTransport(),
                .secret_store = if (comptime @hasDecl(@TypeOf(app.auth), "secretStore"))
                    app.auth.secretStore()
                else
                    host.unavailable_secret_store,
                .model = provider_runtime.modelOf(app, agent),
                .reviewer_model = agent_settings.review_model,
                .gateway_retry_count = gateway_retry_count,
                .gateway_chat_url = gateway_chat_url,
                .gateway_models_path = if (comptime @hasField(App, "web_search_models_path")) app.web_search_models_path else "/v1/models",
                .agent_step_limit = app.agent_step_limit,
                .fast_mode = agent_settings.fast_mode,
                .ultrafast_mode = agent_settings.ultrafast_mode,
                .effort = agent_settings.effort,
                .provider_order = if (selected_provider == .gateway) agent_settings.provider_order else &.{},
                .provider_strict = selected_provider == .gateway and agent_settings.provider_strict,
                .first_call_tool_choice = agent_settings.first_call_tool_choice,
                .tool_registry = if (comptime @hasDecl(App, "toolRegistry")) app.toolRegistry(agent) else .{},
                .subagent_host = if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.Runtime(App).ownSubagentHost(agent)
                else
                    null,
                .subagent_caller_id = if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.Runtime(App).activeSessionId(agent)
                else
                    null,
                .permission_mode = permission_snapshot.mode,
                .permission_grants = permission_grants,
                .permission_rules = permission_rules,
                .worker = &agent.worker,
                .permission_prompter = tool_admission.workerPrompter(&agent.worker),
                .cancel_flag = &agent.worker.worker_cancel_requested,
                .session_child_capability = child_capability,
                .terminal_client = if (comptime @hasField(App, "terminal_client"))
                    &app.terminal_client
                else
                    null,
                .managed_executions = if (comptime agents.hasAgentField(App, "managed_executions"))
                    &agent.managed_executions
                else
                    null,
                .ephemeral_command_replay = if (comptime agents.hasAgentField(App, "managed_executions"))
                    agent.managed_executions.replayStore()
                else
                    null,
                .monitors = if (comptime agents.hasAgentField(App, "monitors") and @hasDecl(App, "runsMonitors"))
                    (if (app.runsMonitors(agent)) &agent.monitors else null)
                else
                    null,
                .session = &agent.session,
                .session_allocator = app.alloc,
                .skills_dir = app.skills.dir,
                .context_limits = if (comptime @hasField(App, "context_limits")) app.context_limits else .{},
                .context_enabled = if (comptime @hasField(App, "context_enabled")) app.context_enabled else true,
                .context_registry = app.contextRegistry(),
                .output_chunk_ctx = @ptrCast(agent),
                .on_output_chunk = app_callbacks.Bindings(App).onCommandOutputChunk,
                .workspace_executor = if (comptime @hasDecl(App, "workspaceExecutor")) app.workspaceExecutor() else null,
                .host_sandbox_default = if (host_workspace) |info| switch (info.permission) {
                    .allow_sandboxed => .allow_sandboxed,
                    .prompt => .prompt,
                } else .none,
                .permission_reviewer_provider = if (comptime @hasDecl(App, "permissionReviewerProvider")) app.permissionReviewerProvider(agent) else null,
                .tracker = &agent.change_tracker,
                .mcp_progress_ctx = @ptrCast(agent),
                .on_mcp_progress = app_callbacks.Bindings(App).onMcpProgress,
                .tool_progress_ctx = @ptrCast(agent),
                .on_tool_progress = app_callbacks.Bindings(App).onToolProgress,
                .nested_tool_lifecycle = .{
                    .context = @ptrCast(agent),
                    .push_fn = app_callbacks.Bindings(App).pushNestedToolLifecycle,
                    .save_bridge_call_fn = app_callbacks.Bindings(App).saveNestedBridgeCall,
                },
                .subagent_status_renderer = app_callbacks.Bindings(App).subagentStatusRenderer(agent),
                .lifecycle_view = app.lifecycle_view,
                .lifecycle_scope = lifecycleContext(app, agent).scope,
                .program_identity = if (childRun(agent)) |run| run.programIdentity() else null,
                .agent_trace = lifecycleContext(app, agent).agentTrace(),
                .user_turn_id = agent.worker.activeTurnId(),
            };
            if (comptime @hasField(App, "web_fetch_runtime")) {
                ctx.web_fetch_runtime = &app.web_fetch_runtime;
                ctx.web_fetch_artifact_store = agent.session.webFetchArtifactStore();
                ctx.web_fetch_artifact_error = agent.session.webFetchArtifactError();
                ctx.web_fetch_progress_ctx = @ptrCast(agent);
                ctx.on_web_fetch_progress = app_callbacks.Bindings(App).onWebFetchProgress;
            }
            if (comptime @hasField(App, "web_search_runtime")) {
                if (provider_capabilities.fx_search) {
                    ctx.web_search_backend = app.web_search_runtime.dispatchBackend();
                }
                ctx.web_search_runtime_ready = false;
                ctx.web_search_progress_ctx = @ptrCast(agent);
                ctx.on_web_search_progress = app_callbacks.Bindings(App).onWebSearchProgress;
            }
            if (comptime runtime_profile.allows(App, .mcp)) app.wireMcp(&ctx);
            if (comptime runtime_profile.allows(App, .mcp) and
                @hasDecl(@TypeOf(agent.worker), "requestMcpElicitationAnswerBlocking") and
                @hasDecl(App, "urlOpener"))
            {
                ctx.mcp_input_responder = .{
                    .context = @ptrCast(agent),
                    .capabilities = .{ .form = true, .url = true },
                    .legacy_url_manual_completion = true,
                    .callback = respondToMcpInput,
                    .declined_notice = if (comptime @hasDecl(App, "addMcpHostNotice")) tellMcpDeclined else null,
                };
            }
            ctx.model_capability_resolver = app_callbacks.Bindings(App).modelCapabilityResolver(agent);
            ctx.model_override_resolver = app_callbacks.Bindings(App).modelOverrideResolver(agent);
            if (instanceMcpProfile(agent)) |profile| {
                ctx.mcp_access = .{ .servers = .{ .context = @ptrCast(profile), .allows_fn = profileAllowsMcpServer } };
            }
            if (comptime agents.hasAgentField(App, "mcp_call")) ctx.mcp_call_agent = mcpCallAgent(agent);
            if (childRun(agent)) |run| applyChildToolContext(app, &ctx, run);
            return ctx;
        }

        fn instanceMcpProfile(agent: *const AppAgent) ?*const profiles.Profile {
            if (comptime !(agents.hasAgentField(App, "profile") and agents.hasAgentField(App, "role"))) return null;
            if (agent.role != .instance or !profiles.setsMcpServers(&agent.profile.profile)) return null;
            return &agent.profile.profile;
        }

        fn allowedMcpServers(arena: Allocator, names: []const []const u8, profile: ?*const profiles.Profile) ![]const []const u8 {
            const value = profile orelse return names;
            var kept: std.ArrayList([]const u8) = .empty;
            for (names) |name| if (profiles.allowsMcpServer(value, name)) try kept.append(arena, name);
            return kept.items;
        }

        fn profileAllowsMcpServer(raw: *const anyopaque, server: []const u8) bool {
            const profile: *const profiles.Profile = @ptrCast(@alignCast(raw));
            return profiles.allowsMcpServer(profile, server);
        }

        fn tellMcpDeclined(raw_ctx: *anyopaque, text: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            app_agents_runtime.appOf(App, agent).addMcpHostNotice(text);
        }

        fn respondToMcpInput(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            origin: tool_mcp_runtime.InputOrigin,
            required: tool_mcp_runtime.InputRequired,
        ) anyerror![]const u8 {
            return mcp_elicitation_interaction.respond(alloc, origin, required, .{
                .questioner = .{ .context = raw_ctx, .ask_fn = askMcpQuestion },
                .browser = .{ .context = raw_ctx, .open_fn = openMcpUrl },
                .compact_forms = true,
                .capabilities = .{ .form = true, .url = true },
            });
        }

        fn askMcpQuestion(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            entries: []const types.QuestionBatchEntry,
            deadline_ms: i64,
            lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
        ) anyerror!?[][]u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            var watch = DeadlineWatch{
                .agent = agent,
                .deadline_ms = deadline_ms,
                .lifecycle_cancel_flag = lifecycle_cancel_flag,
            };
            const watcher = try std.Thread.spawn(.{}, DeadlineWatch.run, .{&watch});
            defer {
                watch.done.store(true, .release);
                watcher.join();
            }

            const c_alloc = std.heap.c_allocator;
            const answers = try agent.worker.requestMcpElicitationAnswerBlocking(c_alloc, entries) orelse {
                if (watch.timed_out.load(.acquire)) return error.McpInputTimedOut;
                return null;
            };
            defer freeMcpAnswers(c_alloc, answers);
            const copy = try alloc.alloc([]u8, answers.len);
            errdefer alloc.free(copy);
            var copied: usize = 0;
            errdefer for (copy[0..copied]) |answer| alloc.free(answer);
            while (copied < answers.len) : (copied += 1) {
                copy[copied] = try alloc.dupe(u8, answers[copied]);
            }
            return copy;
        }

        fn openMcpUrl(
            raw_ctx: ?*anyopaque,
            alloc: Allocator,
            url: []const u8,
        ) anyerror!bool {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx.?));
            return app_agents_runtime.appOf(App, agent).urlOpener().open(alloc, url);
        }

        fn freeMcpAnswers(alloc: Allocator, answers: [][]u8) void {
            for (answers) |answer| alloc.free(answer);
            alloc.free(answers);
        }

        const DeadlineWatch = struct {
            agent: *AppAgent,
            deadline_ms: i64,
            lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
            done: std.atomic.Value(bool) = .init(false),
            timed_out: std.atomic.Value(bool) = .init(false),

            fn run(self: *DeadlineWatch) void {
                while (!self.done.load(.acquire)) {
                    const cancelled = self.agent.worker.worker_cancel_requested.load(.acquire);
                    const lifecycle_cancelled = if (self.lifecycle_cancel_flag) |flag|
                        flag.load(.acquire)
                    else
                        false;
                    const timed_out = currentAwakeMillis() >= self.deadline_ms;
                    if (cancelled or lifecycle_cancelled or timed_out) {
                        if (timed_out and !cancelled and !lifecycle_cancelled) {
                            self.timed_out.store(true, .release);
                        }
                        if (self.agent.worker.cancelPendingQuestionBatch()) return;
                    }
                    io_mod.sleep(20 * std.time.ns_per_ms);
                }
            }
        };

        fn currentAwakeMillis() i64 {
            const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
            const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
            return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
                std.math.minInt(i64)
            else
                std.math.maxInt(i64);
        }

        pub fn resolveToolActionDisplayTarget(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?[]const u8 {
            const ctx = toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url);
            if (try tool_presentation.subagentRoster(call)) |roster| {
                const subagent_host = ctx.subagent_host orelse return null;
                return subagent_host.rosterNames(arena, roster == .working) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => blk: {
                        debug_trace.logf("subagent", "roster unavailable for row call_id={s} err={s}", .{ call.id, @errorName(err) });
                        break :blk null;
                    },
                };
            }
            return tool_presentation.resolveTerminalDisplayTarget(
                arena,
                ctx.tool_registry,
                ctx.workspace_root,
                ctx.terminal_client,
                ctx.managed_executions,
                call,
            );
        }

        pub fn resolveCommandPlacement(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?types.CommandPlacement {
            const ctx = toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url);
            return tool_admission.runCommandPlacement(ctx.admissionInput(), arena, call);
        }

        pub fn releaseAgentTerminalLease(
            app: *App,
            agent: *AppAgent,
            session_id: []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !void {
            return tool_runtime.release_agent_terminal_lease(
                toolContext(
                    app,
                    agent,
                    ignored_list_entries,
                    max_list_entries,
                    max_read_file_bytes,
                    max_read_file_lines,
                    max_read_file_line_len,
                    max_command_output_bytes,
                    gateway_retry_count,
                    gateway_chat_url,
                ),
                session_id,
            );
        }

        pub fn stopSteeringDetachedCommands(
            app: *App,
            agent: *AppAgent,
            turn_id: u64,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !void {
            return tool_runtime.stop_steering_detached_commands(
                toolContext(
                    app,
                    agent,
                    ignored_list_entries,
                    max_list_entries,
                    max_read_file_bytes,
                    max_read_file_lines,
                    max_read_file_line_len,
                    max_command_output_bytes,
                    gateway_retry_count,
                    gateway_chat_url,
                ),
                turn_id,
            );
        }

        pub fn describeToolAction(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            display_target: ?[]const u8,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) ![]const u8 {
            const ctx = tool_runtime.withAdvertisedDynamicToolNames(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            return formatToolAction(ctx, arena, call, display_target, .active, null);
        }

        pub fn describeToolActionCompleted(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            display_target: ?[]const u8,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) ![]const u8 {
            const ctx = tool_runtime.withAdvertisedDynamicToolNames(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            return formatToolAction(ctx, arena, call, display_target, .completed, null);
        }

        pub fn describeToolActionDenied(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            display_target: ?[]const u8,
            label: []const u8,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) ![]const u8 {
            const ctx = tool_runtime.withAdvertisedDynamicToolNames(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            return formatToolAction(ctx, arena, call, display_target, .denied, label);
        }

        pub fn requestToolPermissionSync(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            review_turn: permission_auto_classifier.ReviewTurnContext,
            permission_mode: PermissionMode,
            local_grants: []const PermissionGrant,
            live_authority: ?agent_runtime.LiveToolAuthority,
            revalidation: ?agent_runtime.LivePermissionRevalidation,
            advertised_dynamic_tool_names: []const []const u8,
            mcp_review_schema_json: ?[]const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !command_admission.PermissionOutcome {
            var ctx = tool_runtime.withAdvertisedDynamicToolNames(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            applyCredentialLease(app, agent, &ctx, review_turn.credential, gateway_retry_count, gateway_chat_url);
            ctx.permission_review_turn = review_turn;
            ctx.mcp_review_schema_json = mcp_review_schema_json;
            const admission = ctx.admissionInputWithLiveAuthority(live_authority);
            var copy = std.heap.ArenaAllocator.init(app.alloc);
            defer copy.deinit();
            const grants = mergeLiveGrants(app, agent, copy.allocator(), local_grants);
            return if (revalidation) |request| switch (request) {
                .action => |action| tool_admission.revalidateLiveActionPermissionOutcome(
                    admission,
                    arena,
                    call,
                    permission_mode,
                    grants,
                    action.authority,
                    action.human_approval,
                ),
            } else tool_admission.requestPermissionOutcome(
                admission,
                arena,
                call,
                permission_mode,
                grants,
            );
        }

        pub fn requestPreparedFileMutationPermissionSync(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            prepared: *tool_admission.PreparedFileMutationCall,
            review_turn: permission_auto_classifier.ReviewTurnContext,
            permission_mode: PermissionMode,
            local_grants: []const PermissionGrant,
            live_authority: ?agent_runtime.LiveToolAuthority,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !command_admission.PermissionOutcome {
            var ctx = tool_runtime.withAdvertisedDynamicToolNames(
                toolContext(
                    app,
                    agent,
                    ignored_list_entries,
                    max_list_entries,
                    max_read_file_bytes,
                    max_read_file_lines,
                    max_read_file_line_len,
                    max_command_output_bytes,
                    gateway_retry_count,
                    gateway_chat_url,
                ),
                advertised_dynamic_tool_names,
            );
            applyCredentialLease(app, agent, &ctx, review_turn.credential, gateway_retry_count, gateway_chat_url);
            ctx.permission_review_turn = review_turn;
            const admission = ctx.admissionInputWithLiveAuthority(live_authority);
            var copy = std.heap.ArenaAllocator.init(app.alloc);
            defer copy.deinit();
            return tool_admission.requestPreparedFileMutationPermissionOutcome(
                admission,
                arena,
                call,
                prepared,
                permission_mode,
                mergeLiveGrants(app, agent, copy.allocator(), local_grants),
            );
        }

        pub fn validateToolCallTexts(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !agent_runtime.ToolCallValidationTexts {
            return tool_runtime.validateToolCallTexts(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), arena, call);
        }

        pub fn resolveUnselectedMcpTool(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            name: []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?tool_mcp_runtime.SelectedTool {
            return tool_runtime.resolveUnselectedMcpTool(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), arena, name);
        }

        pub fn snapshotMcpDefinition(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            name: []const u8,
            known: tool_mcp_runtime.Binding,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !tool_mcp_runtime.DefinitionSnapshot {
            return tool_runtime.snapshotMcpDefinition(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), arena, name, known);
        }

        pub fn checkToolAvailability(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !?[]const u8 {
            return tool_runtime.checkToolAvailability(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), arena, call);
        }

        pub fn permissionTargetForCall(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            call: ToolCall,
            advertised_dynamic_tool_names: []const []const u8,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) ![]const u8 {
            const ctx = tool_runtime.withAdvertisedDynamicToolNames(toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url), advertised_dynamic_tool_names);
            return tool_admission.permissionTargetForCall(ctx.admissionInput(), arena, call);
        }

        pub fn executeToolCall(
            app: *App,
            agent: *AppAgent,
            request: agent_runtime.ToolExecutionRequest,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !agent_runtime.ToolExecutionResult {
            var ctx = toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url);
            applyCredentialLease(app, agent, &ctx, request.credential, gateway_retry_count, gateway_chat_url);
            ctx.root_user_intent_context = request.root_user_intent_context;
            ctx.root_user_messages = request.root_user_messages;
            ctx.root_user_evidence_complete = request.root_user_evidence_complete;
            var copy = std.heap.ArenaAllocator.init(app.alloc);
            defer copy.deinit();
            ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
            ctx.max_tool_result_bytes = request.max_tool_result_bytes;
            return tool_runtime.executeToolCallAuthorized(ctx, requestForExecution(app, agent, copy.allocator(), request));
        }

        fn applyCredentialLease(
            app: *App,
            agent: *AppAgent,
            ctx: *tool_runtime.Context,
            credential: types.CredentialLease,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) void {
            const credential_secret = credential.secret() orelse "";
            const credential_source = credential.credentialSource();
            ctx.api_key = credential_secret;
            ctx.credential_source = credential_source;
            ctx.account_id = credential.accountId();
            ctx.gateway_team = credential.tenant();
            if (comptime @hasField(App, "web_search_runtime") and agents.hasAgentField(App, "session")) {
                if (ctx.provider_capabilities.fx_search) {
                    app.web_search_runtime.configure(.{
                        .api_key = credential_secret,
                        .credential_source = credential_source,
                        .gateway_team = credential.tenant(),
                        .worker_model = provider_runtime.modelOf(app, agent),
                        .gateway_retry_count = gateway_retry_count,
                        .gateway_chat_url = gateway_chat_url,
                    });
                    ctx.web_search_backend = app.web_search_runtime.dispatchBackend();
                }
            }
        }

        pub fn mcpCallAgent(agent: *AppAgent) mcp_call_capability.AgentCapability {
            return .{ .context = @ptrCast(agent), .id = agent.mcp_call.agentId(), .open_fn = openMcpCall };
        }

        fn openMcpCall(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
            const agent: *AppAgent = @ptrCast(@alignCast(raw));
            var build: agents.McpCallBuild = .{ .arena = arena };
            try agent.mcp_call.request(&build);
            if (build.failure) |err| return err;
            const built: *const tool_runtime.BridgeContext = @ptrCast(@alignCast(build.result.?));
            return tool_runtime.openBridgeRequest(arena, built.*, opening);
        }

        pub fn serviceMcpCallBuilds(
            app: *App,
            agent: *AppAgent,
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) void {
            var next = agent.mcp_call.take();
            while (next) |build| {
                next = build.next;
                const ctx = toolContext(app, agent, ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, gateway_retry_count, gateway_chat_url);
                if (ownMcpCallContext(app, agent, build.arena, ctx)) |built| {
                    build.result = built;
                } else |err| {
                    debug_trace.logf("mcp-call", "agent context not built err={s}; the call is denied", .{@errorName(err)});
                    build.failure = err;
                }
                agent.mcp_call.finish(build);
            }
        }

        fn ownMcpCallContext(app: *App, agent: *AppAgent, arena: Allocator, base: tool_runtime.Context) !*tool_runtime.BridgeContext {
            var ctx = base;
            ctx.model = try arena.dupe(u8, ctx.model);
            ctx.reviewer_model = try arena.dupe(u8, ctx.reviewer_model);
            const order = try arena.alloc([]const u8, ctx.provider_order.len);
            for (ctx.provider_order, order) |name, *copy| copy.* = try arena.dupe(u8, name);
            ctx.provider_order = order;
            ctx.permission_rules = try types.dupePermissionRuleSet(arena, ctx.permission_rules);
            ctx.permission_grants = try types.dupePermissionGrantSlice(arena, ctx.permission_grants);
            ctx.session_grants = try types.dupePermissionGrantSlice(arena, try app_permission_runtime.Runtime(App).copyGrantsAfter(app, agent, arena, ctx.session_grants));
            ctx.cancel_flag = null;
            ctx.observer = null;
            ctx.permission_prompter = mcpCallPrompter(agent);
            if (childRun(agent)) |run| {
                if (run.admission.mcp_view) |*view| {
                    const copy = try arena.create(@TypeOf(view.*));
                    copy.* = try view.clone(arena);
                    ctx.mcp_access = .{ .scoped = .{ .captured = copy } };
                }
                const state = try arena.create(@TypeOf(run.admission.permission_state));
                state.* = try session_permission_state.dupe(arena, run.admission.permission_state);
                ctx.permission_state_override = state;
                const names = try arena.alloc([]const u8, ctx.advertised_dynamic_tool_names.len);
                for (ctx.advertised_dynamic_tool_names, names) |name, *copy| copy.* = try arena.dupe(u8, name);
                ctx.advertised_dynamic_tool_names = names;
            }
            if (if (childRun(agent)) |run| run.credential else null) |credential| {
                ctx.api_key = try arena.dupe(u8, credential.token);
                ctx.gateway_team = if (credential.gatewayTeam()) |team| try arena.dupe(u8, team) else null;
                ctx.credential_source = credential.source;
                ctx.account_id = if (credential.accountId()) |id| try arena.dupe(u8, id) else null;
            } else if (comptime @hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "queuedPromptCredential")) {
                if (app.auth.queuedPromptCredential()) |credential| {
                    ctx.api_key = if (credential.api_key) |key| try arena.dupe(u8, key) else "";
                    ctx.gateway_team = if (credential.gateway_team) |team| try arena.dupe(u8, team) else null;
                    ctx.credential_source = credential.source;
                    ctx.account_id = if (app.auth.accountId()) |id| try arena.dupe(u8, id) else null;
                }
            }
            const built = try arena.create(tool_runtime.BridgeContext);
            built.* = .{ .ctx = ctx };
            return built;
        }

        fn mcpCallPrompter(agent: *AppAgent) permission_prompter.Prompter {
            return .{
                .context = @ptrCast(agent),
                .request_fn = requestMcpCallPermission,
                .retain_grant_fn = retainMcpCallGrant,
                .person_answers = true,
            };
        }

        fn requestMcpCallPermission(
            raw: *anyopaque,
            alloc: Allocator,
            request: permission_request.PermissionRequest,
            _: ToolCall,
            review: ?*const diff.FileReview,
            _: ?[]const PermissionGrant,
        ) anyerror!permission_request.OwnedPermissionResponse {
            const agent: *AppAgent = @ptrCast(@alignCast(raw));
            return agent.worker.requestPermissionAnyTime(alloc, request, review);
        }

        fn retainMcpCallGrant(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(raw));
            try app_worker_runtime.Runtime(App).propagateGrant(app_agents_runtime.appOf(App, agent), agent, tool_name, target_path, shell_epoch);
        }

        pub fn appendStaticContextMessage(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            messages: *std.ArrayList(ChatMessage),
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !void {
            _ = ignored_list_entries;
            _ = max_list_entries;
            _ = max_read_file_bytes;
            _ = max_read_file_lines;
            _ = max_read_file_line_len;
            _ = max_command_output_bytes;
            _ = gateway_retry_count;
            _ = gateway_chat_url;
            try app.contextRegistry().appendDefaultStatic(.{
                .project_context = modelVisibleProjectContext(app, agent),
            }, arena, messages);
        }

        pub fn appendTransientRuntimeContextMessage(
            app: *App,
            agent: *AppAgent,
            arena: Allocator,
            model: []const u8,
            messages: *std.ArrayList(ChatMessage),
            ignored_list_entries: []const []const u8,
            max_list_entries: usize,
            max_read_file_bytes: usize,
            max_read_file_lines: usize,
            max_read_file_line_len: usize,
            max_command_output_bytes: usize,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
        ) !void {
            _ = ignored_list_entries;
            _ = max_list_entries;
            _ = max_read_file_bytes;
            _ = max_read_file_lines;
            _ = max_read_file_line_len;
            _ = max_command_output_bytes;
            _ = gateway_retry_count;
            _ = gateway_chat_url;
            const permission_snapshot = app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent);
            const host_workspace = appHostWorkspaceInfo(app);
            const workspace = turnWorkspace(app);
            const subagents: ?[]const u8 = if (comptime agents.hasAgentField(App, "session_persistence"))
                if (app_session_runtime.Runtime(App).ownSubagentHost(agent)) |team_host| try team_host.teamNote(arena, agent.worker.activeTurnId()) else null
            else
                null;
            const turn_selection = agent.worker.activeTurnSelection();
            var runs_at: types.ReasoningEffort = .auto;
            if (turn_selection) |selection| {
                runs_at = model_capabilities.effectiveEffort(app_callbacks.Bindings(App).agentAvailableModelCapabilities(@ptrCast(agent), model), selection.effort);
            }
            try app.contextRegistry().appendDefaultTransient(.{
                .workspace_root = workspace.root,
                .host_workspace = if (host_workspace) |info| .{
                    .root = info.root(),
                    .cwd = info.cwd(),
                    .home = info.home(),
                } else null,
                .access_scope = workspace.access_scope,
                .interactive = true,
                .permission_mode = permission_snapshot.mode,
                .model = model,
                .subagents = subagents,
                .turn_selection = if (turn_selection) |*selection| .{
                    .provider = selection.provider.label(),
                    .effort = runs_at.label(),
                    .fast_mode = selection.fast_mode,
                    .ultrafast_mode = selection.ultrafast_mode,
                } else null,
            }, arena, messages);
        }

        pub fn refreshProjectContext(app: *App, agent: *AppAgent) context_contract.ProviderError!void {
            agent.context_snapshot.deinit(app.alloc);
            if (!app.context_enabled) return;

            const workspace = turnWorkspace(app);
            var instructions = instructionFilterState(app, agent);
            agent.context_snapshot = app.contextRegistry().gatherDefaultSnapshot(app.alloc, .{
                .workspace_root = workspace.root,
                .access_scope = workspace.access_scope,
                .instruction_filter = instructions.filter(),
                .context_limits = if (comptime @hasField(App, "context_limits")) app.context_limits else .{},
            }) catch |err| {
                debug_trace.logf("context", "gather failed err={s}", .{@errorName(err)});
                return err;
            };
            if (comptime @hasDecl(App, "writeDomainNotice")) {
                for (agent.context_snapshot.notices) |notice| {
                    const should_emit = if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice"))
                        try agent.session.claimContextNotice(app.alloc, notice)
                    else
                        true;
                    if (should_emit) {
                        const body = try types.renderContextNoticeBody(app.alloc, notice);
                        defer app.alloc.free(body);
                        app.writeDomainNotice(.{
                            .topic = "context",
                            .tone = .warning,
                            .body = body,
                            .visibility = .full_only,
                        }, true) catch return error.WriteFailed;
                    }
                }
            }
        }

        pub fn ensureProjectContext(app: *App, agent: *AppAgent) context_contract.ProviderError!void {
            if (agent.context_snapshot.contribution != null) return;
            try refreshProjectContext(app, agent);
        }

        pub fn ensureProjectContextForMail(app: *App, agent: *AppAgent) void {
            ensureProjectContext(app, agent) catch |err| {
                debug_trace.logf("context", "message turn has no project instructions err={s}", .{@errorName(err)});
                if (comptime !@hasDecl(App, "writeDomainNotice")) return;
                var buffer: [256]u8 = undefined;
                const body = std.mem.print(&buffer, "fx could not read the project instructions ({s}); this turn goes out without them. Check the workspace instruction files, then send a message to go on.", .{@errorName(err)}) catch "fx could not read the project instructions; this turn goes out without them. Check the workspace instruction files, then send a message to go on.";
                app.writeDomainNotice(.{ .topic = "context", .tone = .neutral, .body = body }, true) catch |write_err|
                    debug_trace.logf("context", "event=missing_instructions_notice_failed err={s}", .{@errorName(write_err)});
            };
        }

        pub fn processQueuedPrompt(
            app: *App,
            agent: *AppAgent,
            queued_job: worker_runtime.QueuedPrompt,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
            failure_provenance: ?*?compaction_activity.ErrorProvenance,
        ) !void {
            if (failure_provenance) |out| out.* = null;
            var job = queued_job;
            var snapshot_ownership = worker_runtime.ActivePromptSnapshotOwnership.init(job.images);
            agent.worker.beginActivePromptSnapshots(&snapshot_ownership);
            defer agent.worker.endActivePromptSnapshots(&snapshot_ownership);
            agent.worker.active_context_snapshot = &job.context_snapshot;
            defer agent.worker.active_context_snapshot = null;
            agent.worker.setActiveAgentTurnSettings(job.agent_settings);
            defer agent.worker.clearActiveAgentTurnSettings();
            agent.worker.setActiveTurnSelection(worker_runtime.ActiveTurnSelection.init(job.provider, job.agent_settings));
            defer agent.worker.clearActiveTurnSelection();
            var preflight_context_notices: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
            defer preflight_context_notices.deinit();
            for (job.context_snapshot.notices) |notice| {
                try appendClaimedContextNotice(agent, &preflight_context_notices.writer, notice);
            }

            var skill_catalog = app.skills.acquireCatalog();
            defer skill_catalog.deinit();
            const explicit_bindings = try std.heap.c_allocator.alloc(skill_invocation.ExplicitBinding, job.skill_bindings.len);
            defer std.heap.c_allocator.free(explicit_bindings);
            for (job.skill_bindings, 0..) |binding, index| {
                explicit_bindings[index] = .{ .name = binding.name, .path = binding.path };
            }
            if (preflight_context_notices.written().len > 0) {
                try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                    .topic = "context",
                    .tone = .warning,
                    .body = preflight_context_notices.written(),
                    .visibility = .full_only,
                });
            }
            var tool_projection = try turnToolProjection(app, agent, std.heap.c_allocator, job.permission_mode);
            defer tool_projection.deinit(std.heap.c_allocator);
            const session_child_capability =
                if (comptime agents.hasAgentField(App, "session_persistence"))
                    app_session_runtime.Runtime(App).childCapability(agent)
                else
                    null;

            var deps = app_callbacks.Bindings(App).agentRuntimeDeps(app, agent);
            if (comptime @hasDecl(App, "providerSet")) deps.agent_stream_provider = app.providerSet().select(job.provider).agent_stream_or_unavailable();
            deps.cache_warmer = cacheWarmerFor(app, agent);
            deps.compaction_failure = failure_provenance;
            if (childRun(agent)) |run| deps.live_tool_authority = childLiveToolAuthority(run);
            const semantic_presentation = app_callbacks.Bindings(App).semanticPresentationSink(agent);
            var config = buildQueuedPromptConfig(
                app,
                agent,
                job,
                .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
                explicit_bindings,
                gateway_retry_count,
                gateway_chat_url,
                &tool_projection,
                session_child_capability,
            );
            var toolbox_arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer toolbox_arena_state.deinit();
            if (comptime @hasDecl(App, "mcpServerNames")) {
                const toolbox_arena = toolbox_arena_state.allocator();
                config.toolbox_mcp_servers = try allowedMcpServers(toolbox_arena, try app.mcpServerNames(toolbox_arena), instanceMcpProfile(agent));
            }
            if (comptime @hasField(App, "toolbox_behind")) config.toolbox_behind = tool_projection.toolbox_builtins;
            var child_tools = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer child_tools.deinit();
            if (childRun(agent)) |run| {
                const shown: subagent_agent_adapter.Shown = .{ .admitted = .{
                    .tools = run.admission.tool_names,
                    .starts_subagents = app_session_runtime.Runtime(App).ownSubagentHost(agent) != null,
                } };
                config.advertised_tool_names = try subagent_agent_adapter.childToolNames(
                    child_tools.allocator(),
                    config.advertised_tool_names,
                    deps.tool_registry,
                    shown,
                );
                config.advertised_functions = try subagent_agent_adapter.childFunctions(
                    child_tools.allocator(),
                    config.advertised_functions,
                    deps.tool_registry,
                    shown,
                );
                if (comptime @hasField(App, "toolbox_behind")) config.toolbox_behind = try subagent_agent_adapter.childToolNames(
                    child_tools.allocator(),
                    config.toolbox_behind,
                    deps.tool_registry,
                    shown,
                );
                if (!admittedTool(run, "vision")) config.provider_capabilities.vision_fallback = false;
            }
            const process_result = agent_runtime.processAgentPrompt(&agent.session.agent, &deps, semantic_presentation, lifecycleContext(app, agent), config, job);
            try process_result;
        }

        fn cacheWarmerFor(app: *App, agent: *AppAgent) ?*@import("../agent/runtime/cache_warmer.zig").Warmer {
            if (comptime @import("builtin").is_test or !@hasField(App, "cache_warming")) return null;
            if (!app.cache_warming) return null;
            return agent.session.cacheWarmer();
        }

        pub fn processContextCompaction(
            app: *App,
            agent: *AppAgent,
            job: worker_runtime.ContextCompactionTask,
            gateway_retry_count: usize,
            failure_provenance: ?*?compaction_activity.ErrorProvenance,
        ) anyerror!void {
            if (failure_provenance) |out| out.* = null;
            const operation_id = job.operation_id orelse agent.worker.beginCompactionActivity(.manual, job.turn_id);
            agent.worker.runCompactionActivity(operation_id, .preparation);
            defer if (agent.worker.isCancelRequested()) {
                agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .cancelled });
            };
            compactWithActivity(app, agent, job, gateway_retry_count, operation_id) catch |err| {
                agent.worker.settleCompactionActivity(operation_id, compaction_activity.failure(err, .preparation, agent.worker.isCancelRequested()));
                if (failure_provenance) |out| out.* = .{ .operation_id = operation_id, .turn_id = job.turn_id, .err = err };
                return err;
            };
        }

        const ManualCompactionNote = struct {
            arena: std.mem.Allocator,
            deps: *const runtime_deps.AgentRuntimeDeps,
            model: []const u8,

            fn show(context: *anyopaque) anyerror!void {
                const self: *const ManualCompactionNote = @ptrCast(@alignCast(context));
                showManualCompactionNote(self.arena, self.deps, self.model);
            }
        };

        fn showManualCompactionNote(arena: std.mem.Allocator, deps: *const runtime_deps.AgentRuntimeDeps, model: []const u8) void {
            const note = agent_runtime.manualCompactionNote(arena, deps.agent_stream_provider, model, .escape_key) catch |err| {
                debug_trace.logf("context_compaction", "manual compaction note not built: {s}", .{@errorName(err)});
                return;
            } orelse return;
            deps.pushContextInformation(note) catch |err| {
                debug_trace.logf("context_compaction", "manual compaction note not shown: bytes={d} err={s}", .{ note.len, @errorName(err) });
            };
        }

        fn compactWithActivity(
            app: *App,
            agent: *AppAgent,
            job: worker_runtime.ContextCompactionTask,
            gateway_retry_count: usize,
            operation_id: compaction_activity.OperationId,
        ) anyerror!void {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var deps = app_callbacks.Bindings(App).agentRuntimeDeps(app, agent);
            deps.cache_warmer = cacheWarmerFor(app, agent);
            const provider_capabilities: provider_set.Bundle.Capabilities = if (comptime @hasDecl(App, "providerSet")) blk: {
                const bundle = app.providerSet().select(job.provider);
                deps.agent_stream_provider = bundle.agent_stream_or_unavailable();
                break :blk bundle.capabilities;
            } else .{};
            if (job.provider == .gateway and deps.agent_stream_provider.providerCompaction(job.model) != null) {
                if (!agent.session.agent.compactionRequestedFor(job.model)) showManualCompactionNote(arena, &deps, job.model);
                agent.session.agent.requestCompaction(job.model);
                agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .no_op, .scheduled = true });
                return;
            }
            const capabilities = deps.available_model_capabilities(deps.ctx, job.model);
            const settings = agent.worker.effectiveAgentTurnSettings();
            var provider_options = model_capabilities.resolveProviderOptionsForCapabilities(capabilities, settings.effort, settings.fast_mode);
            provider_options.prompt_caching = provider_capabilities.gateway_prompt_caching;
            if (job.provider == .gateway) {
                provider_options.provider_order = settings.provider_order;
                provider_options.provider_strict = settings.provider_strict;
            }
            var summary_model: agent_runtime.CompactorCaller = .{
                .stream_provider = deps.agent_stream_provider,
                .cooperative_transport_pulse = deps.cooperative_transport_pulse,
                .provider = job.provider,
                .model = job.model,
                .api_key = job.api_key,
                .credential_source = job.credential_source,
                .account_id = job.account_id,
                .gateway_team = job.gateway_team,
                .session_id = app_session_runtime.Runtime(App).activeSessionId(agent),
                .agent_trace = lifecycleContext(app, agent).agentTrace(),
                .retry_count = gateway_retry_count,
                .provider_options = provider_options,
                .max_output_tokens = model_capabilities.requestOutputTokens(capabilities),
                .capabilities_context = deps.ctx,
                .capabilities_fn = deps.available_model_capabilities,
                .renewal_deps = &deps,
            };
            defer summary_model.deinit();
            var user_hooks = runtime_user_hooks.TurnHooks.init(lifecycleContext(app, agent), &deps, job.turn_id, &agent.worker.worker_cancel_requested);
            if (comptime !host_target.is_wasm) {
                if (user_hooks.runtime) |rt| rt.refresh();
            }
            user_hooks.mode = app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode;
            const pre_compact = user_hooks.preCompact(arena, "manual");
            if (agent.worker.worker_cancel_requested.load(.seq_cst)) return;
            if (pre_compact.blocked_notice) |notice| {
                deps.pushHookNotice(.warning, notice) catch |err| {
                    debug_trace.logf("hooks", "compaction block notice dropped: {s}", .{@errorName(err)});
                };
                agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .no_op, .stopped_by_hook = true });
                return;
            }
            const refold = try agent_runtime.keptReasoningToRefold(arena, deps.agent_stream_provider, job.history);
            var note: ManualCompactionNote = .{ .arena = arena, .deps = &deps, .model = job.model };
            const result = agent_runtime.compactContext(arena, std.heap.c_allocator, &deps, .{
                .operation_id = operation_id,
                .activity_origin = .manual,
                .before_summary = .{ .context = &note, .run_fn = ManualCompactionNote.show },
                .instructions = pre_compact.instructions,
                .compactor = .{
                    .history = job.history,
                    .append_messages = session_runtime.appendHistoryChatMessages,
                    .size = agent_runtime.compactionSize(&agent.session.agent, capabilities, settings.auto_compact_percent, job.model),
                    .caller = summary_model.caller(),
                    .records = if (app_session_runtime.Runtime(App).childCapability(agent)) |capability| result_store.compactorStore(capability) else null,
                    .cancel_flag = &agent.worker.worker_cancel_requested,
                    .trace_ctx = .{ .turn_id = job.turn_id },
                    .toolbox_menu = try agent.session.agent.compactionToolboxMenu(app.alloc, arena, job.history),
                    .toolbox_name = toolbox.call_name,
                    .fold_every_turn = refold != null,
                },
            }) catch |err| {
                if (err == error.Cancelled and agent.worker.worker_cancel_requested.load(.seq_cst)) return;
                return @as(anyerror!void, err);
            };
            if (result) |value| user_hooks.postCompact(arena, "manual", value.cut.turns, value.model_text.len);
            if (result == null) {
                if (agent.session.agent.requested_compaction != null) debug_trace.logf("agent", "dropping the requested compaction: /compact found nothing to compact", .{});
                agent.session.agent.requested_compaction = null;
                agent.worker.settleCompactionActivity(operation_id, .{ .outcome = .no_op });
            }
        }

        pub fn lifecycleContext(app: *App, agent: *AppAgent) agent_runtime.LifecycleContext {
            if (childRun(agent)) |run| return .{
                .view = app.lifecycle_view,
                .scope = .{
                    .kind = .subagent,
                    .workspace_root = app.workspace_root,
                    .session_id = run.child_id,
                    .subagent_id = run.subagent_id,
                },
                .outcome_allocator = app.alloc,
                .user_hooks = userHooks(app),
                .trust_required = true,
                .parent_session_id = run.admission.parent_id,
            };
            return .{
                .view = app.lifecycle_view,
                .scope = .{
                    .kind = .interactive,
                    .workspace_root = app.workspace_root,
                    .session_id = if (comptime agents.hasAgentField(App, "session_persistence"))
                        app_session_runtime.Runtime(App).activeSessionId(agent)
                    else
                        null,
                },
                .outcome_allocator = app.alloc,
                .user_hooks = userHooks(app),
                .trust_required = true,
            };
        }

        fn userHooks(app: *App) ?*runtime_lifecycle.UserHooksRuntime {
            if (comptime host_target.is_wasm) {
                return null;
            } else if (comptime @hasField(App, "user_hooks")) {
                return if (app.user_hooks) |*rt| rt else null;
            } else {
                return null;
            }
        }

        pub fn bindSubagentWorker(
            raw: ?*anyopaque,
            turn: *subagent_execution.TurnContext,
            cancel: *std.atomic.Value(bool),
        ) subagent_execution.ServiceError!void {
            const app: *App = @ptrCast(@alignCast(raw.?));
            var post = app_agents_runtime.Post{ .turn = turn };
            app_agents_runtime.postAndWait(&app.child_handoffs, &post, cancel) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Cancelled => error.Cancelled,
                error.Failed => error.ProviderFailed,
                error.ReceiverRestarting => error.ReceiverRestarting,
            };
        }

        pub fn runSubagentChild(
            raw: ?*anyopaque,
            turn: *subagent_execution.TurnContext,
            message: subagent_domain.QueuedMessage,
            admission: subagent_domain.AdmissionSnapshot,
            cancel: *std.atomic.Value(bool),
        ) subagent_execution.ServiceError!subagent_execution.RunOutcome {
            const app: *App = @ptrCast(@alignCast(raw.?));
            if (turn.hosted_worker == null) return error.ProviderFailed;
            var run = try prepareChildRun(app, turn, message, admission, cancel);
            var completion: agents.ChildRunCompletion = .{};
            run.completion = &completion;
            var post = app_agents_runtime.Post{
                .turn = turn,
                .run = run,
                .message = message.content,
                .continues_yielded = if (comptime runtime_profile.allows(App, .auto_upgrade)) message.continues_yielded else false,
            };
            defer if (post.run) |*unsent| {
                unsent.completion = null;
                unsent.turn = null;
                unsent.deinit(app.alloc);
            };
            app_agents_runtime.postAndWait(&app.child_handoffs, &post, cancel) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Cancelled => error.Cancelled,
                error.Failed => error.ProviderFailed,
                error.ReceiverRestarting => error.ReceiverRestarting,
            };
            return switch (app_agents_runtime.waitForCompletion(&completion, cancel, turn.workerRuntime())) {
                .completed => .completed,
                .cancelled => error.Cancelled,
                .failed => error.ProviderFailed,
            };
        }

        const ChildRunBase = struct {
            admission: subagent_domain.AdmissionSnapshot,
            system_prompt: []u8,
            credential: ?credentials.Credential,
        };

        fn prepareChildRunBase(
            app: *App,
            child_id: []const u8,
            resolver: *subagent_authority.Resolver,
            overlay: []const u8,
            admission: subagent_domain.AdmissionSnapshot,
            turn: ?*subagent_execution.TurnContext,
            cancel: ?*std.atomic.Value(bool),
        ) subagent_execution.ServiceError!ChildRunBase {
            const alloc = app.alloc;
            const root = rootInstanceOfChild(app, child_id);
            const base_context = app.subagentToolContextForAdmission(root, admission);
            var credential: ?credentials.Credential = null;
            errdefer if (credential) |*value| value.deinit(alloc);
            if (admission.provider == .configured or
                !model_provider.authorizesCredential(admission.provider, base_context.credential_source))
            {
                var refresh_transport: oauth_transport.Cancellable = undefined;
                const transport: oauth_transport.Provider = if (cancel) |flag| blk: {
                    refresh_transport = .{ .inner = base_context.oauth_transport, .cancel_flag = flag, .cancel_until_sent = true };
                    break :blk refresh_transport.provider();
                } else base_context.oauth_transport;
                credential = auth_runtime.prepareCredential(
                    alloc,
                    transport,
                    base_context.secret_store,
                    admission.provider,
                    base_context.credential_source,
                ) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (err == error.Cancelled) return error.Cancelled;
                    if (turn) |value| value.setFailureDiagnostic("model_credential_resolution_failed", @errorName(err));
                    return error.ProviderFailed;
                };
                if (credential == null) {
                    if (turn) |value| value.setFailureDiagnostic("model_credential_missing", admission.model);
                    return error.ProviderFailed;
                }
            }
            var prompt_arena = std.heap.ArenaAllocator.init(alloc);
            defer prompt_arena.deinit();
            const system_prompt = try alloc.dupe(u8, try subagent_agent_adapter.childSystemPrompt(
                prompt_arena.allocator(),
                subagent_agent_adapter.childProfile(resolver, child_id),
                app.promptPolicy(root).system_prompt,
                try childRole(app, prompt_arena.allocator(), child_id, resolver, turn),
                overlay,
            ));
            errdefer alloc.free(system_prompt);
            const owned_admission = admission.clone(alloc) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.AdmissionFailed,
            };
            return .{ .admission = owned_admission, .system_prompt = system_prompt, .credential = credential };
        }

        fn childRole(
            app: *App,
            arena: Allocator,
            child_id: []const u8,
            resolver: *subagent_authority.Resolver,
            turn: ?*subagent_execution.TurnContext,
        ) Allocator.Error!subagent_agent_adapter.Role {
            var role: subagent_agent_adapter.Role = .{
                .name = if (turn) |value| value.child_name orelse child_id else child_id,
                .parent = profiles.main_name,
            };
            if (comptime !@hasField(App, "child_agents")) return role;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (app.child_agents.items) |child| {
                if (std.mem.eql(u8, child.id, child_id) and child.name.len > 0) role.name = try arena.dupe(u8, child.name);
                if (child.agent.role != .subagent) continue;
                const own_host = child.agent.session_persistence.subagent_host orelse continue;
                if (own_host.authorityResolver() == resolver) role.parent = try arena.dupe(u8, child.displayName());
            }
            return role;
        }

        fn rootInstanceOfChild(app: *App, child_id: []const u8) *AppAgent {
            if (comptime !@hasField(App, "child_agents")) return &app.main_agent;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (app.child_agents.items) |child| {
                if (std.mem.eql(u8, child.id, child_id)) return child.agent.root_instance orelse &app.main_agent;
            }
            return &app.main_agent;
        }

        fn freeChildRunBase(alloc: Allocator, base: *ChildRunBase) void {
            base.admission.deinit(alloc);
            alloc.free(base.system_prompt);
            if (base.credential) |*value| value.deinit(alloc);
        }

        fn prepareChildRun(
            app: *App,
            turn: *subagent_execution.TurnContext,
            message: subagent_domain.QueuedMessage,
            admission: subagent_domain.AdmissionSnapshot,
            cancel: *std.atomic.Value(bool),
        ) subagent_execution.ServiceError!agents.ChildRun {
            const alloc = app.alloc;
            const child_id = turn.child_id orelse return error.AdmissionFailed;
            const work_id = turn.active_work_id orelse return error.AdmissionFailed;
            const resolver = turn.live_authority orelse return error.AdmissionFailed;
            var base = try prepareChildRunBase(app, child_id, resolver, message.system_prompt_overlay, admission, turn, cancel);
            errdefer freeChildRunBase(alloc, &base);
            const owned_child_id = try alloc.dupe(u8, child_id);
            errdefer alloc.free(owned_child_id);
            const owned_work_id = try alloc.dupe(u8, work_id);
            errdefer alloc.free(owned_work_id);
            const intent = try alloc.dupe(u8, message.root_user_intent_context);
            errdefer alloc.free(intent);
            const messages = try alloc.alloc([]u8, message.root_user_messages.len);
            var copied: usize = 0;
            errdefer {
                for (messages[0..copied]) |value| alloc.free(value);
                alloc.free(messages);
            }
            for (message.root_user_messages) |value| {
                messages[copied] = try alloc.dupe(u8, value);
                copied += 1;
            }
            return .{
                .child_id = owned_child_id,
                .admission = base.admission,
                .authority_resolver = resolver,
                .system_prompt = base.system_prompt,
                .credential = base.credential,
                .root_user_intent_context = intent,
                .root_user_messages = messages,
                .root_user_evidence_complete = message.root_user_evidence_complete,
                .work_id = owned_work_id,
                .turn = turn,
            };
        }

        pub fn prepareOwnTurnRun(
            app: *App,
            child_id: []const u8,
            resolver: *subagent_authority.Resolver,
            instructions: []const u8,
            admission: subagent_domain.AdmissionSnapshot,
        ) subagent_execution.ServiceError!agents.ChildRun {
            var base = try prepareChildRunBase(app, child_id, resolver, instructions, admission, null, null);
            errdefer freeChildRunBase(app.alloc, &base);
            return .{
                .child_id = try app.alloc.dupe(u8, child_id),
                .admission = base.admission,
                .authority_resolver = resolver,
                .system_prompt = base.system_prompt,
                .credential = base.credential,
            };
        }

        fn appendClaimedContextNotice(agent: *AppAgent, writer: *std.Io.Writer, notice: []const u8) !void {
            const should_emit = if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice"))
                try agent.session.claimContextNotice(std.heap.c_allocator, notice)
            else
                true;
            if (!should_emit) return;
            if (writer.buffered().len > 0 and !std.mem.endsWith(u8, writer.buffered(), "\n")) {
                try writer.writeByte('\n');
            }
            const body = try types.renderContextNoticeBody(std.heap.c_allocator, notice);
            defer std.heap.c_allocator.free(body);
            try writer.writeAll(body);
        }

        fn parentRunOf(child_run: ?*agents.ChildRun, job: worker_runtime.QueuedPrompt) ?*agents.ChildRun {
            const run = child_run orelse return null;
            if (!run.startedByParent()) return null;
            const work_id = job.work_id orelse return null;
            return if (std.mem.eql(u8, work_id, run.work_id)) run else null;
        }

        fn buildQueuedPromptConfig(
            app: *App,
            agent: *AppAgent,
            job: worker_runtime.QueuedPrompt,
            catalog: skill_invocation.Catalog,
            bindings: []const skill_invocation.ExplicitBinding,
            gateway_retry_count: usize,
            gateway_chat_url: []const u8,
            tool_projection: *const tool_projection_mod.EffectiveToolProjection,
            session_child_capability: ?*session_child_store.SessionChildCapability,
        ) agent_runtime.Config {
            const prompt_policy = app.promptPolicy(agent);
            const workspace = turnWorkspace(app);
            const child_run = childRun(agent);
            const parent_run = parentRunOf(child_run, job);
            return .{
                .system_prompt = if (child_run) |run|
                    if (run.system_prompt.len > 0) run.system_prompt else prompt_policy.system_prompt
                else
                    prompt_policy.system_prompt,
                .model_prompt_overlay = prompt_policy.modelPromptOverlay(job.model),
                .skill_catalog = catalog,
                .skill_bindings = bindings,
                .gateway_retry_count = gateway_retry_count,
                .gateway_chat_url = gateway_chat_url,
                .advertised_tool_names = tool_projection.advertised_names,
                .advertised_functions = tool_projection.advertised_functions,
                .provider_capabilities = if (comptime @hasDecl(App, "providerSet"))
                    app.providerSet().select(job.provider).capabilities
                else if (job.provider == .gateway)
                    .{ .fx_search = true, .vision_fallback = true }
                else
                    .{},
                .custom_tool_guidance = tool_projection.custom_guidance,
                .agent_step_limit = app.agent_step_limit,
                .max_tool_result_bytes = job.agent_settings.max_tool_result_bytes,
                .auto_compact_percent = job.agent_settings.auto_compact_percent,
                .cancel_flag = &agent.worker.worker_cancel_requested,
                .recovery_continue_flag = &agent.worker.recovery_continue_requested,
                .recovery_sign_in_closed_flag = &agent.worker.recovery_sign_in_closed,
                .yield_flag = agent.worker.restartFlag(),
                .review_enabled = false,
                .fast_mode = job.agent_settings.fast_mode,
                .ultrafast_mode = job.agent_settings.ultrafast_mode,
                .effort = job.agent_settings.effort,
                .effort_if_unlisted = job.agent_settings.effort_if_unlisted,
                .provider_order = if (job.provider == .gateway) job.agent_settings.provider_order else &.{},
                .provider_strict = job.provider == .gateway and job.agent_settings.provider_strict,
                .first_call_tool_choice = job.agent_settings.first_call_tool_choice,
                .workspace_root = workspace.root,
                .access_scope = workspace.access_scope,
                .session_child_capability = session_child_capability,
                .context_limits = if (comptime @hasField(App, "context_limits")) app.context_limits else .{},
                .origin = if (parent_run != null) .subagent else .root,
                .root_user_intent_context = if (parent_run) |run| run.root_user_intent_context else "",
                .root_user_messages = if (parent_run) |run| run.root_user_messages else &.{},
                .root_user_evidence_complete = if (parent_run) |run| run.root_user_evidence_complete else false,
                .subagent_id = if (parent_run) |run| run.subagent_id else 0,
            };
        }
    };
}

const ToolActionState = enum { active, completed, denied };

fn formatToolAction(
    ctx: tool_runtime.Context,
    arena: Allocator,
    model_call: ToolCall,
    display_target: ?[]const u8,
    state: ToolActionState,
    denied_label: ?[]const u8,
) ![]const u8 {
    const call = try toolbox.shownBuiltinRun(arena, ctx.tool_registry, model_call) orelse model_call;
    if (std.mem.eql(u8, call.name, "web_search") or tool_presentation.isProviderSearchAlias(call.name)) {
        return formatWebSearchAction(arena, call, state, denied_label);
    }
    const spec = ctx.tool_registry.lookup(call.name) orelse {
        if (dynamicMcpActionLabel(state)) |label| {
            if (mcpToolAvailable(ctx, call.name)) {
                return formatToolActionValue(arena, label, call.name);
            }
        }
        return formatMissingSpecToolAction(arena, state, denied_label, call.name);
    };
    if (try tool_presentation.formatRunCommandActivity(arena, ctx.tool_registry, ctx.workspace_root, call)) |activity| {
        defer arena.free(activity.detail);
        const base_label = if (activity.compatibility_tool) |compatibility_tool|
            specLabel(compatibility_tool, state, denied_label)
        else if (try ownCommandLabel(arena, spec, call, state, denied_label)) |own|
            own
        else switch (state) {
            .active => "Running",
            .completed => "Ran",
            .denied => denied_label.?,
        };
        const label = if (activity.compatibility_tool == null)
            try tool_presentation.formatCommandPlacementLabel(arena, base_label, call.command_placement)
        else
            base_label;
        return formatCommandActionValue(
            arena,
            label,
            activity.detail,
        );
    }
    if (std.mem.eql(u8, call.name, "write_file") or
        std.mem.eql(u8, call.name, "edit_file"))
    {
        return formatToolActionValue(
            arena,
            specLabel(spec, state, denied_label),
            display_target orelse try mutationPathFromArgs(arena, ctx.workspace_root, call) orelse spec.label_arg_default,
        );
    }
    var subagent_call = call;
    if (display_target) |target| subagent_call.resolved_display_target = target;
    if (try tool_presentation.subagentAction(arena, subagent_call, switch (state) {
        .active => .active,
        .completed => .completed,
        .denied => .{ .stopped = denied_label.? },
    })) |action| {
        defer action.deinit(arena);
        return formatToolActionValue(arena, action.label, action.detail);
    }
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch {
        return formatInvalidArgsToolAction(arena, state, denied_label);
    };

    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    const value = display_target orelse
        call.resolved_display_target orelse
        tool_dispatch.presentationLabelValue(presentation, args) orelse
        presentation.label_arg_default;
    return formatToolActionValue(arena, presentationLabel(presentation, state, denied_label), value);
}

fn mutationPathFromArgs(arena: Allocator, workspace_root: []const u8, call: ToolCall) !?[]const u8 {
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch return null;
    const path = tool_args.optionalStringArg(args, "path") orelse return null;
    if (path.len == 0) return null;
    const shown = try permissions.displayTargetForPolicy(arena, workspace_root, path, .path_create_parent);
    return (try text_utils.encodeTerminalSafe(arena, shown, diff.max_encoded_label_bytes)).bytes;
}

fn formatWebSearchAction(arena: Allocator, call: ToolCall, state: ToolActionState, denied_label: ?[]const u8) ![]const u8 {
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch {
        return formatInvalidArgsToolAction(arena, state, denied_label);
    };
    const label = switch (state) {
        .active => "Searching",
        .completed => "Searched",
        .denied => denied_label.?,
    };
    return formatToolActionValue(arena, label, try tool_presentation.formatWebSearchActionDetail(arena, args));
}

fn formatMissingSpecToolAction(arena: Allocator, state: ToolActionState, denied_label: ?[]const u8, name: []const u8) ![]const u8 {
    return switch (state) {
        .active => formatToolActionValue(arena, "Working", name),
        .completed => formatToolActionValue(arena, "Completed", name),
        .denied => formatToolActionValue(arena, denied_label.?, name),
    };
}

fn formatInvalidArgsToolAction(arena: Allocator, state: ToolActionState, denied_label: ?[]const u8) ![]const u8 {
    return switch (state) {
        .active => arena.print("● Working…\x1b[0m", .{}),
        .completed => formatToolActionValue(arena, "Completed", "tool call"),
        .denied => formatToolActionValue(arena, denied_label.?, "tool call"),
    };
}

fn formatToolActionValue(arena: Allocator, label: []const u8, value: []const u8) ![]const u8 {
    return tool_presentation.formatToolActionValue(arena, label, value);
}

fn formatCommandActionValue(arena: Allocator, label: []const u8, command: []const u8) ![]const u8 {
    const theme = shared_theme.current();
    const profile = code_highlight_languages.resolve("sh") orelse
        return formatToolActionValue(arena, label, command);
    const highlighted = try code_highlight.highlight(
        arena,
        command,
        profile,
        if (theme.light) .light else .dark,
        theme.tool_stdout_style,
    );
    return arena.print("● {s}\x1b[0m {s}\x1b[0m", .{ label, highlighted });
}

fn ownCommandLabel(
    arena: Allocator,
    spec: *const tool_dispatch.Tool,
    call: ToolCall,
    state: ToolActionState,
    denied_label: ?[]const u8,
) !?[]const u8 {
    if (std.mem.eql(u8, call.name, "shell") or spec.presentation_fn == null) return null;
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return presentationLabel(tool_dispatch.presentationForArgs(spec.*, args), state, denied_label);
}

fn specLabel(spec: *const tool_dispatch.Tool, state: ToolActionState, denied_label: ?[]const u8) []const u8 {
    return switch (state) {
        .active => spec.action_label,
        .completed => spec.completed_action_label,
        .denied => denied_label.?,
    };
}

fn presentationLabel(presentation: tool_dispatch.CallPresentation, state: ToolActionState, denied_label: ?[]const u8) []const u8 {
    return switch (state) {
        .active => presentation.action_label,
        .completed => presentation.completed_action_label,
        .denied => denied_label.?,
    };
}

fn dynamicMcpActionLabel(state: ToolActionState) ?[]const u8 {
    return switch (state) {
        .active => tool_presentation.mcp_running_label,
        .completed => tool_presentation.mcp_ran_label,
        .denied => null,
    };
}

fn mcpToolAvailable(ctx: tool_runtime.Context, name: []const u8) bool {
    var advertised = false;
    for (ctx.advertised_dynamic_tool_names) |advertised_name| {
        if (std.mem.eql(u8, advertised_name, name)) {
            advertised = true;
            break;
        }
    }
    if (!advertised) return false;
    const raw_ctx = ctx.mcp_ctx orelse return false;
    const has_tool = ctx.mcp_has_tool orelse return false;
    return has_tool(raw_ctx, name, ctx.mcp_access);
}

const test_ignored_list_entries = [_][]const u8{ ".git", "zig-out" };
const test_gateway_chat_url = "https://gateway.test/chat";
const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.web_search,
    test_builtin_tools.shell,
    test_builtin_tools.grep_files,
    test_builtin_tools.install_skill,
    test_builtin_tools.subagent,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };

fn gatherTestProjectContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendTestStaticContext(input: context_contract.StaticContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
    const content = try alloc.print("provider static:{s}", .{input.project_context});
    try messages.append(alloc, .{ .role = .system, .content = content });
}

fn appendTestTransientContext(input: context_contract.TransientContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
    const content = try alloc.print(
        "provider transient:{s}:{s}",
        .{ input.workspace_root, @tagName(input.permission_mode) },
    );
    try messages.append(alloc, .{ .role = .system, .content = content });
}

const test_context_provider = context_contract.Provider{
    .id = "test.default_context",
    .gather_project_context_fn = gatherTestProjectContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendTestStaticContext,
    .append_transient_fn = appendTestTransientContext,
};
const test_context_registry = context_contract.Registry{ .default_provider = test_context_provider };
const test_prompt_policy = prompt_policy_contract.Policy{
    .system_prompt = "test system prompt",
    .model_prompt_overlay_fn = struct {
        fn overlay(model: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, model, "test-model")) "test model overlay" else null;
        }
    }.overlay,
};

const RefreshContextApp = struct {
    alloc: Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    context_enabled: bool,
    main_agent: struct {
        context_snapshot: context_contract.GatheredContextSnapshot,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
    },
    context_registry: context_contract.Registry,
    context_notices: std.ArrayList(u8) = .empty,
    context_notice_tone: ?types.NoticeTone = null,
    context_notice_visibility: ?types.NoticeVisibility = null,
    host_info: ?js_host_workspace.Info = null,

    fn contextRegistry(self: *const RefreshContextApp) context_contract.Registry {
        return self.context_registry;
    }

    pub fn workspaceHostInfo(self: *const RefreshContextApp) ?*const js_host_workspace.Info {
        return if (self.host_info) |*info| info else null;
    }

    fn deinit(self: *RefreshContextApp) void {
        self.agent().context_snapshot.deinit(self.alloc);
        self.context_notices.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
    }

    pub fn writeDomainNotice(self: *RefreshContextApp, notice: types.SemanticNotice, _: bool) !void {
        self.context_notice_tone = notice.tone;
        self.context_notice_visibility = notice.visibility;
        try self.context_notices.appendSlice(self.alloc, notice.body);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn makeTestContextSnapshot(alloc: Allocator, provider_id: []const u8, content: []const u8) !context_contract.GatheredContextSnapshot {
    const owned_provider_id = try alloc.dupe(u8, provider_id);
    errdefer alloc.free(owned_provider_id);
    return .{ .contribution = .{
        .provider_id = owned_provider_id,
        .content = try alloc.dupe(u8, content),
    } };
}

const ProjectionBarrier = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    entered: bool = false,
    released: bool = false,
    finished: bool = false,

    fn wait(self: *ProjectionBarrier) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.entered = true;
        self.changed.broadcast(io);
        while (!self.released) self.changed.waitUncancelable(io, &self.mutex);
    }

    fn release(self: *ProjectionBarrier) void {
        self.set(&self.released);
    }

    fn finish(self: *ProjectionBarrier) void {
        self.set(&self.finished);
    }

    fn awaitEntered(self: *ProjectionBarrier, timeout_ms: i64) bool {
        const io = io_mod.getIo();
        const deadline = io_mod.milliTimestamp() + timeout_ms;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.entered and !self.finished) {
            const left = deadline - io_mod.milliTimestamp();
            if (left <= 0) break;
            self.changed.waitTimeout(io, &self.mutex, .{
                .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
        }
        return self.entered;
    }

    fn set(self: *ProjectionBarrier, flag: *bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        flag.* = true;
        self.changed.broadcast(io);
    }
};

const FakeApp = struct {
    alloc: Allocator,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    workspace_root: []const u8 = "/tmp/workspace",
    auth: auth_runtime.Runtime = .{},
    selected_model: std.ArrayList(u8) = .empty,
    selected_provider: model_provider.ProviderId = .gateway,
    permission_engine: permissions.PermissionEngine = .{},
    agent_step_limit: usize = 8,
    fast_mode: bool = true,
    main_agent: struct {
        effort: types.ReasoningEffort = types.ReasoningEffort.literal("high"),
        context_snapshot: context_contract.GatheredContextSnapshot,
        change_tracker: change_tracker.ChangeTracker = .{},
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 4 },
        session_persistence: app_session_runtime.Persistence = .{},
        worker: worker_runtime.WorkerRuntime = .{},
        child_run: ?agents.ChildRun = null,
    },
    skills_dir: []const u8 = "/tmp/skills",
    permission_state: app_permission_runtime.State = .{},
    skills: skill_runtime.Runtime = .{},
    append_context_count: usize = 0,
    snapshot_tools_count: usize = 0,
    snapshot_permission_mode: ?PermissionMode = null,
    snapshot_permission_rule_pattern: ?[]const u8 = null,
    snapshot_barrier: ?*ProjectionBarrier = null,
    snapshot_tools_error: ?anyerror = null,
    snapshot_custom_guidance: []const u8 = "",
    mcp_name: []const u8 = "mcp_lookup",
    mcp_has_tool_calls: usize = 0,
    mcp_result: []const u8 = "{\"ok\":true}",
    diff_blocks: usize = 0,
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{
        .provider = test_builtin_gateway.default_web_search_provider,
    }),
    web_search_models_path: []const u8 = "/models",
    lifecycle_runtime: hooks.Runtime,
    lifecycle_view: hooks.RuntimeView,
    tool_registry: tool_dispatch.Registry = test_tool_registry,
    context_registry: context_contract.Registry = test_context_registry,

    fn init(alloc: Allocator) !FakeApp {
        var lifecycle_runtime = hooks.Runtime.init(alloc);
        const lifecycle_view = lifecycle_runtime.freeze();
        var app = FakeApp{
            .alloc = alloc,
            .lifecycle_runtime = lifecycle_runtime,
            .lifecycle_view = lifecycle_view,
            .main_agent = .{ .context_snapshot = try makeTestContextSnapshot(alloc, "test.default_context", "project context") },
        };
        errdefer app.agent().context_snapshot.deinit(alloc);
        var credential = credentials.Credential{
            .token = try alloc.dupe(u8, "api-key"),
            .source = .ai_gateway_api_key,
        };
        defer credential.deinit(alloc);
        _ = app.auth.adoptCredential(alloc, &credential);
        errdefer app.auth.deinit(alloc);
        try app.selected_model.appendSlice(alloc, "test-model");
        return app;
    }

    pub fn toolRegistry(self: *const FakeApp, _: anytype) tool_dispatch.Registry {
        return self.tool_registry;
    }

    fn contextRegistry(self: *const FakeApp) context_contract.Registry {
        return self.context_registry;
    }

    pub fn mcpServerNames(_: *FakeApp, _: Allocator) ![]const []const u8 {
        return &.{};
    }

    fn promptPolicy(_: *const FakeApp, _: anytype) prompt_policy_contract.Policy {
        return test_prompt_policy;
    }

    pub fn agentStreamProvider(self: *const FakeApp, _: anytype) agent_stream_provider.Provider {
        return self.agent_stream_provider;
    }

    fn deinit(self: *FakeApp) void {
        self.auth.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        self.agent().context_snapshot.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        self.agent().session.deinit(self.alloc);
        self.agent().change_tracker.deinit(self.alloc);
        self.lifecycle_runtime.deinit();
    }

    fn wireMcp(self: *FakeApp, tc: *tool_runtime.Context) void {
        tc.mcp_ctx = @ptrCast(self);
        tc.mcp_has_tool = fakeHasTool;
        tc.mcp_call_tool = fakeCallTool;
    }

    fn fakeHasTool(raw: *anyopaque, name: []const u8, _: tool_mcp_runtime.Access) bool {
        const self: *FakeApp = @ptrCast(@alignCast(raw));
        self.mcp_has_tool_calls += 1;
        return std.mem.eql(u8, name, self.mcp_name);
    }

    fn fakeCallTool(raw: *anyopaque, arena: Allocator, name: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        const self: *FakeApp = @ptrCast(@alignCast(raw));
        if (!fakeHasTool(raw, name, .unrestricted)) return null;
        return .{ .model_output = try arena.dupe(u8, self.mcp_result) };
    }

    fn subagentToolContextForAdmission(
        self: *FakeApp,
        _: anytype,
        admission: subagent_domain.AdmissionSnapshot,
    ) tool_runtime.Context {
        return Runtime(FakeApp).toolContextForSubagent(
            self,
            self.agent(),
            &test_ignored_list_entries,
            100,
            1024,
            40,
            120,
            2048,
            2,
            test_gateway_chat_url,
            admission,
        );
    }

    fn snapshotModelToolProjection(
        self: *FakeApp,
        _: anytype,
        alloc: Allocator,
        permission_mode: PermissionMode,
    ) !tool_projection_mod.EffectiveToolProjection {
        self.snapshot_tools_count += 1;
        self.snapshot_permission_mode = permission_mode;
        if (self.snapshot_barrier) |barrier| barrier.wait();
        self.snapshot_permission_rule_pattern = if (self.permission_engine.rules.rules.len > 0)
            self.permission_engine.rules.rules[0].pattern
        else
            null;
        if (self.snapshot_tools_error) |err| return err;
        const advertised_names = try alloc.alloc([]const u8, 0);
        errdefer alloc.free(advertised_names);
        const advertised_functions = try alloc.alloc(model_tool_schema.FunctionSchema, 0);
        errdefer alloc.free(advertised_functions);
        const toolbox_builtins = try alloc.alloc([]const u8, 0);
        errdefer alloc.free(toolbox_builtins);
        return .{
            .advertised_names = advertised_names,
            .advertised_functions = advertised_functions,
            .custom_guidance = try alloc.dupe(u8, self.snapshot_custom_guidance),
            .toolbox_builtins = toolbox_builtins,
        };
    }

    pub fn snapshotSubagentModelToolProjection(
        self: *FakeApp,
        _: anytype,
        alloc: Allocator,
        permission_mode: PermissionMode,
        permission_rules: types.PermissionRuleSet,
    ) !tool_projection_mod.EffectiveToolProjection {
        self.snapshot_tools_count += 1;
        self.snapshot_permission_mode = permission_mode;
        if (self.snapshot_barrier) |barrier| barrier.wait();
        self.snapshot_permission_rule_pattern = if (permission_rules.rules.len > 0)
            permission_rules.rules[0].pattern
        else
            null;
        if (self.snapshot_tools_error) |err| return err;
        const advertised_names = try alloc.alloc([]const u8, 0);
        errdefer alloc.free(advertised_names);
        const advertised_functions = try alloc.alloc(model_tool_schema.FunctionSchema, 0);
        errdefer alloc.free(advertised_functions);
        const toolbox_builtins = try alloc.alloc([]const u8, 0);
        errdefer alloc.free(toolbox_builtins);
        return .{
            .advertised_names = advertised_names,
            .advertised_functions = advertised_functions,
            .custom_guidance = try alloc.dupe(u8, self.snapshot_custom_guidance),
            .toolbox_builtins = toolbox_builtins,
        };
    }

    pub fn appendRuntimeContextMessage(self: *FakeApp, _: anytype, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        self.append_context_count += 1;
        try Runtime(FakeApp).appendTransientRuntimeContextMessage(self, self.agent(), arena, model, messages, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn requestToolPermissionSync(self: *FakeApp, arena: Allocator, call: ToolCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant) !command_admission.PermissionOutcome {
        return Runtime(FakeApp).requestToolPermissionSync(self, self.agent(), arena, call, "", permission_mode, local_grants, null, null, &.{}, null, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn requestToolPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
        return Runtime(FakeApp).requestToolPermissionSync(self, self.agent(), arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn requestPreparedFileMutationPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
        return Runtime(FakeApp).requestPreparedFileMutationPermissionSync(self, self.agent(), arena, call, prepared, review_turn, permission_mode, local_grants, live_authority, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn validateToolCallTexts(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
        return Runtime(FakeApp).validateToolCallTexts(self, self.agent(), arena, call, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn checkToolAvailability(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) !?[]const u8 {
        return Runtime(FakeApp).checkToolAvailability(self, self.agent(), arena, call, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolAction(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) ![]const u8 {
        return Runtime(FakeApp).describeToolAction(self, self.agent(), arena, call, null, &.{}, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return Runtime(FakeApp).describeToolAction(self, self.agent(), arena, call, display_target, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionCompleted(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) ![]const u8 {
        return Runtime(FakeApp).describeToolActionCompleted(self, self.agent(), arena, call, null, &.{}, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionCompletedWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return Runtime(FakeApp).describeToolActionCompleted(self, self.agent(), arena, call, display_target, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionDenied(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, label: []const u8) ![]const u8 {
        return Runtime(FakeApp).describeToolActionDenied(self, self.agent(), arena, call, null, label, &.{}, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn describeToolActionDeniedWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return Runtime(FakeApp).describeToolActionDenied(self, self.agent(), arena, call, display_target, label, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn permissionTargetForCall(self: *FakeApp, arena: Allocator, call: ToolCall) ![]const u8 {
        return Runtime(FakeApp).permissionTargetForCall(self, self.agent(), arena, call, &.{}, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn permissionTargetForCallWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return Runtime(FakeApp).permissionTargetForCall(self, self.agent(), arena, call, advertised_dynamic_tool_names, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn executeToolCall(self: *FakeApp, _: anytype, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionResult {
        return Runtime(FakeApp).executeToolCall(self, self.agent(), request, &test_ignored_list_entries, 100, 1024, 40, 120, 2048, 2, test_gateway_chat_url);
    }

    pub fn executeToolCallWithAdvertised(self: *FakeApp, _: anytype, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionResult {
        return self.executeToolCall(&self.main_agent, request);
    }

    pub fn registerAndEmitDiffBlock(self: *FakeApp, payload: agent_runtime.DiffEntryPayload) !void {
        _ = payload;
        self.diff_blocks += 1;
    }

    pub fn formatToolExecutionErrorForAgent(self: *FakeApp, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        _ = self;
        return arena.print("Tool {s} failed: {s}", .{ tool_name, @errorName(err) });
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};
