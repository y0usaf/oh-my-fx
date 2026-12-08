const std = @import("std");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const observation = @import("../agent/runtime/observation.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const command_admission = @import("../permissions/command_admission.zig");
const sandbox_policy = @import("../runner/runner.zig");
const core_permissions = @import("../permissions/permissions.zig");
const core_types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const command_environment = @import("../execution/command_environment.zig");
const child_env = @import("../child_env/child_env.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const message = @import("../shared/message.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const mod_registry = @import("../mods/registry.zig");
const permission_gate = @import("../permissions/permission_gate.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const read_tracker_mod = @import("../workspace/read_tracker.zig");
const session_child_store = @import("../session/session_child_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const command_runner = @import("../execution/command_runner.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const subagent_tool_provider = @import("../subagent/tool_provider.zig");
const text_utils = @import("../shared/text_utils.zig");
const web_fetch_runtime = @import("web_fetch_runtime.zig");
const web_fetch_artifacts = @import("../session/web_fetch_artifacts.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const host = @import("../hosts/host.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const mcp_call_capability = @import("mcp_call_capability.zig");
const web_search_contract = @import("web_search_contract.zig");
const context_limits = @import("../config/context_limits.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const tool_args = @import("tool_args.zig");
const tool_presentation = @import("tool_presentation.zig");
const result_commit = @import("result_commit.zig");

const Allocator = std.mem.Allocator;

pub const presentation_scratch_allocator: Allocator = if (@import("builtin").is_test)
    std.testing.allocator
else
    std.heap.c_allocator;

pub const default_ignored_list_entries = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
};
pub const default_max_list_entries: usize = 100;
pub const default_max_read_file_bytes: usize = 50 * 1024;
pub const default_max_read_file_lines: usize = 400;
pub const default_max_read_file_line_len: usize = 2000;

pub const web_search_unavailable_message = "web_search is unavailable: no local runtime with a configured Gateway transport policy is installed";
pub const terminal_unavailable_message =
    "{\"error\":{\"tool\":\"shell\",\"code\":\"unsupported_host\",\"retryable\":false}}";
const terminal_saved_session_required_message =
    "TTY shell actions require a saved fx session.";
const terminal_saved_session_required_suggestion =
    "Use shell.run with tty=false, or rerun without --no-save.";

pub const ToolCapabilities = struct {
    web_search_runtime_ready: bool = false,
    terminal: host.TerminalSupport = .unsupported,

    pub fn for_host(host_capabilities: host.Capabilities) ToolCapabilities {
        return .{ .terminal = host_capabilities.terminal };
    }

    pub fn terminalAvailable(self: ToolCapabilities) bool {
        return self.terminal.isSupported();
    }
};

pub const WebSearchProgressFn = *const fn (*anyopaque, []const u8, core_types.WebSearchProgress) void;
pub const WebFetchProgressFn = *const fn (*anyopaque, []const u8, core_types.WebFetchProgress) void;

pub const WebSearchBackendFn = *const fn (
    *anyopaque,
    DispatchContext,
    web_search_contract.Request,
) anyerror!web_search_contract.ExecutionOutput;

pub const WebSearchBackend = struct {
    ctx: *anyopaque,
    execute_fn: WebSearchBackendFn,

    pub fn execute(
        self: WebSearchBackend,
        ctx: DispatchContext,
        request: web_search_contract.Request,
    ) !web_search_contract.ExecutionOutput {
        return self.execute_fn(self.ctx, ctx, request);
    }
};

pub const VisionProviderFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    ToolInput,
) DispatchError!ToolResult;

pub const VisionProvider = struct {
    ctx: ?*anyopaque = null,
    execute_fn: VisionProviderFn,

    pub fn execute(
        self: VisionProvider,
        ctx: DispatchContext,
        input: ToolInput,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, input);
    }
};

pub const ContextNoticeSinkFn = *const fn (?*anyopaque, []const u8) error{OutOfMemory}!void;

pub const ToolInput = struct {
    ptr: *anyopaque,
    deinit_fn: *const fn (ptr: *anyopaque, alloc: Allocator) void,

    pub fn as(self: ToolInput, comptime T: type) *T {
        return @ptrCast(@alignCast(self.ptr));
    }

    pub fn deinit(self: ToolInput, alloc: Allocator) void {
        self.deinit_fn(self.ptr, alloc);
    }
};

pub const ToolResult = union(enum) {
    success: []u8,
    failure: []u8,
    rich: struct { text: []u8, images: []core_types.ToolImage, is_error: bool = false },

    pub fn deinit(self: ToolResult, alloc: Allocator) void {
        switch (self) {
            .success => |body| alloc.free(body),
            .failure => |body| alloc.free(body),
            .rich => |content| {
                alloc.free(content.text);
                core_types.freeToolImages(alloc, content.images);
            },
        }
    }

    pub fn intoAuthorized(self: ToolResult) AuthorizedDispatchResult {
        return switch (self) {
            .success => |body| .{ .status = .success, .body = body },
            .failure => |body| .{ .status = .failure, .body = body },
            .rich => |content| .{ .status = if (content.is_error) .failure else .success, .body = content.text, .images = content.images },
        };
    }
};

pub const ModelContentKind = enum { ordinary, complete_skill };

pub const HostToolProviderFn = *const fn (
    *anyopaque,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    usize,
    ?*std.atomic.Value(bool),
) DispatchError!ToolResult;

pub const HostToolProvider = struct {
    context: *anyopaque,
    call_fn: HostToolProviderFn,

    pub fn call(
        self: HostToolProvider,
        alloc: Allocator,
        name: []const u8,
        call_id: []const u8,
        arguments_json: []const u8,
        max_result_bytes: usize,
        cancel_flag: ?*std.atomic.Value(bool),
    ) DispatchError!ToolResult {
        return self.call_fn(
            self.context,
            alloc,
            name,
            call_id,
            arguments_json,
            max_result_bytes,
            cancel_flag,
        );
    }
};

pub const DecodeResult = union(enum) {
    input: ToolInput,
    failure: []u8,
};

pub const DispatchError = std.json.ParseError(std.json.Scanner) || error{
    OutOfMemory,
    InvalidToolArguments,
    InvalidPath,
    FileNotFound,
    HomeNotSet,
    PathOutsideWorkspace,
    WorkspaceUnavailable,
    Cancelled,
    TerminalHungUp,
};

pub const RunCommandRequest = struct {
    command: []const u8,
    resolved_cwd: []const u8,
    environment: command_environment.Environment,
    timeout_ms: u64,
};

pub const RunCommandBackendFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    RunCommandRequest,
) DispatchError!ToolResult;

pub const RunCommandBackend = struct {
    ctx: ?*anyopaque = null,
    execute_fn: RunCommandBackendFn,

    pub fn execute(
        self: RunCommandBackend,
        ctx: DispatchContext,
        request: RunCommandRequest,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, request);
    }
};

pub const RemoteSetupContext = struct {
    allowed: bool = false,
    session_key: ?[]const u8 = null,
    turn_id: u64 = 0,
};

pub const OutputView = enum { model, data };

pub const DispatchContext = struct {
    output_view: OutputView = .model,
    allocator: Allocator,
    permission_mode: permission_gate.PermissionMode = .ask,
    permission_decider: ?PermissionDecider = null,
    execution_authority: ?command_admission.ToolExecutionAuthority = null,
    sandbox_policy: ?*const sandbox_policy.Policy = null,
    remote_setup: RemoteSetupContext = .{},
    workspace_root: []const u8 = "",
    access_scope: ?workspace_access.AccessScope = null,
    ignored_list_entries: []const []const u8 = &default_ignored_list_entries,
    max_list_entries: usize = default_max_list_entries,
    max_read_file_bytes: usize = default_max_read_file_bytes,
    max_read_file_lines: usize = default_max_read_file_lines,
    max_read_file_line_len: usize = default_max_read_file_line_len,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    max_command_output_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    skills_dir: []const u8 = "",
    skill_locations: ?*const skill_contract.Locations = null,
    context_limits: context_limits.Values = .{},
    read_tracker: ?*read_tracker_mod.ReadTracker = null,
    change_tracker: ?*change_tracker.ChangeTracker = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    tool_yield_flag: ?*const std.atomic.Value(bool) = null,
    output_chunk_lifecycle_id: ?core_types.ToolLifecycleId = null,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    command_artifact_dir: ?[]const u8 = null,
    managed_executions: ?*managed_execution.Runtime = null,
    monitors: ?*monitor.Registry = null,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    terminal_client: ?*terminal_client_runtime.Runtime = null,
    terminal_owner_session_id: ?[]const u8 = null,
    program_identity: child_env.Identity = .{},
    terminal_transport_role: terminal_contracts.TransportRole = .interactive,
    lifecycle_allocator: Allocator = std.heap.c_allocator,
    scratch_allocator: Allocator = std.heap.c_allocator,
    command_timeout_ms: ?usize = null,
    captured_command_host: command_environment.Host = .native,
    run_command_backend: ?RunCommandBackend = null,
    subagent_provider: ?subagent_tool_provider.Provider = null,
    vision_provider: ?VisionProvider = null,
    host_tool_provider: ?HostToolProvider = null,
    ask_question_ctx: ?*anyopaque = null,
    questions_go_to_parent: bool = false,
    observer: ?*observation.Observer = null,
    ask_question_batch: ?AskQuestionBatchFn = null,
    tool_capabilities: ToolCapabilities = .{},
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_search_backend: ?WebSearchBackend = null,
    tool_call_id: []const u8 = "",
    tool_call_name: []const u8 = "",
    tool_call_carried_by: ?[]const u8 = null,
    web_search_progress_ctx: ?*anyopaque = null,
    on_web_search_progress: ?WebSearchProgressFn = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?WebFetchProgressFn = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_access: tool_mcp_runtime.Access = .unrestricted,
    mcp_access_changed: ?tool_mcp_runtime.AccessChangedFn = null,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    mcp_call_options: tool_mcp_runtime.CallOptions = .{},
    mcp_execution_error_sink: ?*?anyerror = null,
    mcp_call_capability: ?mcp_call_capability.Capability = null,
    mcp_call_agent: ?mcp_call_capability.AgentCapability = null,
    mcp_call_row: ?mcp_call_capability.RowTarget = null,
    mcp_call_root_user_intent_context: []const u8 = "",
    toolbox_run: ?ToolboxRun = null,
    toolbox_mcp_servers: []const []const u8 = &.{},
    toolbox_behind: []const []const u8 = &.{},
    mcp_permission_rules: core_types.PermissionRuleSet = .{},
    context_notice_ctx: ?*anyopaque = null,
    on_context_notice: ?ContextNoticeSinkFn = null,
    inner_usage_sink: ?*?core_types.ToolUsage = null,
    web_search_completion_sink: ?*?core_types.WebSearchCompletion = null,
    web_fetch_completion_sink: ?*?core_types.WebFetchCompletion = null,
    tool_result_memory_sink: ?*?core_types.ToolResultMemory = null,
    model_content_kind_sink: ?*ModelContentKind = null,
    command_result_json_sink: ?*?[]const u8 = null,
    result_commit_sink: ?*?result_commit.Token = null,
    display_output_sink: ?*?[]u8 = null,
};

pub const AskQuestionBatchFn = *const fn (
    ?*anyopaque,
    Allocator,
    []const core_types.QuestionBatchEntry,
) anyerror!?[][]u8;

pub const PermissionDecider = *const fn (*const Tool, ToolInput, DispatchContext) permission_gate.Decision;

pub const DecodeFn = *const fn (DispatchContext, []const u8) DispatchError!DecodeResult;

pub const ValidateFn = *const fn (DispatchContext, ToolInput) DispatchError!?[]u8;

pub const CallFn = *const fn (DispatchContext, ToolInput) DispatchError!ToolResult;

pub const RunCommandCompatibility = struct {
    matches: *const fn ([]const u8) bool,
    execute: *const fn (DispatchContext, []const u8) DispatchError!ToolResult,
};

pub const TakeFileMutationInputFn = *const fn (
    ToolInput,
    Allocator,
) file_mutation_contract.FileMutationInput;

pub const ReadsOnlyFn = *const fn (ToolInput) bool;

pub const IrreversibleFn = *const fn (ToolInput) bool;

pub const ProviderAdvertisementError = std.mem.Allocator.Error || std.Io.Writer.Error || error{
    InvalidWebSearchBackend,
    ConflictingDomainFilters,
    InvalidGatewayAdvertisement,
};

pub const WriteProviderAdvertisementFn = *const fn (
    std.mem.Allocator,
    *std.Io.Writer,
) ProviderAdvertisementError!void;

pub const LabelArgKind = enum {
    none,
    name,
    path,
    pattern,
    url,
    command,
    description,
    source,
    resource,
    action,
    query,
    server,
    selector,
    session_id,
    open,
    run,
    search,
};

pub const PermissionTargetKind = core_permissions.PermissionTargetKind;

pub const ExecutorKind = enum {
    glob_files,
    grep_files,
    read_file,
    read_tool_result,
    write_file,
    edit_file,
    web_fetch,
    web_search,
    run_command,
    terminal,
    install_skill,
    subagent,
    ask_user_question,
    vision,
    host,
    toolbox,
    mcp_tool,
};

pub const ApprovalPolicy = enum {
    standard,
    ask_only,
    auto_deny_on_ask,
};

pub const RuntimeProviderKind = enum {
    none,
    run_command,
    subagent,
    vision,
};

pub const CapturedCommandFn = *const fn (ToolInput) bool;
pub const InferActionFn = *const fn (std.json.ObjectMap) ?[]const u8;
pub const ProcessLocalFn = *const fn (ToolInput) bool;

pub const ToolboxDescription = union(enum) {
    definition: Definition,
    unavailable: Unavailable,

    pub const Unavailable = struct {
        model: []const u8,
        display: ?[]const u8 = null,
    };

    pub const Definition = struct {
        json: []const u8,
        notice: ?[]const u8 = null,
    };
};

pub fn mcpViewChanged(ctx: DispatchContext) bool {
    const changed = ctx.mcp_access_changed orelse return false;
    const runtime_context = ctx.mcp_ctx orelse return false;
    return changed(runtime_context, ctx.mcp_access);
}

pub const ToolboxRun = struct {
    context: *anyopaque,
    explain_texts_fn: *const fn (context: *anyopaque, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay,
    describe_fn: *const fn (context: *anyopaque, arena: Allocator, tool: []const u8) anyerror!?ToolboxDescription,
    search_fn: *const fn (context: *anyopaque, arena: Allocator, query: *const lexical_relevance.PreparedQuery) anyerror![]const ToolboxMatch,

    pub fn describe(self: ToolboxRun, arena: Allocator, tool: []const u8) anyerror!?ToolboxDescription {
        return self.describe_fn(self.context, arena, tool);
    }

    pub fn explainTexts(self: ToolboxRun, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay {
        return self.explain_texts_fn(self.context, arena, tool);
    }

    pub fn searchBuiltins(self: ToolboxRun, arena: Allocator, query: *const lexical_relevance.PreparedQuery) anyerror![]const ToolboxMatch {
        return self.search_fn(self.context, arena, query);
    }
};

pub const ToolboxMatch = struct {
    name: []const u8,
    description: []const u8,
};

pub const CallPresentation = struct {
    activity_kind: core_types.ToolActivityKind,
    action_label: []const u8,
    completed_action_label: []const u8,
    label_arg_kind: LabelArgKind,
    label_arg_default: []const u8,
};

pub const PresentationFn = *const fn (std.json.ObjectMap) ?CallPresentation;

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    model_schema: model_tool_schema.FunctionSchema,
    model_visible: bool = true,
    internal: bool = false,
    write_provider_advertisement_fn: ?WriteProviderAdvertisementFn = null,
    provider_executed: bool = false,
    host_concurrent: bool = false,
    host_idempotent: bool = false,
    executor_kind: ExecutorKind = .read_file,
    activity_kind: core_types.ToolActivityKind = .read,
    requires_approval: bool = false,
    approval_policy: ApprovalPolicy = .standard,
    action_label: []const u8 = "Working",
    completed_action_label: []const u8 = "Completed",
    label_arg_kind: LabelArgKind = .none,
    label_arg_default: []const u8 = "",
    presentation_fn: ?PresentationFn = null,
    permission_target_kind: PermissionTargetKind = .none,
    decode: DecodeFn,
    validate: ?ValidateFn = null,
    call: CallFn,
    runtime_provider: RuntimeProviderKind = .none,
    captured_command_host: command_environment.Host = .native,
    captured_command_action: ?[]const u8 = null,
    captured_command_fn: ?CapturedCommandFn = null,
    infer_action_fn: ?InferActionFn = null,
    process_local_fn: ?ProcessLocalFn = null,
    cancel_if_requested_after_call: bool = false,
    run_command_compatibility: ?RunCommandCompatibility = null,
    take_file_mutation_input_fn: ?TakeFileMutationInputFn = null,
    reads_only_fn: ReadsOnlyFn,
    irreversible_fn: IrreversibleFn,
};

pub const Registry = mod_registry.ToolRegistry(Tool);

fn registeredShellToolName(registry: Registry) ?[]const u8 {
    for (registry.tools) |tool| {
        if (!tool.model_visible) continue;
        if (tool.executor_kind == .terminal or tool.executor_kind == .run_command) {
            return tool.name;
        }
    }
    return null;
}

pub fn recordFailureDisplayOutput(ctx: DispatchContext, text: ?[]u8) void {
    const plain = text orelse return;
    if (ctx.display_output_sink) |sink| {
        if (sink.*) |old| ctx.allocator.free(old);
        sink.* = plain;
    } else {
        ctx.allocator.free(plain);
    }
}

pub fn failureWithScalar(
    ctx: DispatchContext,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!ToolResult {
    const pair = try model_context_encoding.formatModelAndDisplay(ctx.allocator, fmt, args);
    recordFailureDisplayOutput(ctx, pair.display);
    return .{ .failure = pair.model };
}

pub fn unsupportedToolOutputTexts(
    alloc: Allocator,
    registry: Registry,
    name: []const u8,
) Allocator.Error!model_context_encoding.ModelAndDisplay {
    const shell_name = if (std.mem.eql(u8, name, "bash") and registry.lookup("bash") == null)
        registeredShellToolName(registry)
    else
        null;
    if (shell_name) |hint| {
        return model_context_encoding.formatModelAndDisplay(
            alloc,
            "Unsupported tool: bash. Use {f} instead.",
            .{model_context_encoding.scalar(hint)},
        );
    }
    return model_context_encoding.formatModelAndDisplay(
        alloc,
        "Unsupported tool: {f}",
        .{model_context_encoding.scalar(name)},
    );
}

pub const ProgressLabelKind = enum {
    none,
    started,
    completed,
};

pub fn classifyProgressLabel(registry: Registry, text: []const u8) ProgressLabelKind {
    for (registry.tools) |tool| {
        if (startsWithProgressLabel(text, tool.action_label)) return .started;
        if (startsWithProgressLabel(text, tool.completed_action_label)) return .completed;
    }
    return .none;
}

fn startsWithProgressLabel(text: []const u8, label: []const u8) bool {
    if (!std.mem.startsWith(u8, text, label)) return false;
    if (text.len == label.len) return true;
    return text[label.len] == ' ';
}

pub const RunCommandCompatibilityMatch = struct {
    tool: *const Tool,
    compatibility: RunCommandCompatibility,
};

pub const RunCommandCompatibilityMatchError = error{AmbiguousRunCommandCompatibility};

pub fn matchRunCommandCompatibility(
    registry: Registry,
    command: []const u8,
) RunCommandCompatibilityMatchError!?RunCommandCompatibilityMatch {
    var matched: ?RunCommandCompatibilityMatch = null;
    for (registry.tools) |*tool| {
        const compatibility = tool.run_command_compatibility orelse continue;
        if (!compatibility.matches(command)) continue;
        if (matched != null) return error.AmbiguousRunCommandCompatibility;
        matched = .{
            .tool = tool,
            .compatibility = compatibility,
        };
    }
    return matched;
}

pub fn dispatchRunCommandCompatibility(
    ctx: DispatchContext,
    registry: Registry,
    request: RunCommandRequest,
) (DispatchError || RunCommandCompatibilityMatchError)!?ToolResult {
    if (std.meta.activeTag(request.environment) != .legacy) return null;
    const matched = (try matchRunCommandCompatibility(
        registry,
        request.command,
    )) orelse return null;
    if (std.mem.findAny(u8, request.command, "|;&\n") != null) return null;
    return try matched.compatibility.execute(ctx, request.command);
}

pub fn toolActivityKind(registry: Registry, tool_name: []const u8) core_types.ToolActivityKind {
    return if (registry.lookup(tool_name)) |tool| tool.activity_kind else unregisteredActivityKind(tool_name);
}

pub fn cancelMakesCommandCancelled(registry: Registry, tool_name: []const u8) bool {
    const tool = registry.lookup(tool_name) orelse return unregisteredActivityKind(tool_name) == .command;
    return tool.activity_kind == .command and tool.executor_kind != .host;
}

fn unregisteredActivityKind(tool_name: []const u8) core_types.ToolActivityKind {
    return if (core_types.isMcpToolName(tool_name)) .mcp else .command;
}

pub fn staticPresentation(tool: Tool) CallPresentation {
    return .{
        .activity_kind = tool.activity_kind,
        .action_label = tool.action_label,
        .completed_action_label = tool.completed_action_label,
        .label_arg_kind = tool.label_arg_kind,
        .label_arg_default = tool.label_arg_default,
    };
}

pub fn presentationForArgs(tool: Tool, args: std.json.ObjectMap) CallPresentation {
    if (tool.presentation_fn) |resolve| {
        if (resolve(args)) |presentation| return presentation;
    }
    return staticPresentation(tool);
}

pub fn toolCallPresentation(
    registry: Registry,
    call: core_types.ToolCall,
) ?CallPresentation {
    const tool = registry.lookup(call.name) orelse return null;
    var scratch_state = std.heap.ArenaAllocator.init(presentation_scratch_allocator);
    defer scratch_state.deinit();
    const args = tool_args.parseToolArgsObject(
        scratch_state.allocator(),
        call.arguments_json,
    ) catch return staticPresentation(tool.*);
    return presentationForArgs(tool.*, args);
}

pub fn toolActivityKindForCall(
    registry: Registry,
    call: core_types.ToolCall,
) core_types.ToolActivityKind {
    const presentation = toolCallPresentation(registry, call) orelse
        return if (tool_presentation.isProviderSearchAlias(call.name)) .read else unregisteredActivityKind(call.name);
    return presentation.activity_kind;
}

pub fn toolLabelValue(tool: Tool, args: std.json.ObjectMap) ?[]const u8 {
    return labelValueForKind(tool.label_arg_kind, args);
}

pub fn presentationLabelValue(presentation: CallPresentation, args: std.json.ObjectMap) ?[]const u8 {
    return labelValueForKind(presentation.label_arg_kind, args);
}

fn labelValueForKind(kind: LabelArgKind, args: std.json.ObjectMap) ?[]const u8 {
    return switch (kind) {
        .none => null,
        .name => tool_args.optionalStringArg(args, "name"),
        .path => tool_args.optionalStringArg(args, "path"),
        .pattern => tool_args.optionalStringArg(args, "pattern"),
        .url => tool_args.optionalStringArg(args, "url"),
        .command => tool_args.optionalStringArg(args, "command"),
        .description => tool_args.optionalStringArg(args, "description"),
        .source => tool_args.optionalStringArg(args, "source"),
        .resource => tool_args.optionalStringArg(args, "resource"),
        .action => tool_args.optionalStringArg(args, "action"),
        .query => tool_args.optionalStringArg(args, "query"),
        .server => tool_args.optionalStringArg(args, "server"),
        .selector => tool_args.optionalStringArg(args, "selector"),
        .session_id => tool_args.optionalStringArg(args, "session_id"),
        .open => if (tool_args.optionalStringArg(args, "open")) |value| openLabel(value) else null,
        .run => tool_args.optionalStringArg(args, "run"),
        .search => tool_args.optionalStringArg(args, "search"),
    };
}

fn openLabel(value: []const u8) []const u8 {
    const is_location = std.mem.startsWith(u8, value, "skill:");
    if (!is_location and !std.Io.Dir.path.isAbsolute(value)) return value;
    var trimmed = std.mem.trimEnd(u8, value, "/");
    if (std.mem.endsWith(u8, trimmed, "/SKILL.md")) trimmed = trimmed[0 .. trimmed.len - "/SKILL.md".len];
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return value;
    const name = trimmed[slash + 1 ..];
    return if (name.len == 0) value else name;
}

pub const ValidationResult = union(enum) {
    not_registered,
    valid,
    failure: []u8,
};

const ValidatedToolCall = union(enum) {
    not_registered,
    failure: []u8,
    input: struct {
        tool: *const Tool,
        value: ToolInput,
    },
};

pub fn validateRegisteredToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!ValidationResult {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    return switch (validated) {
        .not_registered => .not_registered,
        .failure => |reason| .{ .failure = reason },
        .input => |input| blk: {
            input.value.deinit(ctx.allocator);
            break :blk .valid;
        },
    };
}

fn decodeAndValidateRegisteredToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!ValidatedToolCall {
    const tool = registry.lookup(call.name) orelse return .not_registered;
    return decodeAndValidateToolCall(ctx, tool, call.arguments_json);
}

fn decodeAndValidateToolCall(
    ctx: DispatchContext,
    tool: *const Tool,
    arguments_json: []const u8,
) DispatchError!ValidatedToolCall {
    const decoded = try tool.decode(ctx, arguments_json);
    return switch (decoded) {
        .failure => |reason| .{ .failure = reason },
        .input => |input| blk: {
            errdefer input.deinit(ctx.allocator);
            if (tool.validate) |validate| {
                if (try validate(ctx, input)) |reason| {
                    input.deinit(ctx.allocator);
                    break :blk .{ .failure = reason };
                }
            }
            break :blk .{ .input = .{ .tool = tool, .value = input } };
        },
    };
}

pub const AdmittedToolCall = struct {
    tool: *const Tool,
    input: ToolInput,
    context: DispatchContext,
    permission_decision: permission_gate.Decision,

    pub fn deinit(self: AdmittedToolCall) void {
        var permission_decision = self.permission_decision;
        permission_decision.deinit(self.context.allocator);
        self.input.deinit(self.context.allocator);
    }
};

pub const AdmissionResult = union(enum) {
    not_registered,
    failure: []u8,
    admitted: AdmittedToolCall,
};

pub fn admitToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!AdmissionResult {
    var call_ctx = ctx;
    const validated = try decodeAndValidateRegisteredToolCall(call_ctx, registry, call);
    switch (validated) {
        .not_registered => return .not_registered,
        .failure => |reason| return .{ .failure = reason },
        .input => |input| {
            var input_transferred = false;
            defer if (!input_transferred) input.value.deinit(call_ctx.allocator);

            if (try localToolAvailabilityFailure(call_ctx, input.tool, input.value)) |reason| {
                return .{ .failure = reason };
            }

            var decision = permission_gate.decideOrdinary(input.tool, input.value, call_ctx);
            var decision_transferred = false;
            defer if (!decision_transferred) decision.deinit(call_ctx.allocator);

            switch (decision.action) {
                .allow => {},
                .deny => {
                    traceDeniedWebSearch(.{}, call, decision.denial_reason orelse .policy_denied);
                    return .{ .failure = try deniedToolResultBody(call_ctx.allocator, input.tool.name, decision) };
                },
                .ask => {
                    traceDeniedWebSearch(.{}, call, .permission_required);
                    return .{ .failure = try tool_result_errors.toolPermissionDeniedJson(call_ctx.allocator, input.tool.name, .permission_required) };
                },
            }

            const captured_command = input.tool.executor_kind == .run_command or
                if (input.tool.captured_command_fn) |classify|
                    classify(input.value)
                else
                    false;
            if (captured_command) {
                const authority = decision.execution_authority orelse {
                    return .{ .failure = try call_ctx.allocator.dupe(u8, "captured command permission allowed without execution authority") };
                };
                call_ctx.execution_authority = switch (authority) {
                    .run_command => |command_authority| .{ .run_command = command_authority },
                    else => {
                        return .{ .failure = try call_ctx.allocator.dupe(u8, "captured command permission returned invalid execution authority") };
                    },
                };
            } else {
                if (decision.execution_authority != null) {
                    return .{ .failure = try call_ctx.allocator.dupe(u8, "non-command permission returned command execution authority") };
                }
                call_ctx.execution_authority = .ordinary;
            }

            if (core_permissions.isFilesystemMutationTool(input.tool.name)) {
                var execution_decision = permission_gate.decideOrdinary(input.tool, input.value, call_ctx);
                defer execution_decision.deinit(call_ctx.allocator);
                switch (execution_decision.action) {
                    .allow => {},
                    .deny => {
                        return .{ .failure = try deniedToolResultBody(call_ctx.allocator, input.tool.name, execution_decision) };
                    },
                    .ask => {
                        return .{ .failure = try tool_result_errors.toolPermissionDeniedJson(call_ctx.allocator, input.tool.name, .permission_required) };
                    },
                }
            }

            const admitted = AdmissionResult{ .admitted = .{
                .tool = input.tool,
                .input = input.value,
                .context = call_ctx,
                .permission_decision = decision,
            } };
            input_transferred = true;
            decision_transferred = true;
            return admitted;
        },
    }
}

pub const DispatchResult = struct {
    model_content_kind: ModelContentKind = .ordinary,
    status: Status,
    body: []u8,
    images: []core_types.ToolImage = &.{},
    status_detail: ?[]u8 = null,
    inner_usage: ?core_types.ToolUsage = null,
    web_search_completion: ?core_types.WebSearchCompletion = null,
    web_fetch_completion: ?core_types.WebFetchCompletion = null,
    tool_result_memory: ?core_types.ToolResultMemory = null,
    command_result_json: ?[]const u8 = null,
    display_output: ?[]u8 = null,

    pub const Status = enum {
        success,
        failure,
    };

    pub fn deinit(self: DispatchResult, alloc: Allocator) void {
        alloc.free(self.body);
        core_types.freeToolImages(alloc, self.images);
        if (self.status_detail) |detail| alloc.free(detail);
        if (self.command_result_json) |json| alloc.free(@constCast(json));
        if (self.display_output) |plain| alloc.free(plain);
        if (self.tool_result_memory) |memory| {
            if (memory.command_output_replay) |replay| switch (replay) {
                .available => |descriptor| alloc.free(@constCast(descriptor.handle)),
                .unavailable => {},
            };
        }
    }
};

pub const AuthorizedDispatchResult = struct {
    status: DispatchResult.Status,
    body: []u8,
    images: []core_types.ToolImage = &.{},
    display_output: ?[]u8 = null,

    pub fn deinit(self: AuthorizedDispatchResult, alloc: Allocator) void {
        alloc.free(self.body);
        core_types.freeToolImages(alloc, self.images);
        if (self.display_output) |plain| alloc.free(plain);
    }
};

pub fn dispatchToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!DispatchResult {
    var captured_usage: ?core_types.ToolUsage = null;
    var captured_web_search_completion: ?core_types.WebSearchCompletion = null;
    var captured_web_fetch_completion: ?core_types.WebFetchCompletion = null;
    var captured_tool_result_memory: ?core_types.ToolResultMemory = null;
    var captured_model_content_kind: ModelContentKind = .ordinary;
    var captured_command_result_json: ?[]const u8 = null;
    var captured_display_output: ?[]u8 = null;
    var call_ctx = ctx;
    if (call_ctx.inner_usage_sink == null) call_ctx.inner_usage_sink = &captured_usage;
    if (call_ctx.web_search_completion_sink == null) call_ctx.web_search_completion_sink = &captured_web_search_completion;
    if (call_ctx.web_fetch_completion_sink == null) call_ctx.web_fetch_completion_sink = &captured_web_fetch_completion;
    if (call_ctx.tool_result_memory_sink == null) call_ctx.tool_result_memory_sink = &captured_tool_result_memory;
    if (call_ctx.model_content_kind_sink == null) call_ctx.model_content_kind_sink = &captured_model_content_kind;
    call_ctx.model_content_kind_sink.?.* = .ordinary;
    if (call_ctx.command_result_json_sink == null) call_ctx.command_result_json_sink = &captured_command_result_json;
    const own_display_sink = call_ctx.display_output_sink == null;
    if (own_display_sink) call_ctx.display_output_sink = &captured_display_output;
    errdefer if (own_display_sink) if (captured_display_output) |plain| ctx.allocator.free(plain);

    const admission = try admitToolCall(call_ctx, registry, call);
    switch (admission) {
        .not_registered => {
            const texts = try model_context_encoding.formatModelAndDisplay(call_ctx.allocator, "unknown tool: {f}", .{model_context_encoding.scalar(call.name)});
            if (!own_display_sink) recordFailureDisplayOutput(call_ctx, texts.display);
            var out = failure(texts.model);
            out.display_output = if (own_display_sink) texts.display else null;
            return out;
        },
        .failure => |reason| {
            var out = failure(reason);
            out.display_output = if (own_display_sink) captured_display_output else null;
            return out;
        },
        .admitted => |admitted| {
            defer admitted.deinit();

            const result = try admitted.tool.call(admitted.context, admitted.input);
            const inner_usage = if (admitted.context.inner_usage_sink) |slot| slot.* else captured_usage;
            const web_search_completion = if (admitted.context.web_search_completion_sink) |slot| slot.* else captured_web_search_completion;
            const web_fetch_completion = if (admitted.context.web_fetch_completion_sink) |slot| slot.* else captured_web_fetch_completion;
            const tool_result_memory = if (admitted.context.tool_result_memory_sink) |slot| slot.* else captured_tool_result_memory;
            const command_result_json = if (admitted.context.command_result_json_sink) |slot| slot.* else captured_command_result_json;
            const display_output = if (own_display_sink) captured_display_output else null;
            const output = result.intoAuthorized();
            return .{
                .status = output.status,
                .model_content_kind = if (output.status == .success)
                    if (admitted.context.model_content_kind_sink) |kind| kind.* else .ordinary
                else
                    .ordinary,
                .body = output.body,
                .images = output.images,
                .inner_usage = inner_usage,
                .web_search_completion = web_search_completion,
                .web_fetch_completion = web_fetch_completion,
                .tool_result_memory = tool_result_memory,
                .command_result_json = command_result_json,
                .display_output = display_output,
            };
        },
    }
}

pub fn dispatchAuthorizedToolCall(
    ctx: DispatchContext,
    registry: Registry,
    call: message.ToolCall,
) DispatchError!AuthorizedDispatchResult {
    var captured_display_output: ?[]u8 = null;
    var call_ctx = ctx;
    const own_display_sink = call_ctx.display_output_sink == null;
    if (own_display_sink) call_ctx.display_output_sink = &captured_display_output;
    errdefer if (own_display_sink) if (captured_display_output) |plain| ctx.allocator.free(plain);

    const validated = try decodeAndValidateRegisteredToolCall(call_ctx, registry, call);
    switch (validated) {
        .not_registered => {
            const texts = try model_context_encoding.formatModelAndDisplay(call_ctx.allocator, "unknown tool: {f}", .{model_context_encoding.scalar(call.name)});
            if (!own_display_sink) recordFailureDisplayOutput(call_ctx, texts.display);
            return .{
                .status = .failure,
                .body = texts.model,
                .display_output = if (own_display_sink) texts.display else null,
            };
        },
        .failure => |reason| return .{
            .status = .failure,
            .body = reason,
            .display_output = if (own_display_sink) captured_display_output else null,
        },
        .input => |input| {
            defer input.value.deinit(call_ctx.allocator);

            const result = try input.tool.call(call_ctx, input.value);
            if (input.tool.cancel_if_requested_after_call and
                call_ctx.cancel_flag != null and
                call_ctx.cancel_flag.?.load(.seq_cst))
            {
                result.deinit(call_ctx.allocator);
                return error.Cancelled;
            }
            var authorized = result.intoAuthorized();
            authorized.display_output = if (own_display_sink) captured_display_output else null;
            return authorized;
        },
    }
}

pub fn reportInnerUsage(ctx: DispatchContext, usage: core_types.ToolUsage) void {
    const sink = ctx.inner_usage_sink orelse return;
    sink.* = usage;
}

pub fn reportWebSearchCompletion(ctx: DispatchContext, completion: core_types.WebSearchCompletion) void {
    const sink = ctx.web_search_completion_sink orelse return;
    sink.* = completion;
}

pub fn reportWebFetchCompletion(ctx: DispatchContext, completion: core_types.WebFetchCompletion) void {
    const sink = ctx.web_fetch_completion_sink orelse return;
    sink.* = completion;
}

pub fn reportToolResultMemory(ctx: DispatchContext, memory: core_types.ToolResultMemory) void {
    const sink = ctx.tool_result_memory_sink orelse return;
    sink.* = memory;
}

pub fn reportCommandResultJson(ctx: DispatchContext, json: []const u8) void {
    const sink = ctx.command_result_json_sink orelse return;
    sink.* = json;
}

pub fn reportResultCommit(ctx: DispatchContext, token: result_commit.Token) void {
    const sink = ctx.result_commit_sink orelse return;
    sink.* = token;
}

pub fn reportContextNotice(ctx: DispatchContext, notice: []const u8) error{OutOfMemory}!void {
    const sink = ctx.on_context_notice orelse return;
    try sink(ctx.context_notice_ctx, notice);
}

pub fn localToolAvailabilityFailure(
    ctx: DispatchContext,
    tool: *const Tool,
    input: ToolInput,
) DispatchError!?[]u8 {
    return switch (tool.executor_kind) {
        .web_search => if (ctx.tool_capabilities.web_search_runtime_ready)
            null
        else
            try ctx.allocator.dupe(u8, web_search_unavailable_message),
        .terminal => if (tool.captured_command_fn != null and tool.captured_command_fn.?(input))
            null
        else if (tool.process_local_fn != null and
            tool.process_local_fn.?(input) and
            ctx.managed_executions != null)
            null
        else if (!ctx.tool_capabilities.terminalAvailable())
            try ctx.allocator.dupe(u8, terminal_unavailable_message)
        else if (ctx.session_child_capability != null)
            null
        else
            try tool_result_errors.toolExecutionFailureJson(ctx.allocator, .{
                .tool_name = tool.name,
                .message = terminal_saved_session_required_message,
                .suggestion = terminal_saved_session_required_suggestion,
            }),
        else => null,
    };
}

pub fn localToolAvailabilityFailureForCall(
    ctx: DispatchContext,
    registry: Registry,
    call: message.ToolCall,
) DispatchError!?[]u8 {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    return switch (validated) {
        .not_registered, .failure => null,
        .input => |input| blk: {
            defer input.value.deinit(ctx.allocator);
            break :blk try localToolAvailabilityFailure(ctx, input.tool, input.value);
        },
    };
}

fn failure(body: []u8) DispatchResult {
    return .{ .status = .failure, .body = body };
}

fn deniedToolResultBody(alloc: Allocator, tool_name: []const u8, decision: permission_gate.Decision) ![]u8 {
    if (decision.structured_model_output) return alloc.dupe(u8, decision.reason);
    return tool_result_errors.toolPermissionDeniedJson(alloc, tool_name, decision.denial_reason orelse .policy_denied);
}

pub fn traceDeniedWebSearch(ctx: debug_trace.TraceContext, call: message.ToolCall, reason: core_types.ToolPermissionDenialReason) void {
    if (!debug_trace.isScopeEnabled("permission")) return;
    if (!core_permissions.isWebSearchToolName(call.name)) return;

    var arena_state = std.heap.ArenaAllocator.init(presentation_scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, arena, call.arguments_json, .{}) catch {
        debug_trace.eventf("permission", "web_search_denied", ctx, "call_id={s} tool_name={s} query=<invalid-json> reason={s}", .{ call.id, call.name, @tagName(reason) });
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const query_value = parsed.value.object.get("query") orelse return;
    if (query_value != .string) return;

    const masked = text_utils.maskSecrets(arena, query_value.string) catch "<redaction-error>";
    var preview_buf: [160]u8 = undefined;
    const query_preview = debug_trace.terminalPreview(&preview_buf, masked);
    debug_trace.eventf("permission", "web_search_denied", ctx, "call_id={s} tool_name={s} query={s} query_bytes={d} reason={s}", .{ call.id, call.name, query_preview, query_value.string.len, @tagName(reason) });
}
