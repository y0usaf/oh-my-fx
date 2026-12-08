const std = @import("std");
const toolbox = @import("toolbox.zig");
const observation = @import("../agent/runtime/observation.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const builtin_tools_built = build_options.builtin_tools;
const agent_stream_provider = @import("../agent/stream_provider.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const host_mod = @import("../hosts/host.zig");
const command_contract = @import("../execution/command_contract.zig");
const command_environment = @import("../execution/command_environment.zig");
const child_env = @import("../child_env/child_env.zig");
const session_layout = @import("../session/session_layout.zig");
const self_exe = @import("../shared/self_exe.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const tool_contracts = @import("../agent/runtime/tool_contracts.zig");
const result_commit = @import("result_commit.zig");
const vision_executor = @import("../agent/runtime/vision_executor.zig");
const image_provider = @import("../agent/runtime/image_provider.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const hooks = @import("../hooks/hooks.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const permissions = @import("../permissions/permissions.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const command_admission = @import("../permissions/command_admission.zig");
const sandbox_policy = @import("../runner/runner.zig");
const execution_router = @import("../execution/router.zig");
const subagent_model_contract = @import("../subagent/model_contract.zig");
const subagent_refusal = @import("../subagent/refusal.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_tool_provider = @import("../subagent/tool_provider.zig");
const session_runtime = @import("../session/session.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const session_child_store = @import("../session/session_child_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const text_utils = @import("../shared/text_utils.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const tool_admission = @import("tool_admission.zig");
const tool_args = @import("tool_args.zig");
const command_result_mapping = @import("command_result_mapping.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_specs = @import("tool_specs.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const compactor = @import("../compactor/compactor.zig");
const file_mutation_execution = @import("file_mutation_execution.zig");
const tool_mcp_registry = @import("tool_mcp_registry.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const mcp_call_capability = @import("mcp_call_capability.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const auto_classifier_context = @import("../permissions/auto_classifier_context.zig");
const capability_retrieval = @import("capability_retrieval.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const mcp_tool_lookup = @import("../mcp/tool_lookup.zig");
const tool_presentation = @import("tool_presentation.zig");
const shell_impl = @import("../../tools/shell/shell.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const web_fetch_runtime = @import("web_fetch_runtime.zig");
const web_fetch_artifacts = @import("../session/web_fetch_artifacts.zig");
const types = @import("../shared/types.zig");
const model_provider = @import("../config/model_provider.zig");
const provider_set = @import("../gateway/provider_set.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const context_contract = @import("../workspace/context_contract.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const test_builtin_gateway = if (builtin.is_test)
    @import("../../builtins/gateway.zig")
else
    struct {};
const js_host_workspace = @import("../hosts/js_host_workspace.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;

const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const ToolExecutionResult = tool_contracts.ToolExecutionResult;
const SessionRuntime = session_runtime.SessionRuntime;
const WorkerRuntime = worker_runtime.WorkerRuntime;

const helpers = struct {
    const requiredStringArg = tool_args.requiredStringArg;
    const parseToolArgsObject = tool_args.parseToolArgsObject;
};

const parseToolArgsObject = helpers.parseToolArgsObject;
const context_limits = @import("../config/context_limits.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const host_capabilities = @import("../hosts/host.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_managed_observer = @import("../terminal/managed_observer.zig");

pub const ToolLifecyclePublisher = struct {
    context: *anyopaque,
    push_fn: *const fn (*anyopaque, types.ToolLifecycleEvent) anyerror!void,
    save_bridge_call_fn: ?*const fn (*anyopaque, types.BridgeCallRecord) anyerror!void = null,

    pub fn push(self: ToolLifecyclePublisher, event: types.ToolLifecycleEvent) anyerror!void {
        return self.push_fn(self.context, event);
    }

    pub fn saveBridgeCall(self: ToolLifecyclePublisher, record: types.BridgeCallRecord) anyerror!void {
        const save = self.save_bridge_call_fn orelse return;
        return save(self.context, record);
    }
};

pub const Context = struct {
    observer: ?*observation.Observer = null,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    output_view: tool_dispatch.OutputView = .model,
    auto_compact_percent: u8 = compactor.default_percent,
    api_key: []const u8,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    gateway_team: ?[]const u8 = null,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    provider: model_provider.ProviderId = .gateway,
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .fx_search = true,
        .vision_fallback = true,
    },
    oauth_transport: oauth_transport.Provider = oauth_transport.unavailable_provider,
    secret_store: host_mod.SecretStore = host_mod.unavailable_secret_store,
    model: []const u8,
    reviewer_model: []const u8 = "",
    permission_review_turn: ?permission_auto_classifier.ReviewTurnContext = null,
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    current_turn_messages: []const ChatMessage = &.{},
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_models_path: []const u8 = "/v1/models",
    agent_step_limit: usize,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    effort: types.ReasoningEffort = .auto,
    provider_order: []const []const u8 = &.{},
    provider_strict: bool = false,
    first_call_tool_choice: types.ToolChoice = .auto,
    tool_registry: tool_dispatch.Registry = .{},
    host_tool_provider: ?tool_dispatch.HostToolProvider = null,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    subagent_caller_id: ?[]const u8 = null,
    user_turn_id: u64 = 0,
    permission_mode: PermissionMode,
    permission_grants: []const PermissionGrant,
    session_grants: []const PermissionGrant = &.{},
    permission_rules: types.PermissionRuleSet,
    permission_state_override: ?*const session_permission_state.State = null,
    worker: *WorkerRuntime,
    permission_prompter: ?permission_prompter.Prompter = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    session: *SessionRuntime,
    session_allocator: Allocator = std.heap.c_allocator,
    skills_dir: []const u8 = "",
    skill_locations: ?*const skill_contract.Locations = null,
    context_limits: context_limits.Values = .{},
    context_registry: context_contract.Registry,
    context_enabled: bool = true,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    output_chunk_presentation_group_id: ?types.ToolPresentationGroupId = null,
    output_chunk_ctx: *anyopaque,
    on_output_chunk: command_contract.CommandOutputCallback,
    command_artifact_dir: ?[]const u8 = null,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    terminal_client: ?*terminal_client_runtime.Runtime = null,
    managed_executions: ?*managed_execution.Runtime = null,
    monitors: ?*monitor.Registry = null,
    command_timeout_ms: ?usize = null,
    command_timeout_started_ms: ?i64 = null,
    command_replay_capture: ?*command_replay_store.Capture = null,
    command_replay_unavailable: bool = false,
    tracker: ?*change_tracker.ChangeTracker = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_has_tool: ?tool_mcp_runtime.HasToolFn = null,
    mcp_access_changed: ?tool_mcp_runtime.AccessChangedFn = null,
    mcp_validate_tool: ?tool_mcp_runtime.ValidateToolFn = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_snapshot_tool: ?tool_mcp_runtime.SnapshotToolFn = null,
    expected_mcp_runtime_generation: ?u64 = null,
    expected_mcp_binding: ?types.McpToolBinding = null,
    mcp_review_schema_json: ?[]const u8 = null,
    mcp_access: tool_mcp_runtime.Access = .unrestricted,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    mcp_call_agent: ?mcp_call_capability.AgentCapability = null,
    mcp_progress_ctx: ?*anyopaque = null,
    on_mcp_progress: ?*const fn (*anyopaque, types.ToolLifecycleId, []const u8) void = null,
    tool_progress_ctx: ?*anyopaque = null,
    on_tool_progress: ?*const fn (*anyopaque, types.ToolLifecycleId, []const u8) void = null,
    nested_tool_lifecycle: ?ToolLifecyclePublisher = null,
    subagent_status_renderer: ?types.SubagentStatusRenderer = null,
    advertised_dynamic_tool_names: []const []const u8 = &.{},
    toolbox_behind: []const []const u8 = &.{},
    toolbox_mcp_servers: []const []const u8 = &.{},
    permission_reviewer_provider: ?permission_auto_classifier.Provider = null,
    auto_classifier: permission_auto_classifier.Classifier =
        permission_auto_classifier.Classifier.disabled(),
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_search_runtime_ready: bool = false,
    web_search_backend: ?tool_dispatch.WebSearchBackend = null,
    web_search_progress_ctx: ?*anyopaque = null,
    on_web_search_progress: ?tool_dispatch.WebSearchProgressFn = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?tool_dispatch.WebFetchProgressFn = null,
    workspace_executor: ?js_host_workspace.Executor = null,
    host_sandbox_default: tool_admission.HostSandboxDefault = .none,
    sandbox_policy: ?*const sandbox_policy.Policy = null,
    model_capability_resolver: ?model_capabilities.Resolver = null,
    model_override_resolver: ?subagent_tool_host.ModelOverrideResolver = null,
    interactive: bool = true,
    remote_setup_allowed: bool = true,
    questions_go_to_parent: bool = false,
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    lifecycle_scope: hooks.Scope = .{
        .kind = .interactive,
        .workspace_root = "",
    },
    program_identity: ?child_env.Identity = null,
    agent_trace: ?agent_stream_provider.AgentTrace = null,

    pub fn programIdentity(self: Context) child_env.Identity {
        var identity = self.program_identity orelse child_env.Identity{ .session_id = self.lifecycle_scope.session_id };
        identity.parent_session_id = session_layout.outerChat();
        identity.executable = self_exe.programPath();
        return identity;
    }

    pub fn admissionInput(self: Context) tool_admission.Input {
        const observer = self.observer orelse if (self.permission_review_turn) |review| review.observer else null;
        var input: tool_admission.Input = .{
            .workspace_root = self.workspace_root,
            .access_scope = self.access_scope,
            .permission_review_turn = self.permission_review_turn,
            .permission_grants = self.permission_grants,
            .permission_rules = self.permission_rules,
            .session_permission_state = self.permission_state_override,
            .session_permission_state_provider = .{
                .context = @ptrCast(self.session),
                .snapshot_fn = snapshotSessionPermissionState,
            },
            .tool_registry = self.tool_registry,
            .worker = self.worker,
            .mcp_review_schema_json = self.mcp_review_schema_json,
            .permission_prompter = self.permission_prompter,
            .advertised_dynamic_tool_names = self.advertised_dynamic_tool_names,
            .mcp_runtime = mcpRuntimeCapabilities(self),
            .context_limits = self.context_limits,
            .auto_classifier = self.admissionAutoClassifier(),
            .terminal_review_context = if (builtin_tools_built) self.terminalReviewContext() else null,
            .review_result_store = .{
                .capability = self.session_child_capability,
                .result_dir = self.tool_result_dir,
            },
            .host_sandbox_default = self.host_sandbox_default,
            .sandbox_policy = self.sandbox_policy,
        };
        if (self.permission_state_override != null) {
            input.session_permission_state_provider = null;
        }
        if (input.permission_prompter) |*prompter| {
            prompter.observer = observer orelse prompter.observer;
            prompter.cancel_flag = self.cancel_flag orelse prompter.cancel_flag;
        }
        if (input.permission_review_turn) |*review| review.observer = observer;
        return input;
    }

    fn terminalReviewContext(self: Context) ?terminal_managed_observer.Context {
        return .{
            .alloc = self.session_allocator,
            .lifecycle_allocator = self.session_allocator,
            .terminal_client = self.terminal_client orelse return null,
            .managed_runtime = self.managed_executions orelse return null,
            .owner = self.session_child_capability orelse return null,
            .durable_session_id = self.lifecycle_scope.session_id orelse return null,
            .workspace_root = self.workspace_root,
            .transport_role = switch (self.lifecycle_scope.kind) {
                .interactive, .subagent => .interactive,
                .ask => .headless,
                .acp => .acp,
            },
            .max_output_bytes = self.max_command_output_bytes,
            .cancel_flag = runtimeCancelFlag(self),
        };
    }

    pub fn admissionInputWithLiveAuthority(
        self: Context,
        authority: ?tool_contracts.LiveToolAuthority,
    ) tool_admission.Input {
        var input = self.admissionInput();
        if (authority) |live| {
            input.permission_grants = live.grants;
            input.permission_rules = live.rules;
            input.session_permission_state = live.permission_state;
            if (live.permission_state != null) {
                input.session_permission_state_provider = null;
            }
            input.advertised_dynamic_tool_names = live.integrations;
        }
        return input;
    }

    fn admissionAutoClassifier(self: Context) permission_auto_classifier.Classifier {
        if (self.auto_classifier.enabled()) return self.auto_classifier;
        const reviewer = self.permission_reviewer_provider orelse
            return permission_auto_classifier.Classifier.disabled();
        return permission_auto_classifier.Classifier.withProvider(self.provider, reviewer, .{
            .credential = self.api_key,
            .credential_source = self.credential_source,
            .account_id = self.account_id,
            .tenant = self.gateway_team,
            .endpoint = self.gateway_chat_url,
            .reviewer_model = self.reviewer_model,
            .gateway_routing = self.gatewayRouting(),
            .cancel_flag = self.cancel_flag,
        });
    }

    pub fn gatewayRouting(self: *const Context) model_capabilities.GatewayRouting {
        return .on(self.provider, self.provider_order, self.provider_strict);
    }
};

fn snapshotSessionPermissionState(
    raw_session: *anyopaque,
    alloc: Allocator,
) !session_permission_state.State {
    const session: *SessionRuntime = @ptrCast(@alignCast(raw_session));
    return session.snapshotPermissionState(alloc);
}

fn registeredToolSpec(ctx: Context, name: []const u8) ?*const tool_specs.ToolSpec {
    return ctx.tool_registry.lookup(name);
}

fn providerDisablesTool(capabilities: provider_set.Bundle.Capabilities, name: []const u8) bool {
    return std.mem.eql(u8, name, "vision") and
        !capabilities.vision_fallback;
}

pub fn validateToolCallTexts(ctx: Context, arena: Allocator, call: ToolCall) !tool_contracts.ToolCallValidationTexts {
    if (providerDisablesTool(ctx.provider_capabilities, call.name)) {
        return .{ .result = .{ .failure = try arena.dupe(u8, "Unsupported tool: vision") } };
    }
    const spec = registeredToolSpec(ctx, call.name) orelse {
        return .{ .result = switch (try tool_mcp_runtime.validateAdvertisedDynamicTool(.{
            .is_registered_tool = false,
            .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
            .runtime = mcpRuntimeCapabilities(ctx),
        }, arena, call.name, call.arguments_json)) {
            .valid => |generation| .{ .valid = .{ .mcp_runtime_generation = generation } },
            .invalid => |reason| .{ .failure = reason },
            .not_available => .not_registered,
        } };
    };
    switch (spec.executor_kind) {
        .mcp_tool => return .{ .result = .{ .valid = .{} } },
        .write_file, .edit_file => return .{ .result = .{ .valid = .{} } },
        else => {},
    }

    var display_output: ?[]u8 = null;
    var dispatch_ctx = typedDispatchContext(ctx, arena);
    dispatch_ctx.captured_command_host = spec.captured_command_host;
    dispatch_ctx.display_output_sink = &display_output;
    return switch (try tool_dispatch.validateRegisteredToolCall(dispatch_ctx, ctx.tool_registry, call)) {
        .not_registered => .{ .result = .not_registered },
        .valid => .{ .result = .{ .valid = .{} } },
        .failure => |reason| .{ .result = .{ .failure = reason }, .display_output = display_output },
    };
}

pub fn checkToolAvailability(ctx: Context, arena: Allocator, call: ToolCall) !?[]const u8 {
    if (providerDisablesTool(ctx.provider_capabilities, call.name)) {
        return try arena.dupe(u8, "Unsupported tool: vision");
    }
    return tool_dispatch.localToolAvailabilityFailureForCall(
        typedDispatchContext(ctx, arena),
        ctx.tool_registry,
        call,
    );
}

pub fn executeToolCallAuthorized(
    ctx: Context,
    request: tool_contracts.ToolExecutionRequest,
) !ToolExecutionResult {
    var replay_continuation_transferred = request.command_replay_capture == null;
    defer if (!replay_continuation_transferred) {
        request.command_replay_capture.?.abort(request.result_allocator);
    };
    var execution_ctx = ctx;
    execution_ctx.observer = request.observer orelse ctx.observer;
    execution_ctx.toolbox_behind = request.toolbox_behind;
    execution_ctx.toolbox_mcp_servers = request.toolbox_mcp_servers;
    execution_ctx.skill_locations = request.skill_locations orelse ctx.skill_locations;
    if (request.permission_mode) |permission_mode| {
        execution_ctx.permission_mode = permission_mode;
    }
    if (request.live_authority) |authority| {
        if (!containsName(authority.tools, request.call.name) and
            !containsName(authority.integrations, request.call.name))
        {
            return tool_contracts.failToolExecutionResult(
                error.LiveToolAuthorityUnavailable,
            );
        }
        execution_ctx.permission_mode = authority.permission_mode;
        execution_ctx.permission_grants = authority.grants;
        execution_ctx.session_grants = authority.grants;
        execution_ctx.permission_rules = authority.rules;
        execution_ctx.advertised_dynamic_tool_names = authority.integrations;
    } else {
        execution_ctx.session_grants = request.session_grants;
        execution_ctx.advertised_dynamic_tool_names =
            request.advertised_dynamic_tool_names;
    }
    execution_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    execution_ctx.expected_mcp_runtime_generation = request.expected_mcp_runtime_generation;
    execution_ctx.expected_mcp_binding = request.expected_mcp_binding;
    execution_ctx.current_turn_messages = request.current_turn_messages;
    execution_ctx.output_chunk_lifecycle_id = request.lifecycle_id;
    execution_ctx.output_chunk_presentation_group_id = request.presentation_group_id;
    execution_ctx.command_timeout_started_ms = request.command_timeout_started_ms;
    execution_ctx.command_replay_capture = request.command_replay_capture;
    execution_ctx.command_replay_unavailable = request.command_replay_unavailable;

    const started_at_ms = io_mod.milliTimestamp();
    const call_dir = workspace_access.AccessScope.primaryDirectoryOf(
        execution_ctx.access_scope,
        execution_ctx.workspace_root,
    );
    const uses_file_mutation_contract = if (registeredToolSpec(
        execution_ctx,
        request.call.name,
    )) |spec|
        spec.take_file_mutation_input_fn != null
    else
        false;
    const result = (if (comptime builtin.target.os.tag == .wasi)
        executeWorkspaceToolCallInner(
            execution_ctx,
            request.result_allocator,
            request.call,
            request.authority,
            request.classification_complete,
        )
    else if (builtin_tools_built and uses_file_mutation_contract)
        file_mutation_execution.execute(.{
            .call_allocator = request.call_allocator,
            .result_allocator = request.result_allocator,
            .call = request.call,
            .authorization = switch (request.authority) {
                .file_mutation => |value| value,
                else => null,
            },
            .maybe_cancel_flag = execution_ctx.cancel_flag,
            .lifecycle_id = request.lifecycle_id,
        })
    else
        executeToolCallInner(
            execution_ctx,
            request.result_allocator,
            request.call,
            request.authority,
            request.classification_complete,
            request.authorized_image_catalog,
        )) catch |err| {
        diagnostics.recordToolCallResult(.{
            .name = request.call.name,
            .arguments_json = request.call.arguments_json,
            .model_output = "",
            .outcome = classifyToolExecutionError(err),
            .started_at_ms = started_at_ms,
            .subagent_id = execution_ctx.lifecycle_scope.subagent_id orelse 0,
            .call_id = request.call.id,
            .dir = call_dir,
            .reads_startup_files = false,
        });
        return if (err == error.CancelledBeforeExecution) error.Cancelled else err;
    };
    const outcome = classifyReturnedToolCallOutcome(result);
    diagnostics.recordToolCallResult(.{
        .name = request.call.name,
        .arguments_json = request.call.arguments_json,
        .model_output = result.model_output,
        .outcome = outcome,
        .started_at_ms = started_at_ms,
        .subagent_id = execution_ctx.lifecycle_scope.subagent_id orelse 0,
        .call_id = request.call.id,
        .dir = call_dir,
        .reads_startup_files = builtin_tools_built and outcome == .command_failed and
            callReadsStartupFiles(execution_ctx, tool_dispatch.presentation_scratch_allocator, request.call),
    });
    if (request.command_replay_capture) |continued| {
        replay_continuation_transferred = result.command_replay_capture == continued;
    }
    return result;
}

fn callReadsStartupFiles(ctx: Context, scratch_alloc: Allocator, call: ToolCall) bool {
    var arena_state = std.heap.ArenaAllocator.init(scratch_alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = tool_admission.runCommandContext(ctx.admissionInput(), arena, call) catch return false;
    const shell = switch (command.environment) {
        .user => |path| path,
        else => return false,
    };
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    const login = switch (shell_resolver.environment(arena, configured, null) catch return false) {
        .user => |path| path,
        else => return false,
    };
    return sameShellPath(arena, shell, login);
}

fn sameShellPath(arena: Allocator, a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const real_a = io_mod.realpathAlloc(arena, a) catch return false;
    const real_b = io_mod.realpathAlloc(arena, b) catch return false;
    return std.mem.eql(u8, real_a, real_b);
}

fn classifyToolExecutionError(err: anyerror) diagnostics.ToolCallOutcome {
    return switch (err) {
        error.CancelledBeforeExecution => .rejected,
        error.Cancelled => .tool_failed,
        else => .runtime_failed,
    };
}

fn classifyReturnedToolCallOutcome(
    result: ToolExecutionResult,
) diagnostics.ToolCallOutcome {
    if (result.status == .success) return .succeeded;
    if (result.command_result_json != null) return .command_failed;
    return switch (result.failure_kind) {
        .denied => .rejected,
        .none, .preflight, .apply => .tool_failed,
    };
}

pub fn executeHostToolCallAuthorized(
    ctx: Context,
    request: tool_contracts.ToolExecutionRequest,
) !ToolExecutionResult {
    const spec = ctx.tool_registry.lookup(request.call.name) orelse
        return error.InvalidToolArguments;
    if (spec.executor_kind != .host) return error.InvalidToolArguments;

    var execution_ctx = ctx;
    execution_ctx.observer = request.observer orelse ctx.observer;
    if (request.permission_mode) |permission_mode| {
        execution_ctx.permission_mode = permission_mode;
    }
    execution_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    var dispatch_ctx = typedDispatchContextForCall(
        execution_ctx,
        request.result_allocator,
        request.call,
    );
    dispatch_ctx.execution_authority = request.authority;
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        execution_ctx.tool_registry,
        request.call,
    );
    return toolExecutionResultFromDispatch(dispatched, .{});
}

fn containsName(values: []const []const u8, needle: []const u8) bool {
    for (values) |value| {
        if (std.mem.eql(u8, value, needle)) return true;
    }
    return false;
}

pub fn executeToolCall(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
) !ToolExecutionResult {
    return executeToolCallAuthorized(ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authority = .ordinary,
        .current_turn_messages = ctx.current_turn_messages,
        .session_grants = ctx.session_grants,
        .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
        .max_tool_result_bytes = ctx.max_tool_result_bytes,
    });
}

const ToolDispatchPrelude = union(enum) {
    completed: ToolExecutionResult,
    registered_static,
    registered_dynamic: tool_dispatch.Tool,
};

fn executeToolCallInner(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    classification_complete: bool,
    authorized_image_catalog: []const types.ImageAttachment,
) !ToolExecutionResult {
    return switch (try resolveToolDispatchPrelude(
        ctx,
        arena,
        call,
        classification_complete,
    )) {
        .completed => |result| return result,
        .registered_static => try executeRegisteredTool(
            ctx,
            arena,
            call,
            authority,
            authorized_image_catalog,
            ctx.tool_registry,
        ),
        .registered_dynamic => |dynamic_tool| blk: {
            const tools = [_]tool_dispatch.Tool{dynamic_tool};
            break :blk try executeRegisteredTool(
                ctx,
                arena,
                call,
                authority,
                authorized_image_catalog,
                .{ .tools = tools[0..] },
            );
        },
    };
}

fn executeWorkspaceToolCallInner(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    classification_complete: bool,
) !ToolExecutionResult {
    if (!classification_complete) {
        if (try checkToolAvailability(ctx, arena, call)) |reason| {
            return semanticFailure(reason);
        }
    }
    const spec = registeredToolSpec(ctx, call.name) orelse
        return semanticFailureTexts(try tool_dispatch.unsupportedToolOutputTexts(arena, ctx.tool_registry, call.name));
    if (ctx.tool_registry.tools.len != 1 or
        !std.mem.eql(u8, spec.name, "shell") or
        spec.executor_kind != .run_command or
        spec.runtime_provider != .run_command)
    {
        return semanticFailureTexts(try tool_dispatch.unsupportedToolOutputTexts(arena, ctx.tool_registry, call.name));
    }

    var command_backend = RunCommandBackendState{ .runtime = ctx };
    var dispatch_metadata: DispatchMetadata = .{};
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, call);
    dispatch_metadata.attach(&dispatch_ctx);
    dispatch_ctx.execution_authority = authority;
    dispatch_ctx.captured_command_host = spec.captured_command_host;
    dispatch_ctx.run_command_backend = .{
        .ctx = &command_backend,
        .execute_fn = executeRunCommandBackend,
    };
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        ctx.tool_registry,
        call,
    );
    if (command_backend.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    var execution = command_backend.completion orelse
        toolExecutionResultFromDispatch(dispatched, dispatch_metadata);
    execution.model_output = dispatched.body;
    if (execution.display_output == null) {
        execution.display_output = dispatched.display_output orelse dispatch_metadata.display_output;
    }
    return execution;
}

fn resolveToolDispatchPrelude(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    classification_complete: bool,
) !ToolDispatchPrelude {
    if (!classification_complete) {
        if (try checkToolAvailability(ctx, arena, call)) |reason| {
            return .{ .completed = semanticFailure(reason) };
        }
    }
    if (registeredToolSpec(ctx, call.name) != null) return .registered_static;
    const mcp_runtime = mcpRuntimeCapabilities(ctx);
    return switch (tool_mcp_registry.resolve(
        ctx.advertised_dynamic_tool_names,
        mcp_runtime,
        call.name,
    )) {
        .registered => |tool| .{ .registered_dynamic = tool },
        .not_selected => .{ .completed = semanticFailureTexts(
            try tool_mcp_runtime.notSelectedOutputTexts(arena, call.name),
        ) },
        .unsupported => .{ .completed = semanticFailureTexts(
            if (call.carried_by == null)
                try tool_dispatch.unsupportedToolOutputTexts(arena, ctx.tool_registry, call.name)
            else
                try tool_mcp_registry.unsupportedOutputTexts(arena, call.name, call.carried_by),
        ) },
    };
}

const McpProgressBridge = struct {
    ctx: Context,
};

fn emitMcpProgress(raw_context: *anyopaque, progress: tool_mcp_runtime.Progress) void {
    const bridge: *McpProgressBridge = @ptrCast(@alignCast(raw_context));
    var clipped_buf: [256]u8 = undefined;
    var generated_buf: [96]u8 = undefined;
    const text = if (progress.message) |message|
        text_utils.clippedLabel(&clipped_buf, message, clipped_buf.len)
    else if (progress.total) |total|
        std.mem.print(
            &generated_buf,
            "MCP progress {d:.2}/{d:.2}",
            .{ progress.progress, total },
        ) catch "MCP progress"
    else
        std.mem.print(
            &generated_buf,
            "MCP progress {d:.2}",
            .{progress.progress},
        ) catch "MCP progress";
    if (bridge.ctx.on_mcp_progress) |publish| {
        if (bridge.ctx.output_chunk_lifecycle_id) |lifecycle_id| {
            publish(
                bridge.ctx.mcp_progress_ctx orelse bridge.ctx.output_chunk_ctx,
                lifecycle_id,
                text,
            );
            return;
        }
    }
    bridge.ctx.on_output_chunk(
        bridge.ctx.output_chunk_ctx,
        bridge.ctx.output_chunk_lifecycle_id,
        .stdout,
        text,
    ) catch |err| {
        debug_trace.logf("mcp", "failed to publish MCP progress err={s}", .{@errorName(err)});
    };
}

fn executeRegisteredTool(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    authorized_image_catalog: []const types.ImageAttachment,
    registry: tool_dispatch.Registry,
) !ToolExecutionResult {
    var context_notice_sink = ContextNoticeSinkState{ .allocator = arena };
    var command_backend = RunCommandBackendState{ .runtime = ctx };
    var vision_provider = VisionProviderState{
        .runtime = ctx,
        .authorized_image_catalog = authorized_image_catalog,
    };
    var mcp_progress_bridge = McpProgressBridge{ .ctx = ctx };
    var mcp_execution_error: ?anyerror = null;
    var dispatch_metadata: DispatchMetadata = .{};
    var subagent_provider = SubagentProviderState{
        .runtime = ctx,
        .call = call,
        .completion_sink = &dispatch_metadata.subagent_completion,
        .authorized_image_catalog = authorized_image_catalog,
    };
    var mcp_call_bridge = McpCallBridgeState{ .runtime = ctx };
    var toolbox_run = ToolboxRunState{ .runtime = ctx };
    var dispatch_ctx = typedDispatchContextForCall(ctx, arena, call);
    dispatch_metadata.attach(&dispatch_ctx);
    var result_commit_token: ?result_commit.Token = null;
    dispatch_ctx.result_commit_sink = &result_commit_token;
    dispatch_ctx.execution_authority = authority;
    dispatch_ctx.mcp_call_options = .{
        .observer = ctx.observer,
        .call_id = call.id,
        .expected_runtime_generation = ctx.expected_mcp_runtime_generation,
        .expected_binding = ctx.expected_mcp_binding,
        .cancel_flag = dispatch_ctx.cancel_flag,
        .progress = .{
            .context = @ptrCast(&mcp_progress_bridge),
            .callback = emitMcpProgress,
        },
        .input_responder = ctx.mcp_input_responder,
        .access = ctx.mcp_access,
    };
    if (ctx.mcp_ctx != null and ctx.mcp_call_tool != null) {
        dispatch_ctx.mcp_call_capability = mcp_call_bridge.capability();
    }
    dispatch_ctx.mcp_call_agent = ctx.mcp_call_agent;
    dispatch_ctx.mcp_call_root_user_intent_context = ctx.root_user_intent_context;
    dispatch_ctx.mcp_call_row = if (ctx.output_chunk_lifecycle_id) |id|
        .{ .shell_call = id, .group = ctx.output_chunk_presentation_group_id }
    else
        null;
    if (builtin_tools_built) dispatch_ctx.toolbox_run = toolbox_run.capability();
    const runtime_provider = if (registry.lookup(call.name)) |tool|
        tool.runtime_provider
    else
        .none;
    if (registry.lookup(call.name)) |tool| {
        dispatch_ctx.captured_command_host = tool.captured_command_host;
    }
    if (builtin_tools_built) switch (runtime_provider) {
        .none => {},
        .run_command => dispatch_ctx.run_command_backend = .{
            .ctx = &command_backend,
            .execute_fn = executeRunCommandBackend,
        },
        .vision => dispatch_ctx.vision_provider = .{
            .ctx = &vision_provider,
            .execute_fn = executeVisionProvider,
        },
        .subagent => dispatch_ctx.subagent_provider = .{
            .context = &subagent_provider,
            .execute_fn = executeSubagentProvider,
        },
    };
    dispatch_ctx.mcp_execution_error_sink = &mcp_execution_error;
    attachContextNoticeSink(&dispatch_ctx, &context_notice_sink);
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        registry,
        call,
    );
    if (command_backend.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    if (vision_provider.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    if (mcp_execution_error) |err| {
        dispatched.deinit(arena);
        if (err == error.McpAdvertisedToolChanged) return refreshChangedMcpTool(ctx, arena, call);
        return err;
    }

    var execution = if (command_backend.completion) |completion|
        completion
    else if (vision_provider.completion) |completion|
        completion
    else
        toolExecutionResultFromDispatch(dispatched, dispatch_metadata);
    execution.model_output = dispatched.body;
    if (execution.display_output == null) {
        execution.display_output = dispatched.display_output orelse dispatch_metadata.display_output;
    }
    execution.context_notices = context_notice_sink.notices.items;
    execution.result_commit = result_commit_token;
    if (dispatch_ctx.cancel_flag) |cancel_flag| {
        if (cancel_flag.load(.seq_cst) and
            tool_dispatch.cancelMakesCommandCancelled(registry, call.name))
        {
            execution.cancelled = true;
        }
    }
    return execution;
}

const McpCallBridgeState = struct {
    runtime: Context,
    prompt_later: bool = false,
    cwd: ?[]const u8 = null,

    fn capability(self: *McpCallBridgeState) mcp_call_capability.Capability {
        return .{
            .context = @ptrCast(self),
            .authorize_fn = authorizeBridgeCall,
            .call_fn = runBridgeCall,
            .lookup_fn = lookupBridge,
        };
    }
};

pub const BridgeContext = struct {
    ctx: Context,
    prompt_later: bool = false,
};

pub fn openBridgeRequest(arena: Allocator, built: BridgeContext, opening: mcp_call_capability.Opening) Allocator.Error!mcp_call_capability.Capability {
    const state = try arena.create(McpCallBridgeState);
    state.* = .{ .runtime = built.ctx, .prompt_later = built.prompt_later };
    state.runtime.output_chunk_lifecycle_id = if (opening.row) |target| target.shell_call else null;
    state.runtime.output_chunk_presentation_group_id = if (opening.row) |target| target.group else null;
    state.runtime.root_user_intent_context = opening.root_user_intent_context;
    state.cwd = if (opening.cwd) |cwd| try arena.dupe(u8, cwd) else null;
    return state.capability();
}

fn authorizeBridgeCall(
    raw: *anyopaque,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
) anyerror!mcp_call_capability.Authorization {
    const state: *McpCallBridgeState = @ptrCast(@alignCast(raw));
    const ctx = state.runtime;
    if (ctx.tool_registry.lookup(tool)) |spec| {
        if (!bridgeRunsBuiltin(spec.*)) {
            return .{ .deny = try arena.print("{f} can't run from a shell command; call it directly.", .{text_utils.terminalSafe(tool)}) };
        }
        const builtin_call: ToolCall = .{ .id = request_id, .name = tool, .arguments_json = try bridgeBuiltinArguments(arena, state.cwd, tool, arguments_json) };
        return switch (try checkNestedCall(ctx, arena, builtin_call, null)) {
            .allow => .{ .allow = .{} },
            .deny => |why| .{ .deny = why },
            .needs_person => |why| if (state.prompt_later) .needs_turn else .{ .deny = why },
        };
    }
    const resolved = switch (try resolveBridgeTool(ctx, arena, tool)) {
        .found => |found| found,
        .refused => |why| return .{ .deny = why },
    };
    const call: ToolCall = .{ .id = request_id, .name = tool, .arguments_json = arguments_json };
    return switch (try checkNestedCall(ctx, arena, call, resolved)) {
        .allow => .{ .allow = .{ .binding = resolved.mcp_binding } },
        .deny => |why| .{ .deny = why },
        .needs_person => |why| if (state.prompt_later) .needs_turn else .{ .deny = why },
    };
}

const BridgeTool = union(enum) {
    found: tool_mcp_runtime.SelectedTool,
    refused: []const u8,
};

fn resolveBridgeTool(ctx: Context, arena: Allocator, tool: []const u8) !BridgeTool {
    return switch (try lookupToolboxMcpTool(ctx, arena, tool)) {
        .found => |found| .{ .found = found.tool },
        .rejected => |why| .{ .refused = try arena.print("{f}", .{text_utils.terminalSafe(why)}) },
        .missing => .{ .refused = if (types.isMcpToolName(tool) and mcpAccessChanged(ctx))
            try arena.print("{f}", .{text_utils.terminalSafe((try staleViewRefusalTexts(arena, tool)).model)})
        else
            try noMcpToolText(arena, tool) },
    };
}

fn noMcpToolText(arena: Allocator, tool: []const u8) Allocator.Error![]const u8 {
    return arena.print("No MCP tool named {f} is available to this agent. Find tool names with fx mcp call search.", .{text_utils.terminalSafe(tool)});
}

const NestedCheck = union(enum) {
    allow: Context,
    deny: []const u8,
    needs_person: []const u8,
};

fn checkNestedCall(ctx: Context, arena: Allocator, call: ToolCall, mcp: ?tool_mcp_runtime.SelectedTool) !NestedCheck {
    var check = ctx;
    if (mcp) |resolved| {
        const names = try arena.alloc([]const u8, ctx.advertised_dynamic_tool_names.len + 1);
        @memcpy(names[0..ctx.advertised_dynamic_tool_names.len], ctx.advertised_dynamic_tool_names);
        names[names.len - 1] = call.name;
        check.advertised_dynamic_tool_names = names;
        check.mcp_review_schema_json = try bridgeReviewSchema(arena, resolved);
        check.expected_mcp_binding = resolved.mcp_binding;
    }
    check.permission_review_turn = .{
        .observer = ctx.observer,
        .model = ctx.model,
        .pending_assistant = .{ .role = .assistant, .tool_calls = try arena.dupe(ToolCall, &.{call}) },
        .target_call_id = call.id,
        .origin = if (ctx.lifecycle_scope.kind == .subagent) .subagent else .root,
        .trusted_root_context = auto_classifier_context.rootUserRequestContext(ctx.root_user_intent_context) orelse "",
        .current_turn_untrusted_messages = ctx.current_turn_messages,
    };
    const outcome = try tool_admission.requestPermissionOutcome(check.admissionInput(), arena, call, ctx.permission_mode, ctx.session_grants);
    if (!outcome.decision.isDenied() and outcome.tool_failure == null) {
        if (outcome.decision == .always) {
            try retainNestedAlwaysGrants(check, arena, call, outcome);
        }
        return .{ .allow = check };
    }
    if (outcome.tool_failure orelse outcome.feedback) |message| return .{ .deny = message };
    if (outcome.decision == .permission_required) return .{ .needs_person = try tool_result_errors.permissionDenialText(
        arena,
        call.name,
        .permission_required,
        if (outcome.auto_review_result) |result| result.rationale else null,
        outcome.auto_review_failure,
    ) };
    const reason = outcome.denial_reason orelse outcome.decision.denialReason() orelse .user_denied;
    return .{ .deny = try tool_result_errors.permissionDenialText(
        arena,
        call.name,
        reason,
        if (outcome.auto_review_result) |result| result.rationale else null,
        outcome.auto_review_failure,
    ) };
}

fn retainNestedAlwaysGrants(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    outcome: command_admission.PermissionOutcome,
) !void {
    const prompter = ctx.permission_prompter orelse return;
    if (prompter.retain_grant_fn == null) return;
    const shell_epoch = outcome.human_approval.shell_epoch;
    if (outcome.execution_authority) |authority| switch (authority) {
        .file_mutation => |file_auth| {
            const offer = file_auth.grant_offer orelse return;
            for (offer.grants) |grant| {
                _ = try prompter.retainGrant(grant.tool_name, grant.target_path, shell_epoch);
            }
            return;
        },
        .vision_paths => |vision| {
            for (vision.targets) |target| {
                try retainSuggestedNestedGrants(ctx, arena, prompter, call, target.canonical_path, shell_epoch);
            }
            return;
        },
        .run_command, .ordinary => {},
    };
    const target_path = try tool_admission.permissionTargetForCall(ctx.admissionInput(), arena, call);
    try retainSuggestedNestedGrants(ctx, arena, prompter, call, target_path, shell_epoch);
}

fn retainSuggestedNestedGrants(
    ctx: Context,
    arena: Allocator,
    prompter: permission_prompter.Prompter,
    call: ToolCall,
    target_path: []const u8,
    shell_epoch: u64,
) !void {
    const grants = try tool_admission.suggestedSessionGrantsForCall(
        ctx.workspace_root,
        ctx.tool_registry,
        arena,
        call,
        target_path,
        shell_epoch,
    );
    for (grants) |grant| {
        _ = try prompter.retainGrant(grant.tool_name, grant.target_path, shell_epoch);
    }
}

const ToolboxRunState = struct {
    runtime: Context,

    fn capability(self: *ToolboxRunState) tool_dispatch.ToolboxRun {
        return .{
            .context = @ptrCast(self),
            .explain_texts_fn = explainToolboxRunTexts,
            .describe_fn = describeToolboxTool,
            .search_fn = searchToolboxBuiltins,
        };
    }
};

fn describeToolboxTool(raw: *anyopaque, arena: Allocator, tool: []const u8) anyerror!?tool_dispatch.ToolboxDescription {
    const state: *ToolboxRunState = @ptrCast(@alignCast(raw));
    if (toolbox.isCall(tool)) return null;
    const spec = state.runtime.tool_registry.lookup(tool) orelse return switch (try lookupToolboxMcpTool(state.runtime, arena, tool)) {
        .found => |found| .{ .definition = .{ .json = found.tool.schema_json, .notice = found.notice } },
        .rejected => |why| .{ .unavailable = .{ .model = why } },
        .missing => if (types.isMcpToolName(tool) and mcpAccessChanged(state.runtime)) stale: {
            const texts = try staleViewRefusalTexts(arena, tool);
            break :stale .{ .unavailable = .{ .model = texts.model, .display = texts.display } };
        } else null,
    };
    if (!spec.model_visible) return null;
    if (!containsName(state.runtime.toolbox_behind, tool)) return null;
    return .{ .definition = .{ .json = try model_tool_schema.builtinFunctionSchemaJsonAlloc(arena, spec.model_schema) } };
}

fn searchToolboxBuiltins(raw: *anyopaque, arena: Allocator, query: *const lexical_relevance.PreparedQuery) anyerror![]const tool_dispatch.ToolboxMatch {
    const state: *ToolboxRunState = @ptrCast(@alignCast(raw));
    const Scored = struct {
        match: tool_dispatch.ToolboxMatch,
        score: lexical_relevance.Score,

        fn better(_: void, a: @This(), b: @This()) bool {
            return lexical_relevance.order(a.score, b.score) == .gt;
        }
    };
    var scored: std.ArrayList(Scored) = .empty;
    for (state.runtime.toolbox_behind) |name| {
        const spec = state.runtime.tool_registry.lookup(name) orelse continue;
        const score = lexical_relevance.score(query, &.{name}, &.{name}, &.{spec.description}) orelse continue;
        try scored.append(arena, .{
            .match = .{ .name = name, .description = toolbox.shortLine(spec.description, 100).text },
            .score = score,
        });
    }
    sort_utils.sort(Scored, scored.items, {}, Scored.better);
    debug_trace.logf("toolbox", "search builtins behind={d} matches={d}", .{ state.runtime.toolbox_behind.len, scored.items.len });
    const matches = try arena.alloc(tool_dispatch.ToolboxMatch, scored.items.len);
    for (scored.items, matches) |item, *match| match.* = item.match;
    return matches;
}

fn explainToolboxRunTexts(raw: *anyopaque, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay {
    const state: *ToolboxRunState = @ptrCast(@alignCast(raw));
    const ctx = state.runtime;
    if (toolbox.isCall(tool)) return .{ .model = try arena.dupe(u8, "toolbox can't run toolbox.") };
    if (ctx.tool_registry.lookup(tool)) |spec| {
        if (!toolbox.runs(spec.*)) return model_context_encoding.formatModelAndDisplay(arena, "{f} is one of this host's tools; call it directly.", .{model_context_encoding.scalar(tool)});
        return model_context_encoding.formatModelAndDisplay(arena, "{f} didn't run: toolbox runs a tool only as part of the agent's turn.", .{model_context_encoding.scalar(tool)});
    }
    if (!types.isMcpToolName(tool) and containsName(ctx.advertised_dynamic_tool_names, tool)) {
        return model_context_encoding.formatModelAndDisplay(arena, "{f} is one of this host's tools; call it directly.", .{model_context_encoding.scalar(tool)});
    }
    return switch (try lookupToolboxMcpTool(ctx, arena, tool)) {
        .rejected => |why| .{ .model = try arena.dupe(u8, why) },
        .found => model_context_encoding.formatModelAndDisplay(arena, "{f} is available now; run it again with toolbox.", .{model_context_encoding.scalar(tool)}),
        .missing => if (types.isMcpToolName(tool) and mcpAccessChanged(ctx))
            staleViewRefusalTexts(arena, tool)
        else
            model_context_encoding.formatModelAndDisplay(arena, "No tool named {f} is in the toolbox. Use toolbox search to find it.", .{model_context_encoding.scalar(tool)}),
    };
}

fn staleViewRefusalTexts(arena: Allocator, tool: []const u8) Allocator.Error!model_context_encoding.ModelAndDisplay {
    return model_context_encoding.formatModelAndDisplay(arena, "{f} is not available to this work: {s}", .{ model_context_encoding.scalar(tool), tool_mcp_runtime.servers_changed_reason });
}

fn mcpAccessChanged(ctx: Context) bool {
    const changed = ctx.mcp_access_changed orelse return false;
    const runtime_context = ctx.mcp_ctx orelse return false;
    return changed(runtime_context, ctx.mcp_access);
}

fn bridgeReviewSchema(arena: Allocator, resolved: tool_mcp_runtime.SelectedTool) ![]const u8 {
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, resolved.schema_json, .{});
    if (schema != .object) return error.InvalidToolSchema;
    const description = schema.object.get("description") orelse return error.InvalidToolSchema;
    const input_schema = schema.object.get("inputSchema") orelse return error.InvalidToolSchema;
    if (description != .string or input_schema != .object) return error.InvalidToolSchema;
    var input: std.Io.Writer.Allocating = .init(arena);
    try text_utils.writeJsonCompact(input_schema, &input.writer);
    return model_tool_schema.dynamicFunctionSchemaJsonAlloc(arena, resolved.name, description.string, input.written());
}

fn runBridgeCall(
    raw: *anyopaque,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
    allowed: @FieldType(mcp_call_capability.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    const state: *McpCallBridgeState = @ptrCast(@alignCast(raw));
    if (cancel.load(.acquire)) return bridge_call_cancelled;
    const arguments = if (state.runtime.tool_registry.lookup(tool) != null) try bridgeBuiltinArguments(arena, state.cwd, tool, arguments_json) else arguments_json;
    const row = BridgeCallRow.start(state.runtime, arena, request_id, tool, arguments);
    const outcome = callBridgeTool(state.runtime, arena, request_id, tool, arguments, allowed, cancel) catch |err| {
        if (row) |value| value.finish(arena, if (cancel.load(.acquire)) .cancelled else .failed);
        return err;
    };
    if (row) |value| value.finish(arena, if (cancel.load(.acquire)) .cancelled else switch (outcome.status) {
        .ok => .completed,
        .tool_error, .failed, .busy => .failed,
    });
    return outcome;
}

const BridgeCallRow = struct {
    publisher: ToolLifecyclePublisher,
    id: types.ToolLifecycleId,
    shell_call_id: []const u8,
    tool: []const u8,

    const max_argument_bytes = 16 * 1024;

    fn start(ctx: Context, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8) ?BridgeCallRow {
        const publisher = ctx.nested_tool_lifecycle orelse return null;
        const parent = ctx.output_chunk_lifecycle_id orelse return null;
        const row: BridgeCallRow = .{
            .publisher = publisher,
            .id = .{ .turn_id = parent.turn_id, .call_id = request_id },
            .shell_call_id = parent.call_id,
            .tool = tool,
        };
        row.begin(ctx, arena, arguments_json) catch |err| {
            debug_trace.logf("mcp-call", "request={s} row not shown err={s}", .{ request_id, @errorName(err) });
            return null;
        };
        return row;
    }

    fn begin(self: BridgeCallRow, ctx: Context, arena: Allocator, arguments_json: []const u8) !void {
        try self.publisher.push(.{ .authoritative_started = .{
            .id = self.id,
            .presentation_group_id = ctx.output_chunk_presentation_group_id,
            .reconciles_provisional_call_id = null,
            .tool_name = self.tool,
            .activity_kind = if (ctx.tool_registry.lookup(self.tool) != null)
                tool_dispatch.toolActivityKindForCall(ctx.tool_registry, .{ .id = self.id.call_id, .name = self.tool, .arguments_json = arguments_json })
            else
                .mcp,
            .arguments_json = if (arguments_json.len <= max_argument_bytes) try execution_memory.redactToolArgumentsJson(arena, self.tool, arguments_json) else null,
        } });
        try self.publisher.push(.{ .progress = .{
            .id = self.id,
            .text = try tool_presentation.formatToolActionValue(arena, tool_presentation.bridgeCallRunningLabel(self.tool), self.tool),
        } });
    }

    fn finish(self: BridgeCallRow, arena: Allocator, outcome: types.BridgeCallOutcome) void {
        const kind = outcome.toolOutcome();
        const summary = tool_presentation.bridgeCallRowSummary(arena, self.tool, outcome) catch
            tool_presentation.bridgeCallRowLabel(self.tool, outcome);
        self.publisher.push(.{ .terminal = .{ .id = self.id, .outcome = .{ .kind = kind, .summary = summary } } }) catch |err| {
            debug_trace.logf("mcp-call", "request={s} row end not shown err={s}", .{ self.id.call_id, @errorName(err) });
        };
        self.publisher.saveBridgeCall(.{
            .call_id = self.shell_call_id,
            .request_id = self.id.call_id,
            .tool = self.tool,
            .outcome = outcome,
        }) catch |err| {
            debug_trace.logf("mcp-call", "request={s} row not saved err={s} dropped=saved_bridge_row", .{ self.id.call_id, @errorName(err) });
        };
    }
};

const bridge_call_cancelled: mcp_call_capability.CallOutcome = .{ .status = .failed, .bytes = "The call was cancelled before it was sent. Nothing ran." };

const server_room_pause_ms: u32 = 250;
const max_server_room_pause_ms: u32 = 2000;

fn callBridgeTool(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
    allowed: @FieldType(mcp_call_capability.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    if (ctx.tool_registry.lookup(tool) != null) return callBridgeBuiltin(ctx, arena, request_id, tool, arguments_json, cancel);
    return callBridgeToolWithin(ctx, arena, request_id, tool, arguments_json, allowed, cancel, mcp_call_capability.roomWaitMs());
}

const bridge_builtin_tools = [_][]const u8{ "read_file", "glob_files", "grep_files", "web_fetch", "web_search" };
const bridge_path_tools = [_][]const u8{ "read_file", "glob_files", "grep_files" };
const bridge_search_tools = [_][]const u8{ "glob_files", "grep_files" };
const bridge_max_list_entries: usize = 100_000;

fn bridgeBuiltinArguments(arena: Allocator, cwd: ?[]const u8, tool: []const u8, arguments_json: []const u8) Allocator.Error![]const u8 {
    const base = cwd orelse return arguments_json;
    if (!containsName(&bridge_path_tools, tool)) return arguments_json;
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return arguments_json,
    };
    if (parsed != .object) return arguments_json;
    const resolved: ?[]const u8 = if (parsed.object.get("path")) |path| switch (path) {
        .string => |text| if (text.len == 0 or std.Io.Dir.path.isAbsolute(text)) null else try std.Io.Dir.path.resolve(arena, &.{ base, text }),
        else => null,
    } else if (containsName(&bridge_search_tools, tool)) base else null;
    const value = resolved orelse return arguments_json;
    try parsed.object.put(arena, "path", .{ .string = value });
    var out: std.Io.Writer.Allocating = .init(arena);
    text_utils.writeJsonCompact(parsed, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

fn bridgeRunsBuiltin(spec: tool_dispatch.Tool) bool {
    return spec.model_visible and containsName(&bridge_builtin_tools, spec.name);
}

fn callBridgeBuiltin(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    var run_ctx = ctx;
    run_ctx.cancel_flag = cancel;
    run_ctx.output_view = .data;
    run_ctx.max_tool_result_bytes = mcp_call_capability.max_result_bytes;
    run_ctx.max_list_entries = bridge_max_list_entries;
    const result = executeToolCall(run_ctx, arena, .{ .id = request_id, .name = tool, .arguments_json = arguments_json }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .status = .failed, .bytes = try arena.print("{f} failed: {s}", .{ text_utils.terminalSafe(tool), @errorName(err) }) },
    };
    if (cancel.load(.acquire)) return .{ .status = .failed, .bytes = "The call was cancelled." };
    return .{ .status = if (result.status == .success) .ok else .tool_error, .bytes = result.model_output };
}

fn callBridgeToolWithin(
    ctx: Context,
    arena: Allocator,
    request_id: []const u8,
    tool: []const u8,
    arguments_json: []const u8,
    allowed: @FieldType(mcp_call_capability.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
    wait_ms: u32,
) anyerror!mcp_call_capability.CallOutcome {
    const runtime = ctx.mcp_ctx orelse return .{ .status = .failed, .bytes = "MCP is not available in this session." };
    const call_tool = ctx.mcp_call_tool orelse return .{ .status = .failed, .bytes = "MCP is not available in this session." };
    const started_ms = io_mod.awakeMilliTimestamp();
    var pause_ms = server_room_pause_ms;
    const answer = while (true) {
        if (cancel.load(.acquire)) return bridge_call_cancelled;
        break call_tool(runtime, arena, tool, arguments_json, mcp_call_capability.max_result_bytes, .{
            .observer = ctx.observer,
            .call_id = request_id,
            .expected_binding = allowed.binding,
            .cancel_flag = cancel,
            .input_responder = ctx.mcp_input_responder,
            .access = ctx.mcp_access,
            .view = .as_sent,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ServerFull => {
                const waited = io_mod.awakeMilliTimestamp() - started_ms;
                if (waited >= wait_ms) {
                    debug_trace.logf("mcp-call", "request={s} found no room on its MCP server for {d} ms; nothing ran", .{ request_id, waited });
                    var text: std.Io.Writer.Allocating = .init(arena);
                    try text.writer.print("The MCP server of {f} already runs as many calls as it takes at once, and this call waited ", .{text_utils.terminalSafe(tool)});
                    try mcp_call_capability.formatWait(wait_ms, &text.writer);
                    try text.writer.writeAll(" for room. Nothing ran; run it again when its other calls finish.");
                    return .{ .status = .busy, .bytes = text.written() };
                }
                if (!pauseUnlessCancelled(@min(pause_ms, @as(u64, @intCast(@as(i64, wait_ms) - waited))), cancel)) {
                    return .{ .status = .failed, .bytes = "The call was cancelled while it waited for room on its MCP server. Nothing ran." };
                }
                pause_ms = @min(pause_ms * 2, max_server_room_pause_ms);
                continue;
            },
            else => return .{ .status = .failed, .bytes = try arena.print("The MCP call to {f} failed: {s}", .{ text_utils.terminalSafe(tool), @errorName(err) }) },
        };
    };
    const result = answer orelse return .{ .status = .failed, .bytes = try arena.print("No MCP tool named {f} is available.", .{text_utils.terminalSafe(tool)}) };
    return switch (result.status) {
        .success => .{ .status = .ok, .bytes = result.model_output },
        .tool_failure => .{ .status = .tool_error, .bytes = result.model_output },
        .protocol_failure => .{ .status = .failed, .bytes = result.model_output },
    };
}

fn pauseUnlessCancelled(ms: u64, cancel: *std.atomic.Value(bool)) bool {
    var left = ms;
    while (left > 0) {
        if (cancel.load(.acquire)) return false;
        const step_ms: u64 = @min(left, 50);
        io_mod.sleep(step_ms * std.time.ns_per_ms);
        left -= step_ms;
    }
    return !cancel.load(.acquire);
}

const max_bridge_list_pages = 100;
const bridge_search_page_bytes = 256 * 1024;

fn lookupBridge(
    raw: *anyopaque,
    arena: Allocator,
    question: mcp_call_capability.Lookup,
    cancel: *std.atomic.Value(bool),
) anyerror!mcp_call_capability.CallOutcome {
    const state: *McpCallBridgeState = @ptrCast(@alignCast(raw));
    const ctx = state.runtime;
    var out: std.Io.Writer.Allocating = .init(arena);
    switch (question) {
        .help => |tool| {
            if (ctx.tool_registry.lookup(tool) != null) {
                return .{ .status = .failed, .bytes = try arena.print("{f} is a built-in tool; fx mcp call runs MCP tools only.", .{text_utils.terminalSafe(tool)}) };
            }
            const resolved = switch (try resolveBridgeTool(ctx, arena, tool)) {
                .found => |found| found,
                .refused => |why| return .{ .status = .failed, .bytes = why },
            };
            mcp_tool_lookup.writeHelp(arena, &out.writer, resolved.schema_json) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                error.InvalidToolSchema => return .{ .status = .failed, .bytes = try arena.print("The schema of {f} could not be read.", .{text_utils.terminalSafe(tool)}) },
            };
        },
        .list, .search => |text| {
            const runtime = ctx.mcp_ctx orelse return .{ .status = .failed, .bytes = "MCP is not available in this session." };
            const search = ctx.mcp_search_tools orelse return .{ .status = .failed, .bytes = "MCP is not available in this session." };
            const query = try arena.create(lexical_relevance.PreparedQuery);
            query.* = lexical_relevance.prepare(if (question == .list) "" else text) catch |err| {
                return .{ .status = .failed, .bytes = try arena.print("fx can't search for that: {s}.", .{@errorName(err)}) };
            };
            var limits = ctx.context_limits;
            limits.mcp_search_result_bytes.value = .{ .bytes = bridge_search_page_bytes };
            var cursor: ?[]const u8 = null;
            for (0..max_bridge_list_pages) |_| {
                const request: capability_retrieval.Request = .{
                    .query = query,
                    .kind = .mcp,
                    .server = if (question == .list) text else null,
                    .limit = capability_retrieval.max_limit,
                    .cursor = cursor,
                    .login_sentence = true,
                };
                request.validate() catch |err| {
                    return .{ .status = .failed, .bytes = try arena.print("fx can't search for that: {s}.", .{@errorName(err)}) };
                };
                const result = try search(runtime, arena, request, mcpRulesOf(ctx), limits, ctx.mcp_access, cancel);
                const page = mcp_tool_lookup.writeToolLines(arena, &out.writer, result.model_output) catch |err| switch (err) {
                    error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                    error.InvalidSearchPage => return .{ .status = .failed, .bytes = "The MCP search returned a page fx could not read." },
                };
                if (page.problem) |problem| if (out.written().len == 0) return .{ .status = .failed, .bytes = problem };
                if (question == .search) break;
                const next = page.next_cursor orelse break;
                if (page.tools == 0) break;
                cursor = next;
            } else debug_trace.logf("mcp-call", "list server={s} stopped after {d} pages", .{ text, max_bridge_list_pages });
        },
    }
    return .{ .status = .ok, .bytes = out.written() };
}

const RunCommandBackendState = struct {
    runtime: Context,
    completion: ?ToolExecutionResult = null,
    execution_error: ?anyerror = null,
};

fn executeRunCommandBackend(
    maybe_ctx: ?*anyopaque,
    dispatch_ctx: tool_dispatch.DispatchContext,
    request: tool_dispatch.RunCommandRequest,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const raw_ctx = maybe_ctx orelse unreachable;
    const state: *RunCommandBackendState = @ptrCast(@alignCast(raw_ctx));
    const authority = switch (dispatch_ctx.execution_authority orelse {
        state.execution_error = error.InvalidRunCommandExecutionAuthority;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    }) {
        .run_command => |command_authority| command_authority,
        .ordinary, .file_mutation, .vision_paths => {
            state.execution_error = error.InvalidRunCommandExecutionAuthority;
            return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
        },
    };
    const execution = toolRunCommand(
        state.runtime,
        dispatch_ctx.allocator,
        request,
        authority,
    ) catch |err| {
        state.execution_error = err;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    };
    state.completion = execution;
    return switch (execution.status) {
        .success => .{ .success = @constCast(execution.model_output) },
        .failure => .{ .failure = @constCast(execution.model_output) },
    };
}

const DispatchMetadata = struct {
    model_content_kind: tool_dispatch.ModelContentKind = .ordinary,
    inner_usage: ?types.ToolUsage = null,
    web_search_completion: ?types.WebSearchCompletion = null,
    web_fetch_completion: ?types.WebFetchCompletion = null,
    subagent_completion: ?types.SubagentStatus = null,
    tool_result_memory: ?types.ToolResultMemory = null,
    command_result_json: ?[]const u8 = null,
    display_output: ?[]u8 = null,

    fn attach(self: *DispatchMetadata, ctx: *tool_dispatch.DispatchContext) void {
        ctx.model_content_kind_sink = &self.model_content_kind;
        ctx.inner_usage_sink = &self.inner_usage;
        ctx.web_search_completion_sink = &self.web_search_completion;
        ctx.web_fetch_completion_sink = &self.web_fetch_completion;
        ctx.tool_result_memory_sink = &self.tool_result_memory;
        ctx.command_result_json_sink = &self.command_result_json;
        ctx.display_output_sink = &self.display_output;
    }
};

fn toolExecutionResultFromDispatch(
    result: tool_dispatch.AuthorizedDispatchResult,
    metadata: DispatchMetadata,
) ToolExecutionResult {
    var memory = metadata.tool_result_memory;
    if (result.images.len > 0) {
        var rich_memory = memory orelse types.ToolResultMemory{};
        rich_memory.tool_images = result.images;
        memory = rich_memory;
    }
    return switch (result.status) {
        .success => .{
            .model_content_kind = metadata.model_content_kind,
            .model_output = result.body,
            .inner_usage = metadata.inner_usage,
            .web_search_completion = metadata.web_search_completion,
            .web_fetch_completion = metadata.web_fetch_completion,
            .subagent_completion = metadata.subagent_completion,
            .tool_result_memory = memory,
            .command_result_json = metadata.command_result_json,
        },
        .failure => .{
            .status = .failure,
            .model_output = result.body,
            .display_output = result.display_output orelse metadata.display_output,
            .inner_usage = metadata.inner_usage,
            .web_search_completion = metadata.web_search_completion,
            .web_fetch_completion = metadata.web_fetch_completion,
            .subagent_completion = metadata.subagent_completion,
            .tool_result_memory = memory,
            .command_result_json = metadata.command_result_json,
        },
    };
}

fn mcpRulesOf(ctx: Context) types.PermissionRuleSet {
    return permissions.mcpRules(ctx.permission_mode, ctx.permission_rules);
}

pub fn snapshotMcpDefinition(ctx: Context, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const runtime = ctx.mcp_ctx orelse return .unavailable;
    const snapshot = ctx.mcp_snapshot_tool orelse return .unavailable;
    return snapshot(runtime, arena, name, known, mcpRulesOf(ctx), ctx.context_limits, ctx.mcp_access);
}

pub fn resolveUnselectedMcpTool(ctx: Context, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
    const runtime_context = ctx.mcp_ctx orelse return null;
    const schema_fn = ctx.mcp_tool_schema orelse return null;
    const projection = (schema_fn(
        runtime_context,
        arena,
        name,
        mcpRulesOf(ctx),
        ctx.context_limits,
        ctx.mcp_access,
        runtimeCancelFlag(ctx),
    ) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        else => return null,
    }) orelse return null;
    return switch (projection) {
        .selected => |payload| .{
            .name = name,
            .schema_json = payload.model_output,
            .mcp_binding = payload.mcp_binding,
        },
        .rejected => null,
    };
}

const ToolboxMcpLookup = union(enum) {
    found: struct {
        tool: tool_mcp_runtime.SelectedTool,
        notice: ?[]const u8,
    },
    rejected: []const u8,
    missing,
};

fn lookupToolboxMcpTool(ctx: Context, arena: Allocator, name: []const u8) !ToolboxMcpLookup {
    const runtime_context = ctx.mcp_ctx orelse return .missing;
    const schema_fn = ctx.mcp_tool_schema orelse return .missing;
    const projection = (schema_fn(
        runtime_context,
        arena,
        name,
        mcpRulesOf(ctx),
        ctx.context_limits,
        ctx.mcp_access,
        runtimeCancelFlag(ctx),
    ) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        else => return .missing,
    }) orelse return .missing;
    return switch (projection) {
        .selected => |payload| .{ .found = .{ .tool = .{ .name = name, .schema_json = payload.model_output, .mcp_binding = payload.mcp_binding }, .notice = payload.notice } },
        .rejected => |payload| .{ .rejected = payload.model_output },
    };
}

fn refreshChangedMcpTool(ctx: Context, arena: Allocator, call: ToolCall) !ToolExecutionResult {
    const name = call.name;
    const toolbox_run = call.carried_by != null;
    const shown = model_context_encoding.scalar(name);
    const unavailable_texts: model_context_encoding.ModelAndDisplay = if (toolbox_run)
        try model_context_encoding.formatModelAndDisplay(arena, "{f}'s definition changed before it ran, and it is no longer available. Use toolbox search to find current tools.", .{shown})
    else
        .{ .model = try arena.dupe(u8, "MCP tool definition changed before execution and is no longer available. Search for current tools.") };
    var unavailable_output: []const u8 = unavailable_texts.model;
    var unavailable_display: ?[]const u8 = unavailable_texts.display;
    var notice: ?[]const u8 = null;
    if (ctx.mcp_ctx) |runtime_context| if (ctx.mcp_tool_schema) |schema_fn| {
        const current = schema_fn(runtime_context, arena, name, mcpRulesOf(ctx), ctx.context_limits, ctx.mcp_access, runtimeCancelFlag(ctx)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        if (current) |projection| switch (projection) {
            .selected => |payload| {
                const selected = try arena.alloc(tool_mcp_runtime.SelectedTool, 1);
                selected[0] = .{ .name = name, .schema_json = payload.model_output, .mcp_binding = payload.mcp_binding };
                const changed_texts: model_context_encoding.ModelAndDisplay = if (toolbox_run)
                    try model_context_encoding.formatModelAndDisplay(arena, "{f}'s definition changed before it ran, so it didn't run. Open it with toolbox to see its current arguments, then call toolbox with run: \"{f}\" and those arguments.", .{ shown, shown })
                else
                    .{ .model = try arena.dupe(u8, "MCP tool definition changed before execution. Its current schema is loaded; review it before issuing a new call.") };
                return .{
                    .status = .failure,
                    .model_output = changed_texts.model,
                    .display_output = changed_texts.display,
                    .selected_dynamic_tools = selected,
                    .context_notices = if (payload.notice) |value| notices: {
                        const values = try arena.alloc([]const u8, 1);
                        values[0] = value;
                        break :notices values;
                    } else &.{},
                };
            },
            .rejected => |payload| {
                unavailable_output = payload.model_output;
                unavailable_display = null;
                notice = payload.notice;
            },
        };
    };
    const retired = try arena.alloc([]const u8, 1);
    retired[0] = name;
    return .{
        .status = .failure,
        .model_output = unavailable_output,
        .display_output = unavailable_display,
        .retired_dynamic_tool_names = retired,
        .context_notices = if (notice) |value| notices: {
            const values = try arena.alloc([]const u8, 1);
            values[0] = value;
            break :notices values;
        } else &.{},
    };
}

const ContextNoticeSinkState = struct {
    allocator: Allocator,
    notices: std.ArrayList([]const u8) = .empty,
};

fn attachContextNoticeSink(dispatch_ctx: *tool_dispatch.DispatchContext, state: *ContextNoticeSinkState) void {
    dispatch_ctx.context_notice_ctx = state;
    dispatch_ctx.on_context_notice = recordContextNoticeForDispatch;
}

fn recordContextNoticeForDispatch(raw_ctx: ?*anyopaque, notice: []const u8) error{OutOfMemory}!void {
    const state_ptr = raw_ctx orelse return;
    const state: *ContextNoticeSinkState = @ptrCast(@alignCast(state_ptr));
    const duplicate = try state.allocator.dupe(u8, notice);
    errdefer state.allocator.free(duplicate);
    try state.notices.append(state.allocator, duplicate);
}

const process_setup_key = "fx-process-setup";

fn remoteSetupContext(ctx: Context) tool_dispatch.RemoteSetupContext {
    return .{
        .allowed = ctx.remote_setup_allowed,
        .session_key = if (ctx.remote_setup_allowed) (ctx.lifecycle_scope.session_id orelse process_setup_key) else null,
        .turn_id = if (ctx.user_turn_id != 0) ctx.user_turn_id else ctx.worker.activeTurnId(),
    };
}

fn typedDispatchContext(ctx: Context, arena: Allocator) tool_dispatch.DispatchContext {
    var capabilities = tool_dispatch.ToolCapabilities.for_host(
        host_capabilities.current(),
    );
    capabilities.web_search_runtime_ready =
        ctx.web_search_runtime_ready and ctx.web_search_backend != null;
    return .{
        .output_view = ctx.output_view,
        .allocator = arena,
        .observer = ctx.observer,
        .sandbox_policy = ctx.sandbox_policy,
        .remote_setup = remoteSetupContext(ctx),
        .permission_mode = ctx.permission_mode,
        .workspace_root = ctx.workspace_root,
        .access_scope = ctx.access_scope,
        .change_tracker = ctx.tracker,
        .skills_dir = ctx.skills_dir,
        .skill_locations = ctx.skill_locations,
        .toolbox_mcp_servers = ctx.toolbox_mcp_servers,
        .toolbox_behind = ctx.toolbox_behind,
        .context_limits = ctx.context_limits,
        .ignored_list_entries = ctx.ignored_list_entries,
        .max_list_entries = ctx.max_list_entries,
        .max_read_file_bytes = ctx.max_read_file_bytes,
        .max_read_file_lines = ctx.max_read_file_lines,
        .max_read_file_line_len = ctx.max_read_file_line_len,
        .max_tool_result_bytes = ctx.max_tool_result_bytes,
        .tool_result_dir = ctx.tool_result_dir,
        .session_child_capability = ctx.session_child_capability,
        .ephemeral_command_replay = ctx.ephemeral_command_replay,
        .terminal_client = ctx.terminal_client,
        .managed_executions = ctx.managed_executions,
        .monitors = ctx.monitors,
        .command_artifact_dir = ctx.command_artifact_dir,
        .terminal_owner_session_id = ctx.lifecycle_scope.session_id,
        .program_identity = ctx.programIdentity(),
        .terminal_transport_role = switch (ctx.lifecycle_scope.kind) {
            .interactive, .subagent => .interactive,
            .ask => .headless,
            .acp => .acp,
        },
        .lifecycle_allocator = ctx.session_allocator,
        .cancel_flag = runtimeCancelFlag(ctx),
        .tool_yield_flag = &ctx.worker.tool_yield_requested,
        .output_chunk_lifecycle_id = ctx.output_chunk_lifecycle_id,
        .output_chunk_ctx = ctx.output_chunk_ctx,
        .on_output_chunk = ctx.on_output_chunk,
        .command_timeout_ms = ctx.command_timeout_ms,
        .ask_question_ctx = if (builtin_tools_built and ctx.interactive) ctx.worker else null,
        .ask_question_batch = if (builtin_tools_built and ctx.interactive) requestQuestionBatchWithWorker else null,
        .questions_go_to_parent = ctx.questions_go_to_parent,
        .web_fetch_runtime = ctx.web_fetch_runtime,
        .web_fetch_artifact_store = ctx.web_fetch_artifact_store,
        .web_fetch_artifact_error = ctx.web_fetch_artifact_error,
        .tool_capabilities = capabilities,
        .web_search_backend = ctx.web_search_backend,
        .web_search_progress_ctx = ctx.web_search_progress_ctx,
        .on_web_search_progress = ctx.on_web_search_progress,
        .web_fetch_progress_ctx = ctx.web_fetch_progress_ctx,
        .on_web_fetch_progress = ctx.on_web_fetch_progress,
        .host_tool_provider = ctx.host_tool_provider,
        .mcp_ctx = ctx.mcp_ctx,
        .mcp_call_tool = ctx.mcp_call_tool,
        .mcp_search_tools = ctx.mcp_search_tools,
        .mcp_tool_schema = ctx.mcp_tool_schema,
        .mcp_access = ctx.mcp_access,
        .mcp_access_changed = ctx.mcp_access_changed,
        .mcp_input_responder = ctx.mcp_input_responder,
        .mcp_permission_rules = mcpRulesOf(ctx),
    };
}

fn terminal_lease_cleanup_dispatch_context(
    ctx: Context,
    arena: Allocator,
) tool_dispatch.DispatchContext {
    var dispatch = typedDispatchContext(ctx, arena);
    dispatch.cancel_flag = null;
    dispatch.tool_yield_flag = null;
    return dispatch;
}

pub fn stop_steering_detached_commands(ctx: Context, turn_id: u64) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.session_allocator);
    defer arena_state.deinit();
    return shell_impl.stopSteeringDetached(
        terminal_lease_cleanup_dispatch_context(ctx, arena_state.allocator()),
        turn_id,
    );
}

pub fn release_agent_terminal_lease(ctx: Context, session_id: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.session_allocator);
    defer arena_state.deinit();
    return shell_impl.releaseAgentWriteLease(
        terminal_lease_cleanup_dispatch_context(ctx, arena_state.allocator()),
        session_id,
    );
}

fn requestQuestionBatchWithWorker(
    raw_ctx: ?*anyopaque,
    response_alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
) Allocator.Error!?[][]u8 {
    const worker: *WorkerRuntime = @ptrCast(@alignCast(raw_ctx.?));
    const worker_alloc = std.heap.c_allocator;
    const worker_answers = try worker.requestQuestionBatchAnswerBlocking(worker_alloc, entries);
    defer freeQuestionAnswers(worker_alloc, worker_answers);

    const answers = worker_answers orelse return null;
    const copied_answers = try dupeQuestionAnswers(response_alloc, answers);
    return copied_answers;
}

fn dupeQuestionAnswers(alloc: Allocator, answers: []const []const u8) Allocator.Error![][]u8 {
    const copy = try alloc.alloc([]u8, answers.len);
    errdefer alloc.free(copy);

    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |answer| alloc.free(answer);
    }
    while (copied < answers.len) : (copied += 1) {
        copy[copied] = try alloc.dupe(u8, answers[copied]);
    }
    return copy;
}

fn freeQuestionAnswers(alloc: Allocator, maybe_answers: ?[][]u8) void {
    const answers = maybe_answers orelse return;
    for (answers) |answer| alloc.free(answer);
    alloc.free(answers);
}

fn runtimeCancelFlag(ctx: Context) *std.atomic.Value(bool) {
    return ctx.cancel_flag orelse &ctx.worker.worker_cancel_requested;
}

fn typedDispatchContextForCall(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
) tool_dispatch.DispatchContext {
    var dispatch = typedDispatchContext(ctx, arena);
    dispatch.tool_call_id = call.id;
    dispatch.tool_call_name = call.name;
    dispatch.tool_call_carried_by = call.carried_by;
    return dispatch;
}

const VisionProviderState = struct {
    runtime: Context,
    authorized_image_catalog: []const types.ImageAttachment,
    completion: ?ToolExecutionResult = null,
    execution_error: ?anyerror = null,
};

fn executeVisionProvider(
    maybe_ctx: ?*anyopaque,
    dispatch_ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const raw_ctx = maybe_ctx orelse unreachable;
    const state: *VisionProviderState = @ptrCast(@alignCast(raw_ctx));
    const request = input.as(tool_contracts.vision.VisionRequest);
    const execution = executeVisionRequest(
        state,
        dispatch_ctx.allocator,
        dispatch_ctx.scratch_allocator,
        request.*,
        dispatch_ctx.execution_authority orelse {
            state.execution_error = error.InvalidVisionExecutionAuthority;
            return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
        },
    ) catch |err| {
        state.execution_error = err;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    };
    state.completion = execution;
    return switch (execution.status) {
        .success => .{ .success = @constCast(execution.model_output) },
        .failure => .{ .failure = @constCast(execution.model_output) },
    };
}

fn executeVisionRequest(
    state: *VisionProviderState,
    alloc: Allocator,
    scratch: Allocator,
    request: tool_contracts.vision.VisionRequest,
    authority: command_admission.ToolExecutionAuthority,
) !ToolExecutionResult {
    const config: vision_executor.Config = .{
        .scratch_allocator = scratch,
        .observer = state.runtime.observer,
        .parent_call_id = if (state.runtime.output_chunk_lifecycle_id) |id| id.call_id else null,
        .stream_provider = state.runtime.agent_stream_provider,
        .api_key = state.runtime.api_key,
        .credential_source = state.runtime.credential_source,
        .gateway_team = state.runtime.gateway_team,
        .session_id = state.runtime.lifecycle_scope.session_id,
        .agent_trace = state.runtime.agent_trace,
        .retry_count = state.runtime.gateway_retry_count,
        .cancel_flag = state.runtime.cancel_flag,
        .trace_ctx = .{},
        .output_limit = state.runtime.context_limits.image_adapter_output_bytes,
        .gateway_routing = state.runtime.gatewayRouting(),
        .model = if (state.runtime.provider == .gateway)
            token_pass_team.modelForSideCall(.vision, state.runtime.model, image_provider.default_model)
        else
            state.runtime.provider_capabilities.vision_model orelse image_provider.default_model,
    };
    if (request.image_ids() != null) {
        if (authority != .ordinary) return error.InvalidVisionExecutionAuthority;
        return vision_executor.executeRequest(
            alloc,
            request,
            state.authorized_image_catalog,
            config,
        );
    }

    const approved_targets = switch (authority) {
        .vision_paths => |vision_authority| vision_authority.targets,
        .ordinary, .run_command, .file_mutation => return error.InvalidVisionExecutionAuthority,
    };
    const raw_paths = request.paths() orelse return error.InvalidVisionExecutionAuthority;
    if (raw_paths.len != approved_targets.len) return error.InvalidVisionExecutionAuthority;
    return executeVisionPathRequest(state, alloc, request, approved_targets, config);
}

fn executeVisionPathRequest(
    state: *VisionProviderState,
    alloc: Allocator,
    request: tool_contracts.vision.VisionRequest,
    approved_targets: []const command_admission.VisionPathExecutionTarget,
    config: vision_executor.Config,
) !ToolExecutionResult {
    const catalog = try alloc.alloc(types.ImageAttachment, approved_targets.len);
    defer alloc.free(catalog);
    var initialized: usize = 0;

    const snapshot_dir = image_attachments.createTempSnapshotDir(alloc) catch |err|
        return visionPathPreparationFailure(alloc, err);
    defer alloc.free(snapshot_dir);
    defer image_attachments.cleanupSnapshotDir(snapshot_dir);
    defer {
        image_attachments.discardImageSnapshots(alloc, catalog[0..initialized]);
        for (catalog[0..initialized]) |image| types.freeImageAttachment(alloc, image);
    }

    for (approved_targets, 0..) |target, index| {
        const image = image_attachments.captureBoundImageAttachment(
            alloc,
            target.canonical_path,
            target.identity,
            index + 1,
            snapshot_dir,
            .{ .cancel_flag = state.runtime.cancel_flag },
        ) catch |err| return visionPathPreparationFailure(alloc, err);
        catalog[index] = image;
        initialized += 1;
    }

    const image_ids = try alloc.alloc(usize, catalog.len);
    defer alloc.free(image_ids);
    for (image_ids, 0..) |*image_id, index| image_id.* = index + 1;
    const id_request: tool_contracts.vision.VisionRequest = .{
        .source = .{ .image_ids = image_ids },
        .focus = request.focus,
    };
    return vision_executor.executeRequest(alloc, id_request, catalog, config);
}

fn visionPathFailure(alloc: Allocator, err: anyerror) Allocator.Error!ToolExecutionResult {
    const details = [_]tool_result_errors.Detail{
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return .{
        .status = .failure,
        .status_detail = @errorName(err),
        .model_output = try tool_result_errors.toolExecutionFailureJson(alloc, .{
            .tool_name = "vision",
            .message = "Vision could not load an approved image path.",
            .details = &details,
            .suggestion = "Use an existing supported image under 20 MiB, or choose another image.",
        }),
    };
}

fn visionPathImagePreparationFailure(alloc: Allocator) Allocator.Error!ToolExecutionResult {
    const details = [_]tool_result_errors.Detail{
        .{ .name = "error", .value = .{ .string = "ImagePreparationFailed" } },
    };
    return .{
        .status = .failure,
        .status_detail = "ImagePreparationFailed",
        .model_output = try tool_result_errors.toolExecutionFailureJson(alloc, .{
            .tool_name = "vision",
            .message = "Vision could not prepare an approved image path.",
            .details = &details,
            .suggestion = image_attachments.image_preparation_failed_notice,
        }),
    };
}

fn visionPathPreparationFailure(
    alloc: Allocator,
    err: anyerror,
) !ToolExecutionResult {
    return switch (err) {
        error.OutOfMemory, error.Cancelled, error.TimedOut => err,
        error.ImagePreparationFailed => visionPathImagePreparationFailure(alloc),
        else => visionPathFailure(alloc, err),
    };
}

fn semanticFailure(output: []const u8) ToolExecutionResult {
    return .{ .status = .failure, .model_output = output };
}

fn semanticFailureTexts(texts: model_context_encoding.ModelAndDisplay) ToolExecutionResult {
    return .{ .status = .failure, .model_output = texts.model, .display_output = texts.display };
}

fn mcpRuntimeCapabilities(ctx: Context) tool_mcp_runtime.RuntimeCapabilities {
    return .{
        .context = ctx.mcp_ctx,
        .has_tool = ctx.mcp_has_tool,
        .validate_tool = ctx.mcp_validate_tool,
        .call_tool = ctx.mcp_call_tool,
        .access = ctx.mcp_access,
    };
}

pub fn withAdvertisedDynamicToolNames(ctx: Context, advertised_dynamic_tool_names: []const []const u8) Context {
    var copy = ctx;
    copy.advertised_dynamic_tool_names = advertised_dynamic_tool_names;
    return copy;
}

const EffectiveCommandTimeout = struct {
    timeout_ms: usize,
    started_ms: i64,
};

fn effectiveCommandTimeout(
    request_timeout_ms: u64,
    ambient_timeout_ms: ?usize,
    ambient_started_ms: ?i64,
    now_ms: i64,
) !EffectiveCommandTimeout {
    const requested = std.math.cast(usize, request_timeout_ms) orelse
        return error.InvalidToolArguments;
    const ambient = ambient_timeout_ms orelse return .{
        .timeout_ms = requested,
        .started_ms = now_ms,
    };
    const ambient_started = ambient_started_ms orelse now_ms;
    const elapsed: usize = if (now_ms <= ambient_started)
        0
    else
        std.math.cast(usize, now_ms - ambient_started) orelse std.math.maxInt(usize);
    return .{
        .timeout_ms = @min(requested, ambient -| elapsed),
        .started_ms = now_ms,
    };
}

fn commandReplayPolicy(
    environment: command_environment.Environment,
    has_replay_capability: bool,
    interactive: bool,
    continued: ?command_replay_store.CapturePolicy,
) ?command_replay_store.CapturePolicy {
    if (continued) |policy| return policy;
    return switch (environment) {
        .workspace_clean => null,
        .legacy => if (has_replay_capability or interactive)
            .best_effort
        else
            null,
        .clean, .user => if (has_replay_capability)
            .required
        else if (interactive)
            .best_effort
        else
            null,
    };
}

fn toolRunCommand(
    ctx: Context,
    arena: Allocator,
    request: tool_dispatch.RunCommandRequest,
    authority: command_admission.CommandExecutionAuthority,
) !ToolExecutionResult {
    const command = request.command;
    const cwd = request.resolved_cwd;
    const command_ctx = (try tool_admission.placementAsApproved(
        ctx.sandbox_policy,
        arena,
        ctx.workspace_root,
        managed_execution.admittedFingerprint(authority),
        .{
            .command = command,
            .resolved_cwd = cwd,
            .target_os = builtin.target.os.tag,
            .environment = request.environment,
        },
        std.meta.activeTag(request.environment) != .workspace_clean,
        null,
    )) orelse return error.CommandAdmissionChanged;
    const timeout = try effectiveCommandTimeout(
        request.timeout_ms,
        ctx.command_timeout_ms,
        ctx.command_timeout_started_ms,
        io_mod.milliTimestamp(),
    );
    const replay_policy = commandReplayPolicy(
        request.environment,
        ctx.session_child_capability != null or
            ctx.ephemeral_command_replay != null,
        ctx.interactive,
        if (ctx.command_replay_capture) |capture| capture.policy() else null,
    );

    if (comptime builtin.target.os.tag == .wasi or builtin.is_test) {
        if (ctx.workspace_executor) |executor| {
            return executeWorkspaceRunCommand(
                arena,
                request,
                command_ctx,
                authority,
                executor,
                timeout.timeout_ms,
            );
        }
    }
    if (comptime builtin.target.os.tag == .wasi) return error.WorkspaceUnavailable;

    try execution_router.validateConfigContext(.{
        .max_command_output_bytes = ctx.max_command_output_bytes,
    }, command_ctx);
    var route = try execution_router.prepareAuthorizedRoute(arena, command_ctx, authority);
    defer route.deinit(arena);

    const compatibility_result = try tool_dispatch.dispatchRunCommandCompatibility(
        typedDispatchContext(ctx, arena),
        ctx.tool_registry,
        request,
    );
    if (compatibility_result) |compatibility| {
        if (route != .approved_shell) return error.CommandAdmissionChanged;
        const intercepted_replay = try initCommandReplayCapture(
            arena,
            replay_policy,
            ctx.max_command_output_bytes,
            ctx.max_command_output_bytes,
            ctx.session_child_capability,
            ctx.ephemeral_command_replay,
            ctx.command_replay_capture,
            ctx.command_replay_unavailable,
        );
        const capture = intercepted_replay.capture;
        var transferred = false;
        defer if (!transferred) {
            if (capture) |candidate| candidate.abort(arena);
        };
        var callback = CommandReplayCaptureCallback{
            .alloc = arena,
            .capture = capture,
        };
        const output = switch (compatibility) {
            .success => |body| body,
            .failure => |body| body,
            .rich => {
                compatibility.deinit(arena);
                return error.RichCommandOutputUnsupported;
            },
        };
        if (compatibility == .success and capture != null and output.len > 0) {
            callback.accept(
                ctx.output_chunk_lifecycle_id,
                .stdout,
                output,
            ) catch |err| {
                if (err != error.CommandOutputCaptureFailed) return err;
                return finishCommandToolResult(
                    arena,
                    capture,
                    false,
                    &transferred,
                    null,
                    try command_result_mapping.Command.outputCaptureFailure(arena),
                );
            };
        }
        if (compatibility == .success and ctx.interactive and output.len > 0) {
            try ctx.on_output_chunk(
                ctx.output_chunk_ctx,
                ctx.output_chunk_lifecycle_id,
                .stdout,
                output,
            );
        }
        return finishCommandToolResult(
            arena,
            capture,
            intercepted_replay.unavailable and
                (ctx.command_replay_unavailable or callback.had_accepted_output),
            &transferred,
            null,
            .{
                .status = switch (compatibility) {
                    .success => .success,
                    .failure => .failure,
                    .rich => unreachable,
                },
                .model_output = output,
            },
        );
    }

    const replay_init = try initCommandReplayCapture(
        arena,
        replay_policy,
        ctx.max_command_output_bytes,
        execution_router.foregroundResultComparisonLimit(
            route,
            ctx.max_command_output_bytes,
        ),
        ctx.session_child_capability,
        ctx.ephemeral_command_replay,
        ctx.command_replay_capture,
        ctx.command_replay_unavailable,
    );
    const replay_capture = replay_init.capture;
    var replay_transferred = false;
    defer if (!replay_transferred) {
        if (replay_capture) |capture| capture.abort(arena);
    };
    var replay_callback = CommandReplayCaptureCallback{
        .alloc = arena,
        .capture = replay_capture,
    };

    const routed = execution_router.executePreparedRoute(.{
        .max_command_output_bytes = ctx.max_command_output_bytes,
        .cancel_flag = runtimeCancelFlag(ctx),
        .output_chunk_lifecycle_id = ctx.output_chunk_lifecycle_id,
        .output_chunk_ctx = ctx.output_chunk_ctx,
        .on_output_chunk = ctx.on_output_chunk,
        .accepted_output_chunk_ctx = if (replay_capture != null) @ptrCast(&replay_callback) else null,
        .on_accepted_output_chunk = if (replay_capture != null) CommandReplayCaptureCallback.onChunk else null,
        .callback_projection = if (ctx.interactive) .raw else .model_safe,
        .timeout_ms = timeout.timeout_ms,
        .timeout_started_ms = timeout.started_ms,
        .command_artifact_capability = ctx.session_child_capability,
        .command_artifact_dir = ctx.command_artifact_dir,
        .identity = ctx.programIdentity(),
    }, arena, route) catch |err| {
        if (err == error.TimeoutExpired) {
            return finishCommandToolResult(
                arena,
                replay_capture,
                replay_init.unavailable and
                    (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
                &replay_transferred,
                null,
                try command_result_mapping.Command.timeoutFailure(
                    arena,
                    command,
                    cwd,
                    timeout.timeout_ms,
                    timeout.started_ms,
                ),
            );
        }
        if (err == error.CommandOutputCaptureFailed) return finishCommandToolResult(
            arena,
            replay_capture,
            false,
            &replay_transferred,
            null,
            try command_result_mapping.Command.outputCaptureFailure(arena),
        );
        if (err == error.Cancelled and runtimeCancelFlag(ctx).load(.seq_cst)) {
            return finishCommandToolResult(
                arena,
                replay_capture,
                replay_init.unavailable and
                    (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
                &replay_transferred,
                null,
                .{
                    .status = .failure,
                    .cancelled = true,
                    .model_output = "command cancelled\n",
                },
            );
        }
        return err;
    };
    const result = routed.result;

    if (try command_result_mapping.Command.cancelledFailure(arena, result)) |cancelled| {
        return finishCommandToolResult(
            arena,
            replay_capture,
            replay_init.unavailable and
                (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
            &replay_transferred,
            result,
            cancelled,
        );
    }

    if (try command_result_mapping.Command.nonZeroFailure(arena, result)) |failure| {
        return finishCommandToolResult(
            arena,
            replay_capture,
            replay_init.unavailable and
                (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
            &replay_transferred,
            result,
            failure,
        );
    }

    return finishCommandToolResult(
        arena,
        replay_capture,
        replay_init.unavailable and
            (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
        &replay_transferred,
        result,
        .{
            .model_output = result.output,
            .command_result_json = if (result.command_result) |command_result| try command_result.toJson(arena) else null,
        },
    );
}

fn executeWorkspaceRunCommand(
    arena: Allocator,
    request: tool_dispatch.RunCommandRequest,
    command_ctx: command_admission.CommandContext,
    authority: command_admission.CommandExecutionAuthority,
    executor: js_host_workspace.Executor,
    configured_timeout_ms: ?usize,
) !ToolExecutionResult {
    if (std.meta.activeTag(request.environment) != .workspace_clean) return error.InvalidWorkspaceInput;
    var route = try execution_router.prepareAuthorizedRoute(
        arena,
        command_ctx,
        authority,
    );
    defer route.deinit(arena);

    const timeout_ms: u32 = @intCast(@min(
        @max(configured_timeout_ms orelse js_host_workspace.max_timeout_ms, js_host_workspace.min_timeout_ms),
        js_host_workspace.max_timeout_ms,
    ));
    const started_ms = io_mod.milliTimestamp();
    const result = executor.execute(
        arena,
        request.command,
        request.resolved_cwd,
        timeout_ms,
    ) catch |err| {
        if (err == error.WorkspaceDeadline) {
            return command_result_mapping.Command.timeoutFailure(
                arena,
                request.command,
                request.resolved_cwd,
                timeout_ms,
                started_ms,
            );
        }
        return err;
    };
    var replay_transferred = false;
    if (try command_result_mapping.Command.cancelledFailure(arena, result)) |cancelled| {
        return finishCommandToolResult(
            arena,
            null,
            false,
            &replay_transferred,
            result,
            cancelled,
        );
    }
    if (try command_result_mapping.Command.nonZeroFailure(arena, result)) |failure| {
        return finishCommandToolResult(
            arena,
            null,
            false,
            &replay_transferred,
            result,
            failure,
        );
    }
    return finishCommandToolResult(
        arena,
        null,
        false,
        &replay_transferred,
        result,
        .{
            .model_output = result.output,
            .command_result_json = if (result.command_result) |command_result|
                try command_result.toJson(arena)
            else
                null,
        },
    );
}

const CommandReplayCaptureCallback = struct {
    alloc: Allocator,
    capture: ?*command_replay_store.Capture,
    had_accepted_output: bool = false,

    fn onChunk(
        raw_ctx: *anyopaque,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) !void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        return self.accept(lifecycle_id, stream, chunk);
    }

    fn accept(
        self: *@This(),
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) !void {
        _ = lifecycle_id;
        if (chunk.len == 0) return;
        self.had_accepted_output = true;
        if (self.capture) |capture| {
            switch (capture.policy()) {
                .required => try capture.appendAcceptedRequired(
                    self.alloc,
                    stream,
                    chunk,
                ),
                .best_effort => capture.appendAccepted(self.alloc, stream, chunk),
            }
        }
    }
};

const CommandReplayCaptureInit = struct {
    capture: ?*command_replay_store.Capture = null,
    unavailable: bool = false,
};

fn initCommandReplayCapture(
    arena: Allocator,
    replay_policy: ?command_replay_store.CapturePolicy,
    inline_limit: usize,
    comparison_limit: usize,
    capability: ?*session_child_store.SessionChildCapability,
    ephemeral_store: ?*command_replay_store.EphemeralStore,
    continued_capture: ?*command_replay_store.Capture,
    continued_unavailable: bool,
) !CommandReplayCaptureInit {
    const policy = replay_policy orelse return .{};
    if (continued_unavailable) {
        if (policy == .required) return error.CommandOutputCaptureFailed;
        return .{ .unavailable = true };
    }
    if (continued_capture) |capture| {
        capture.setComparisonLimit(comparison_limit);
        return .{ .capture = capture };
    }
    const capture_inline_limit = if (policy == .required) 0 else inline_limit;
    const capture = (if (capability) |saved|
        command_replay_store.Capture.create(arena, capture_inline_limit, saved)
    else if (ephemeral_store) |ephemeral|
        command_replay_store.Capture.createEphemeral(arena, capture_inline_limit, ephemeral)
    else
        command_replay_store.Capture.create(arena, capture_inline_limit, null)) catch |err| {
        if (policy == .required) return err;
        debug_trace.logf(
            "session",
            "command replay capture initialization unavailable err={s}",
            .{@errorName(err)},
        );
        return .{ .unavailable = true };
    };
    capture.setPolicyBeforeCapture(policy);
    capture.setComparisonLimit(comparison_limit);
    return .{ .capture = capture };
}

fn finishCommandToolResult(
    arena: Allocator,
    capture: ?*command_replay_store.Capture,
    replay_unavailable: bool,
    replay_transferred: *bool,
    process_result: ?command_contract.RunCommandResult,
    result: ToolExecutionResult,
) !ToolExecutionResult {
    var owned = result;
    if (capture) |candidate| switch (candidate.policy()) {
        .required => candidate.sealRequired(arena) catch {
            owned = try command_result_mapping.Command.outputCaptureFailure(arena);
        },
        .best_effort => {},
    };
    if (process_result) |command_result| {
        if (commandProcessPresentation(command_result)) |presentation| {
            var memory = owned.tool_result_memory orelse types.ToolResultMemory{};
            memory.command_process_presentation = presentation;
            owned.tool_result_memory = memory;
        }
    }
    if (replay_unavailable) {
        var memory = owned.tool_result_memory orelse types.ToolResultMemory{};
        memory.command_output_replay = .unavailable;
        owned.tool_result_memory = memory;
    }
    owned.command_replay_capture = capture;
    if (capture != null) replay_transferred.* = true;
    return owned;
}

fn commandProcessPresentation(
    result: command_contract.RunCommandResult,
) ?types.CommandProcessPresentation {
    const command_result = result.command_result orelse return null;
    const foreground = command_result;
    if (foreground.timed_out) return .timed_out;
    if (foreground.signal) |signal| return .{ .signal = signal };
    if (foreground.exit_code) |exit_code| {
        if (exit_code != 0) return .{ .exit_code = exit_code };
    }
    return null;
}

const SubagentProviderState = struct {
    runtime: Context,
    call: ToolCall,
    completion_sink: *?types.SubagentStatus,
    authorized_image_catalog: []const types.ImageAttachment = &.{},
};

fn requestDerivedSubagentSessionTitle(alloc: Allocator, call: ToolCall) Allocator.Error!?[]u8 {
    const action = try tool_presentation.subagentAction(alloc, call, .identity) orelse return null;
    alloc.free(action.detail);
    return action.label;
}

const SubagentProgressBridge = struct {
    alloc: Allocator,
    call: ToolCall,
    renderer: types.SubagentStatusRenderer,
    progress_ctx: *anyopaque,
    progress_fn: *const fn (*anyopaque, types.ToolLifecycleId, []const u8) void,
    lifecycle_id: types.ToolLifecycleId,

    fn init(alloc: Allocator, ctx: Context, call: ToolCall) ?SubagentProgressBridge {
        return .{
            .alloc = alloc,
            .call = call,
            .renderer = ctx.subagent_status_renderer orelse return null,
            .progress_ctx = ctx.tool_progress_ctx orelse return null,
            .progress_fn = ctx.on_tool_progress orelse return null,
            .lifecycle_id = ctx.output_chunk_lifecycle_id orelse return null,
        };
    }

    fn sink(self: *SubagentProgressBridge) subagent_tool_host.ProgressSink {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(raw: *anyopaque, status: types.SubagentStatus) void {
        const self: *SubagentProgressBridge = @ptrCast(@alignCast(raw));
        var rendered_status = status;
        const session_title = requestDerivedSubagentSessionTitle(self.alloc, self.call) catch null;
        defer if (session_title) |title| self.alloc.free(title);
        rendered_status.session_title = session_title;
        var status_buf: [256]u8 = undefined;
        const status_line = self.renderer.render(&status_buf, rendered_status);
        if (status_line.len == 0) return;
        const first_line = (tool_presentation.formatSubagentPlainAction(self.alloc, self.call, .active) catch return) orelse return;
        defer self.alloc.free(first_line);
        const row = self.alloc.print("● {s}\n  {s}", .{ first_line, status_line }) catch return;
        defer self.alloc.free(row);
        self.progress_fn(self.progress_ctx, self.lifecycle_id, row);
    }
};

fn subagentProviderRefusal(
    alloc: Allocator,
    why: subagent_refusal.Refusal,
) Allocator.Error!subagent_tool_provider.Result {
    return .{ .status = .failure, .body = try why.body(alloc) };
}

const SubagentApprovalCheck = struct {
    runtime: Context,
    agent: []const u8 = "",

    fn check(raw: *anyopaque, arena: Allocator, call: ToolCall) anyerror!?[]const u8 {
        const self: *SubagentApprovalCheck = @ptrCast(@alignCast(raw));
        const ctx = self.runtime;
        if (ctx.tool_registry.lookup(call.name) == null and
            !containsName(ctx.advertised_dynamic_tool_names, call.name))
        {
            return try arena.dupe(u8, "your parent's permissions cannot check this action");
        }
        const check_call = types.ToolCall{
            .id = try arena.print("subagent:{s}:{s}", .{ self.agent, call.id }),
            .name = call.name,
            .arguments_json = call.arguments_json,
        };
        return switch (try checkNestedCall(ctx, arena, check_call, null)) {
            .allow => null,
            .deny, .needs_person => |message| message,
        };
    }
};

pub fn checkSubagentApprovalCall(
    ctx: Context,
    arena: Allocator,
    agent: []const u8,
    call: ToolCall,
) anyerror!?[]const u8 {
    var approval_check = SubagentApprovalCheck{
        .runtime = ctx,
        .agent = agent,
    };
    return SubagentApprovalCheck.check(&approval_check, arena, call);
}

fn withSavedImagesNamed(
    arena: Allocator,
    request: subagent_model_contract.Request,
    catalog: []const types.ImageAttachment,
) Allocator.Error!subagent_model_contract.Request {
    var routed = request;
    switch (routed) {
        .message => |*message| {
            if (std.mem.eql(u8, message.agent, subagent_model_contract.parent_agent)) return routed;
            const named = try image_attachments.nameSavedImages(arena, message.message, catalog);
            if (named.ptr == message.message.ptr) return routed;
            if (named.len > subagent_model_contract.max_message_bytes) {
                debug_trace.logf("subagent", "image names left out agent={s} reason=too_long bytes={d}", .{ message.agent, named.len });
                return routed;
            }
            message.message = @constCast(named);
        },
        else => {},
    }
    return routed;
}

fn executeSubagentProvider(
    raw_context: ?*anyopaque,
    arena: Allocator,
    request: *subagent_model_contract.Request,
    invocation_id: []const u8,
) subagent_tool_provider.ExecuteError!subagent_tool_provider.Result {
    const state: *SubagentProviderState = @ptrCast(@alignCast(raw_context.?));
    const ctx = state.runtime;
    const host = ctx.subagent_host orelse
        return subagentProviderRefusal(arena, .host_unavailable);
    const caller_id = ctx.subagent_caller_id orelse
        return subagentProviderRefusal(arena, .{ .caller_unavailable = .unidentified });
    const identity_epoch = host.issueOperationIdentity(invocation_id);
    var progress_bridge = SubagentProgressBridge.init(arena, ctx, state.call);
    var approval_check = SubagentApprovalCheck{
        .runtime = ctx,
        .agent = switch (request.*) {
            .approve => |value| value.agent,
            else => "",
        },
    };
    var routed = try withSavedImagesNamed(arena, request.*, state.authorized_image_catalog);
    const output = host.executeManaged(arena, &routed, .{
        .observer = ctx.observer,
        .caller_id = caller_id,
        .invocation_id = invocation_id,
        .parent_permission_mode = ctx.permission_mode,
        .root_user_intent_context = ctx.root_user_intent_context,
        .root_user_messages = ctx.root_user_messages,
        .root_user_evidence_complete = ctx.root_user_evidence_complete,
        .defaults = .{
            .provider = ctx.provider,
            .model = ctx.model,
            .effort = ctx.effort,
            .fast_mode = ctx.fast_mode,
            .ultrafast_mode = ctx.ultrafast_mode,
            .conversation_language = ctx.session.languageSnapshot(),
        },
        .max_result_bytes = ctx.max_tool_result_bytes,
        .timestamp_ms = io_mod.milliTimestamp(),
        .identity_epoch = identity_epoch,
        .cancel_flag = runtimeCancelFlag(ctx),
        .caller_worker = ctx.worker,
        .turn_messages = ctx.current_turn_messages,
        .approval_check = .{ .context = &approval_check, .check_fn = SubagentApprovalCheck.check },
        .progress = if (progress_bridge) |*bridge| bridge.sink() else null,
        .model_capability_resolver = ctx.model_capability_resolver,
        .model_override_resolver = ctx.model_override_resolver,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Cancelled) return error.Cancelled;
        debug_trace.logf("subagent", "host failure err={s}", .{@errorName(err)});
        return subagentProviderRefusal(arena, .{ .host_failure = .internal });
    };
    if (output.final_status) |status_value| {
        var status = status_value;
        status.session_title = requestDerivedSubagentSessionTitle(arena, state.call) catch null;
        state.completion_sink.* = status;
    }
    return .{
        .status = if (output.success) .success else .failure,
        .body = output.body,
        .started = output.started,
    };
}

fn noopOutput(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) !void {}

const TestCapturedShellInput = struct {
    command: []u8,
    profile: ?command_environment.Profile,
    timeout_ms: u64,

    fn deinit(self: *TestCapturedShellInput, alloc: Allocator) void {
        alloc.free(self.command);
        alloc.destroy(self);
    }
};

fn decodeTestCapturedShell(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    }
    for (parsed.value.object.keys()) |name| {
        if (!std.mem.eql(u8, name, "action") and
            !std.mem.eql(u8, name, "command") and
            !std.mem.eql(u8, name, "profile") and
            !std.mem.eql(u8, name, "timeout_ms"))
        {
            return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
        }
    }
    const action = parsed.value.object.get("action") orelse
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    const command = parsed.value.object.get("command") orelse
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    if (action != .string or !std.mem.eql(u8, action.string, "run") or
        command != .string)
    {
        return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
    }
    const profile: ?command_environment.Profile = if (parsed.value.object.get("profile")) |value| blk: {
        if (value == .null) break :blk null;
        if (value != .string) {
            return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
        }
        break :blk std.meta.stringToEnum(
            command_environment.Profile,
            value.string,
        ) orelse return .{ .failure = try ctx.allocator.dupe(
            u8,
            "invalid captured shell input",
        ) };
    } else null;
    const timeout_ms: u64 = if (parsed.value.object.get("timeout_ms")) |value| blk: {
        if (value != .integer or value.integer <= 0) {
            return .{ .failure = try ctx.allocator.dupe(u8, "invalid captured shell input") };
        }
        break :blk @intCast(value.integer);
    } else 600_000;
    const input = try ctx.allocator.create(TestCapturedShellInput);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .command = try ctx.allocator.dupe(u8, command.string),
        .profile = profile,
        .timeout_ms = timeout_ms,
    };
    return .{ .input = .{
        .ptr = input,
        .deinit_fn = struct {
            fn deinit(raw: *anyopaque, alloc: Allocator) void {
                const value: *TestCapturedShellInput = @ptrCast(@alignCast(raw));
                value.deinit(alloc);
            }
        }.deinit,
    } };
}

fn validateTestCapturedShell(
    _: tool_dispatch.DispatchContext,
    _: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

fn testCapturedShellFalse(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn callTestCapturedShell(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(TestCapturedShellInput);
    const backend = ctx.run_command_backend orelse return .{
        .failure = try ctx.allocator.dupe(u8, "captured shell backend unavailable"),
    };
    var shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&shell_buffer);
    const environment = shell_resolver.environment(
        ctx.allocator,
        configured,
        input.profile,
    ) catch return .{
        .failure = try ctx.allocator.dupe(u8, "captured shell profile unavailable"),
    };
    defer switch (environment) {
        .clean, .user => |path| ctx.allocator.free(path),
        .legacy, .workspace_clean => {},
    };
    return backend.execute(ctx, .{
        .command = input.command,
        .resolved_cwd = ctx.workspace_root,
        .environment = environment,
        .timeout_ms = input.timeout_ms,
    });
}

const test_captured_shell = blk: {
    var tool = test_builtin_tools.shell;
    tool.executor_kind = .run_command;
    tool.decode = decodeTestCapturedShell;
    tool.validate = validateTestCapturedShell;
    tool.call = callTestCapturedShell;
    tool.captured_command_fn = null;
    tool.process_local_fn = null;
    tool.reads_only_fn = testCapturedShellFalse;
    tool.irreversible_fn = testCapturedShellFalse;
    break :blk tool;
};

const test_tool_registry = tool_dispatch.Registry{ .tools = &.{
    test_builtin_tools.glob_files,
    test_builtin_tools.grep_files,
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_builtin_tools.web_fetch,
    test_builtin_tools.web_search,
    test_captured_shell,
    test_builtin_tools.install_skill,
    test_builtin_tools.subagent,
    test_builtin_tools.toolbox,
    test_builtin_tools.ask_user_question,
    test_builtin_tools.read_tool_result,
} };

fn gatherNoopTestContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopTestStaticContext(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTestTransientContext(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

const test_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.tool_runtime_context",
    .gather_project_context_fn = gatherNoopTestContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopTestStaticContext,
    .append_transient_fn = appendNoopTestTransientContext,
} };

const test_review_calls = [_]ToolCall{
    .{ .id = "test-review", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf test\",\"timeout_ms\":600000}" },
};
const test_review_root_messages = [_][]const u8{"test root request"};

fn testReviewTurn() permission_auto_classifier.ReviewTurnContext {
    return .{
        .model = "openai/gpt-5",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &test_review_calls },
        .target_call_id = "test-review",
        .origin = .root,
        .trusted_root_context = test_review_root_messages[0],
    };
}

const shell_snapshot = @import("../terminal/shell_snapshot.zig");

const TestRuntime = struct {
    observer: ?*observation.Observer = null,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    tool_registry: tool_dispatch.Registry = test_tool_registry,
    worker: WorkerRuntime = .{},
    session: SessionRuntime = .{ .max_history_turns = 8 },
    subagent_host: ?*subagent_tool_host.Runtime = null,
    subagent_caller_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    user_turn_id: u64 = 0,
    model: []const u8 = "",
    reviewer_model: []const u8 = "",
    session_allocator: Allocator = std.testing.allocator,
    workspace_root: []const u8 = "/tmp",
    ignored_list_entries: []const []const u8 = &.{},
    skills_dir: []const u8 = "",
    tracker: ?*change_tracker.ChangeTracker = null,
    permission_rules: types.PermissionRuleSet = .{},
    permission_grants: []const PermissionGrant = &.{},
    session_grants: []const PermissionGrant = &.{},
    cancel_flag: ?*std.atomic.Value(bool) = null,
    permission_mode: PermissionMode = .ask,
    max_command_output_bytes: usize = 64 * 1024,
    max_tool_result_bytes: usize = 64 * 1024,
    api_key: []const u8 = "",
    provider: model_provider.ProviderId = .gateway,
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .fx_search = true,
        .vision_fallback = true,
    },
    gateway_team: ?[]const u8 = null,
    gateway_retry_count: usize = 0,
    gateway_chat_url: []const u8 = "",
    context_limits: context_limits.Values = .{},
    command_artifact_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    command_timeout_ms: ?usize = null,
    interactive: bool = true,
    host_tool_provider: ?tool_dispatch.HostToolProvider = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_has_tool: ?tool_mcp_runtime.HasToolFn = null,
    mcp_validate_tool: ?tool_mcp_runtime.ValidateToolFn = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_access_changed: ?tool_mcp_runtime.AccessChangedFn = null,
    mcp_snapshot_tool: ?tool_mcp_runtime.SnapshotToolFn = null,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    advertised_dynamic_tool_names: []const []const u8 = &.{},
    auto_classifier: permission_auto_classifier.Classifier = .disabled(),
    web_search_runtime_ready: bool = false,
    web_search_backend: ?tool_dispatch.WebSearchBackend = null,
    web_search_progress_ctx: ?*anyopaque = null,
    on_web_search_progress: ?tool_dispatch.WebSearchProgressFn = null,
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?tool_dispatch.WebFetchProgressFn = null,
    workspace_executor: ?js_host_workspace.Executor = null,
    host_sandbox_default: tool_admission.HostSandboxDefault = .none,

    fn deinit(self: *TestRuntime, alloc: Allocator) void {
        self.worker.deinit(alloc);
        self.session.deinit(alloc);
        shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    }

    fn context(self: *TestRuntime) Context {
        return .{
            .workspace_root = self.workspace_root,
            .ignored_list_entries = self.ignored_list_entries,
            .max_list_entries = 100,
            .max_read_file_bytes = 64 * 1024,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = self.max_command_output_bytes,
            .max_tool_result_bytes = self.max_tool_result_bytes,
            .api_key = self.api_key,
            .agent_stream_provider = self.agent_stream_provider,
            .observer = self.observer,
            .gateway_team = self.gateway_team,
            .provider = self.provider,
            .provider_capabilities = self.provider_capabilities,
            .model = self.model,
            .reviewer_model = self.reviewer_model,
            .gateway_retry_count = self.gateway_retry_count,
            .gateway_chat_url = self.gateway_chat_url,
            .agent_step_limit = 0,
            .permission_mode = self.permission_mode,
            .permission_grants = self.permission_grants,
            .session_grants = self.session_grants,
            .permission_rules = self.permission_rules,
            .tool_registry = self.tool_registry,
            .subagent_host = self.subagent_host,
            .subagent_caller_id = self.subagent_caller_id,
            .lifecycle_scope = .{ .kind = .interactive, .workspace_root = "", .session_id = self.session_id },
            .user_turn_id = self.user_turn_id,
            .worker = &self.worker,
            .permission_prompter = if (self.interactive)
                tool_admission.workerPrompter(&self.worker)
            else
                null,
            .cancel_flag = self.cancel_flag,
            .session = &self.session,
            .session_allocator = self.session_allocator,
            .skills_dir = self.skills_dir,
            .context_registry = test_context_registry,
            .context_limits = self.context_limits,
            .output_chunk_ctx = undefined,
            .on_output_chunk = noopOutput,
            .command_artifact_dir = self.command_artifact_dir,
            .session_child_capability = self.session_child_capability,
            .ephemeral_command_replay = self.ephemeral_command_replay,
            .command_timeout_ms = self.command_timeout_ms,
            .tracker = self.tracker,
            .host_tool_provider = self.host_tool_provider,
            .mcp_ctx = self.mcp_ctx,
            .mcp_has_tool = self.mcp_has_tool,
            .mcp_validate_tool = self.mcp_validate_tool,
            .mcp_call_tool = self.mcp_call_tool,
            .mcp_search_tools = self.mcp_search_tools,
            .mcp_tool_schema = self.mcp_tool_schema,
            .mcp_access_changed = self.mcp_access_changed,
            .mcp_snapshot_tool = self.mcp_snapshot_tool,
            .mcp_input_responder = self.mcp_input_responder,
            .advertised_dynamic_tool_names = self.advertised_dynamic_tool_names,
            .auto_classifier = self.auto_classifier,
            .permission_review_turn = testReviewTurn(),
            .web_fetch_runtime = self.web_fetch_runtime,
            .web_fetch_artifact_store = self.web_fetch_artifact_store,
            .web_fetch_artifact_error = self.web_fetch_artifact_error,
            .web_search_runtime_ready = self.web_search_runtime_ready,
            .web_search_backend = self.web_search_backend,
            .web_search_progress_ctx = self.web_search_progress_ctx,
            .on_web_search_progress = self.on_web_search_progress,
            .web_fetch_progress_ctx = self.web_fetch_progress_ctx,
            .on_web_fetch_progress = self.on_web_fetch_progress,
            .workspace_executor = self.workspace_executor,
            .host_sandbox_default = self.host_sandbox_default,
            .interactive = self.interactive,
        };
    }
};

const FullQuestionBatchExecution = struct {
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    max_tool_result_bytes: usize,
    result: ?ToolExecutionResult = null,
    err: ?anyerror = null,

    fn run(self: *FullQuestionBatchExecution) void {
        self.result = executeToolCallAuthorized(self.ctx, .{
            .call_allocator = self.arena,
            .result_allocator = self.arena,
            .call = self.call,
            .authority = .ordinary,
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .max_tool_result_bytes = self.max_tool_result_bytes,
        }) catch |err| {
            self.err = err;
            return;
        };
    }
};

const VisionGatewayResponse = struct {
    status: std.http.Status = .ok,
    content: ?[]const u8 = null,
    usage: types.Usage = .{},
    generation_id: ?[]const u8 = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
};

const VisionGatewayFixture = struct {
    alloc: Allocator,
    responses: []const VisionGatewayResponse,
    allocation_probe: ?*std.testing.FailingAllocator = null,
    allocation_index_at_stream: ?usize = null,
    payloads: std.ArrayList([]u8) = .empty,
    call_count: usize = 0,
    cancel_after_call: ?usize = null,
    last_api_key: []const u8 = "",
    last_team: ?[]const u8 = null,
    last_model: []const u8 = "",
    last_retry_count: usize = 0,

    fn deinit(self: *VisionGatewayFixture) void {
        for (self.payloads.items) |payload| self.alloc.free(payload);
        self.payloads.deinit(self.alloc);
    }

    fn provider(self: *VisionGatewayFixture) agent_stream_provider.Provider {
        var result = test_builtin_gateway.agent_stream_provider;
        result.context = self;
        result.stream_fn = stream;
        return result;
    }

    fn stream(
        context: ?*anyopaque,
        _: Allocator,
        request: agent_stream_provider.ModelRequest,
    ) anyerror!agent_stream_provider.Result {
        const self: *VisionGatewayFixture = @ptrCast(@alignCast(context.?));
        if (self.allocation_probe) |probe| {
            self.allocation_index_at_stream = probe.alloc_index;
        }
        const response_index = self.call_count;
        self.call_count += 1;
        const payload = try test_builtin_gateway.buildAgentRequest(self.alloc, request.data());
        defer self.alloc.free(payload);
        try self.payloads.append(self.alloc, try self.alloc.dupe(u8, payload));
        self.last_api_key = request.credential.secret() orelse "";
        self.last_team = request.credential.tenant();
        self.last_model = request.model;
        self.last_retry_count = request.retry_count;
        if (self.cancel_after_call == self.call_count) request.cancel_flag.store(true, .seq_cst);
        if (response_index >= self.responses.len) return error.UnexpectedVisionGatewayCall;
        const response = self.responses[response_index];
        try request.admission.admit();
        request.delivery.markPossiblySent();
        if (response.status != .ok) return .{ .failed = .{ .kind = .provider_error } };
        if (request.credential.credentialSource() == null) return error.MissingCredentialSource;
        return .{ .completed = .{
            .completion = .{
                .content = response.content,
                .generation_id = response.generation_id,
                .finish_reason = .stop,
                .usage = response.usage,
            },
        } };
    }
};

const OneShotFailingAllocator = struct {
    failing: std.testing.FailingAllocator,

    fn init(alloc: Allocator, fail_index: usize) OneShotFailingAllocator {
        return .{ .failing = .init(alloc, .{
            .fail_index = fail_index,
            .resize_fail_index = 0,
        }) };
    }

    fn allocator(self: *OneShotFailingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn allocate(
        raw: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        const result = self.failing.allocator().rawAlloc(
            len,
            alignment,
            return_address,
        );
        if (result == null and self.failing.has_induced_failure) {
            self.failing.fail_index = std.math.maxInt(usize);
        }
        return result;
    }

    fn resize(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        return self.failing.allocator().rawResize(
            memory,
            alignment,
            new_len,
            return_address,
        );
    }

    fn remap(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        return self.failing.allocator().rawRemap(
            memory,
            alignment,
            new_len,
            return_address,
        );
    }

    fn free(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        self.failing.allocator().rawFree(memory, alignment, return_address);
    }
};

const HeldShellCall = struct {
    ctx: Context,
    request: tool_contracts.ToolExecutionRequest,

    fn run(self: *HeldShellCall) void {
        _ = executeToolCallAuthorized(self.ctx, self.request) catch return;
    }
};

const TestBridgeAgent = struct {
    rt: *TestRuntime,
    grants: []const PermissionGrant,

    fn capability(self: *TestBridgeAgent) mcp_call_capability.AgentCapability {
        return .{ .context = @ptrCast(self), .id = 900, .open_fn = open };
    }

    fn open(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
        const self: *TestBridgeAgent = @ptrCast(@alignCast(raw));
        var ctx = self.rt.context();
        ctx.permission_grants = self.grants;
        ctx.session_grants = self.grants;
        return openBridgeRequest(arena, .{ .ctx = ctx }, opening);
    }
};
