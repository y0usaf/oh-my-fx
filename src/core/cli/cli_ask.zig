const std = @import("std");
const toolbox = @import("../tooling/toolbox.zig");
const std_builtin = @import("builtin");
const command_admission = @import("../permissions/command_admission.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const runtime_user_hooks = @import("../agent/runtime/user_hooks.zig");
const agent_stream_provider = @import("../agent/stream_provider.zig");
const startup_state = @import("../config/startup_state.zig");
const shared_theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const ui_render = @import("../../ui/render.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const skill_loading = @import("../skills/skill_loading.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const command_auth = @import("../auth/command_auth.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const context_contract = @import("../workspace/context_contract.zig");
const workspace_diagnostics = @import("../workspace/diagnostics.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const provider_set = @import("../gateway/provider_set.zig");
const process_provider = @import("../execution/process_provider.zig");
const host = @import("../hosts/host.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const diff_mod = @import("../output/diff.zig");
const file_mutation = @import("../tooling/file_mutation.zig");
const gateway_error_format = @import("../shared/gateway_error_format.zig");
const http_pool = @import("../shared/http_pool.zig");
const gateway_client = @import("../../gateway/client.zig");
const image_attachments = @import("../images/image_attachments.zig");
const hooks = @import("../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const closer = @import("../agent/runtime/closer.zig");
const select_watch = @import("../shared/select_watch.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const session_title_generation = @import("../session/session_title_generation.zig");
const config_runtime = @import("../config/config_runtime.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const cli_config = @import("cli_config.zig");
const agent_run_flags = @import("agent_run_flags.zig");
const flag_placement = @import("flag_placement.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");
const output_contracts = @import("../output/output_contracts.zig");
const mcp_elicitation_interaction = @import("../mcp/elicitation_interaction.zig");
const mcp_elicitation = @import("../mcp/elicitation.zig");
const mcp_host = @import("../mcp_host/host.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permissions = @import("../permissions/permissions.zig");
const recovery_policy = @import("../recovery/recovery.zig");
const session_runtime = @import("../session/session.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const session_codec = @import("../session/session_codec.zig");
const session_store = @import("../session/session_store.zig");
const session_adapter = @import("../session/session_adapter.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const session_child_store = @import("../session/session_child_store.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const subagent_agent_adapter = @import("../subagent/agent_adapter.zig");
const subagent_authority = @import("../subagent/authority.zig");
const subagent_domain = @import("../subagent/domain.zig");
const subagent_execution = @import("../subagent/execution.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_reports = @import("../subagent/reports.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const subagent_model_contract = @import("../subagent/model_contract.zig");
const subagent_usage = @import("../subagent/usage_ledger.zig");
const text_utils = @import("../shared/text_utils.zig");
const shell_projection = @import("../../builtins/shell_projection.zig");
const tool_projection_mod = @import("../tooling/tool_projection.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_args = @import("../tooling/tool_args.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const mcp_call_capability = @import("../tooling/mcp_call_capability.zig");
const sandbox_policy = @import("../runner/runner.zig");
const host_target = @import("../hosts/target.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const web_fetch_runtime = @import("../tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("../tooling/web_search_runtime.zig");
const types = @import("../shared/types.zig");
const history_range = @import("../shared/history_range.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const ask_presentation = @import("../../ui/ask_presentation.zig");
const url_opener = @import("../hosts/url_opener.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const ImageAttachment = types.ImageAttachment;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const SessionRuntime = session_runtime.SessionRuntime;
const ToolCall = types.ToolCall;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const ToolPermissionDecision = types.ToolPermissionDecision;
const WorkerEvent = worker_runtime.WorkerEvent;
const WorkerRuntime = worker_runtime.WorkerRuntime;
const McpHasToolFn = tool_mcp_runtime.HasToolFn;

const ShellAction = enum {
    run,
    interact,
    stop,
};

const supports_headless_interrupt = switch (std_builtin.target.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

const HeadlessInterruptInstallError = error{HeadlessInterruptBusy};
const headless_interrupt_exit_code: u8 = 130;

const headless_interrupt = if (supports_headless_interrupt) struct {
    var coordinator_mutex: std.Io.Mutex = .init;
    var coordinator_active = false;
    var cancel_requested = std.atomic.Value(bool).init(false);
    var test_after_reset_before_install: if (std_builtin.is_test) ?*const fn () void else void =
        if (std_builtin.is_test) null else {};
    var test_after_restore: if (std_builtin.is_test) ?*const fn () void else void =
        if (std_builtin.is_test) null else {};

    fn handle(_: std.posix.SIG) callconv(.c) void {
        if (closer.closeTaken()) return;
        hooks_host.killLiveGroups();
        cancel_requested.store(true, .seq_cst);
        session_adapter.wakeCancelMarker();
    }

    const Scope = struct {
        old_sigint_action: std.posix.Sigaction = undefined,
        old_sigterm_action: std.posix.Sigaction = undefined,
        old_sighup_action: ?std.posix.Sigaction = null,
        installed: bool = false,

        fn install(enabled: bool) HeadlessInterruptInstallError!Scope {
            if (!enabled) return .{};
            coordinator_mutex.lockUncancelable(io_mod.getIo());
            defer coordinator_mutex.unlock(io_mod.getIo());
            if (coordinator_active) return error.HeadlessInterruptBusy;

            const cancel_action: std.posix.Sigaction = .{
                .handler = .{ .handler = handle },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            const finish: closer.Finish = hooks_host.exitBySignal;
            const close_action: std.posix.Sigaction = .{
                .handler = .{ .handler = if (closer.start(finish)) closer.handler else finish },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            var scope = Scope{};
            cancel_requested.store(false, .seq_cst);
            if (std_builtin.is_test) {
                if (test_after_reset_before_install) |hook| hook();
            }
            std.posix.sigaction(std.posix.SIG.INT, &cancel_action, &scope.old_sigint_action);
            std.posix.sigaction(std.posix.SIG.TERM, &close_action, &scope.old_sigterm_action);
            var hup: std.posix.Sigaction = undefined;
            std.posix.sigaction(std.posix.SIG.HUP, null, &hup);
            if (hup.handler.handler != std.posix.SIG.IGN) {
                var old_hup: std.posix.Sigaction = undefined;
                std.posix.sigaction(std.posix.SIG.HUP, &close_action, &old_hup);
                scope.old_sighup_action = old_hup;
            }
            coordinator_active = true;
            scope.installed = true;
            return scope;
        }

        fn restore(self: *Scope, redeliver: bool) void {
            if (!self.installed) return;
            closer.claimExit();
            coordinator_mutex.lockUncancelable(io_mod.getIo());
            defer coordinator_mutex.unlock(io_mod.getIo());
            std.debug.assert(coordinator_active);
            std.posix.sigaction(std.posix.SIG.INT, &self.old_sigint_action, null);
            std.posix.sigaction(std.posix.SIG.TERM, &self.old_sigterm_action, null);
            if (self.old_sighup_action) |old| std.posix.sigaction(std.posix.SIG.HUP, &old, null);
            if (std_builtin.is_test) {
                if (test_after_restore) |hook| hook();
            }
            if (redeliver and cancel_requested.load(.seq_cst)) {
                process_group.stopAll();
                _ = std.c.raise(std.posix.SIG.INT);
                if (std_builtin.is_test) process_group.resetStopForTest();
            }
            coordinator_active = false;
            self.installed = false;
        }

        fn deinit(self: *Scope) void {
            self.restore(false);
        }

        fn restoreAndRedeliver(self: *Scope) void {
            self.restore(true);
        }

        fn requested(self: *const Scope) bool {
            return self.installed and cancel_requested.load(.seq_cst);
        }
    };
} else struct {
    const Scope = struct {
        fn install(_: bool) HeadlessInterruptInstallError!Scope {
            return .{};
        }

        fn deinit(_: *Scope) void {}

        fn restoreAndRedeliver(_: *Scope) void {}

        fn requested(_: *const Scope) bool {
            return false;
        }
    };
};

pub const Config = struct {
    auth_mode: credentials.AuthMode = .local,
    command_usage: []const u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_models_path: []const u8,
    gateway_provider: gateway_provider.Provider,
    provider_set: provider_set.Set,
    process_provider: process_provider.Provider = process_provider.unavailable_provider,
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
    mode_registry: mode_registry.Registry,
    load_mcp_host: ?mcp_host.LoadFn = null,
    context_limit_overrides: []const config_runtime.context_limits.Override = &.{},
    tool_placement_overrides: []const config_runtime.tool_placement.Override = &.{},
    additional_directories: []const []const u8 = &.{},
    saved_directories_suppressed: bool = false,
};

fn runAskChild(
    raw: ?*anyopaque,
    turn: *subagent_execution.TurnContext,
    message: subagent_domain.QueuedMessage,
    admission: subagent_domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) subagent_execution.ServiceError!subagent_execution.RunOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    var child_projection = shell_projection.buildModelToolProjection(
        ctx.alloc,
        ctx.cfg.mode_registry,
        ctx.deps.tool_set,
        ctx.mode_id,
        .{
            .permission_mode = admission.permission_mode,
            .permission_rules = admission.rules,
            .subagent_available = true,
            .behind_toolbox = ctx.toolbox_behind.slice(),
        },
        .{ .runner = ctx.sandbox_policy != null },
    ) catch return error.OutOfMemory;
    defer child_projection.deinit(ctx.alloc);
    const child_setup = blk: {
        ctx.credential_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.credential_mutex.unlock(io_mod.getIo());
        const captured = ChildSignIn.captureLocked(ctx.alloc, ctx) catch return error.OutOfMemory;
        break :blk .{ .sign_in = captured, .tool_context = ctx.toolContext() };
    };
    var sign_in = child_setup.sign_in;
    defer sign_in.deinit(ctx.alloc);
    var tool_context = child_setup.tool_context;
    sign_in.apply(&tool_context);
    return subagent_agent_adapter.run(.{
        .toolbox_behind = child_projection.toolbox_builtins,
        .host = ctx.subagent_host orelse return error.ProviderFailed,
        .tool_context = tool_context,
        .provider_set = ctx.cfg.provider_set,
        .system_prompt = ctx.cfg.prompt_policy.system_prompt,
        .model_prompt_overlay = ctx.cfg.prompt_policy.modelPromptOverlay(admission.model),
        .skill_catalog = .{ .skills = ctx.loaded_skills.skills, .diagnostics = ctx.loaded_skills.diagnostics },
        .advertised_tool_names = child_projection.advertised_names,
        .advertised_functions = child_projection.advertised_functions,
        .custom_tool_guidance = child_projection.custom_guidance,
        .context_registry = ctx.deps.context_registry,
        .context_enabled = ctx.context_enabled,
        .project_context = ctx.modelVisibleProjectContext(),
        .lifecycle_view = ctx.lifecycle_view,
        .workspace_capture = if (ctx.workspaceCaptureContext()) |context| .{ .home = context.home, .path = context.path } else null,
        .user_hooks = if (ctx.user_hooks) |*rt| rt else null,
        .hooks_trust_required = true,
    }, turn, message, admission, cancel);
}

const JsonNotice = struct {
    topic: []const u8,
    tone: []const u8,
    text: []u8,
};

const JsonNoticeLog = struct {
    const max_count = 100;
    const max_text_bytes = 2000;

    items: std.ArrayList(JsonNotice) = .empty,
    dropped: usize = 0,

    pub fn record(self: *JsonNoticeLog, alloc: Allocator, topic: []const u8, tone: []const u8, text: []const u8) void {
        if (self.items.items.len >= max_count) {
            self.dropped += 1;
            debug_trace.logf("ask", "dropped {s} notice from fx ask --json: the {d}-notice limit is full", .{ topic, max_count });
            return;
        }
        const kept = text_utils.utf8PrefixByBytes(text, max_text_bytes);
        if (kept.len < text.len) {
            debug_trace.logf("ask", "cut {s} notice for fx ask --json from {d} to {d} bytes", .{ topic, text.len, kept.len });
        }
        const owned = alloc.dupe(u8, kept) catch {
            self.dropped += 1;
            debug_trace.logf("ask", "dropped {s} notice from fx ask --json: its copy could not be made", .{topic});
            return;
        };
        self.items.append(alloc, .{ .topic = topic, .tone = tone, .text = owned }) catch {
            alloc.free(owned);
            self.dropped += 1;
            debug_trace.logf("ask", "dropped {s} notice from fx ask --json: its list could not grow", .{topic});
        };
    }

    pub fn deinit(self: *JsonNoticeLog, alloc: Allocator) void {
        freeJsonNoticeTexts(alloc, self.items.items);
        self.items.deinit(alloc);
    }
};

fn freeJsonNoticeTexts(alloc: Allocator, notices: []const JsonNotice) void {
    for (notices) |notice| alloc.free(notice.text);
}

fn dupeJsonNotices(alloc: Allocator, notices: []const JsonNotice) ![]JsonNotice {
    if (notices.len == 0) return @constCast(&.{});
    const out = try alloc.alloc(JsonNotice, notices.len);
    var copied: usize = 0;
    errdefer {
        freeJsonNoticeTexts(alloc, out[0..copied]);
        alloc.free(out);
    }
    for (notices, 0..) |notice, i| {
        out[i] = .{ .topic = notice.topic, .tone = notice.tone, .text = try alloc.dupe(u8, notice.text) };
        copied += 1;
    }
    return out;
}

pub const PromptRunResult = struct {
    exit_code: u8,
    assistant_output: []u8,
    has_model_output: bool = false,
    final_output: []u8 = &.{},
    final_source: []u8 = &.{},
    interrupted: bool = false,
    output_write_failed: bool = false,
    output_reader_gone: bool = false,
    output_terminal_hung_up: bool = false,
    mcp_terminal_hung_up: bool = false,
    model: []u8 = &.{},
    session_id: []u8 = &.{},
    tool_calls: []ToolCallRecord = &.{},
    step_count: usize = 0,
    resolved_provider: []u8 = &.{},
    served_model: []u8 = &.{},
    error_code: ?[]const u8 = null,
    auth_failure: ?auth_runtime.FailureSnapshot = null,
    recovery: ?types.RouteRecoveryStatus = null,
    usage: types.Usage = .{},
    subagents: []subagent_usage.Entry = &.{},
    notices: []JsonNotice = &.{},
    notices_dropped: usize = 0,

    fn isPartial(self: PromptRunResult) bool {
        return self.exit_code != 0 and self.has_model_output and self.final_output.len == 0;
    }

    pub fn deinit(self: PromptRunResult, alloc: Allocator) void {
        subagent_usage.freeEntries(alloc, self.subagents);
        alloc.free(self.assistant_output);
        if (self.final_output.len > 0) alloc.free(self.final_output);
        if (self.final_source.len > 0) alloc.free(self.final_source);
        if (self.model.len > 0) alloc.free(self.model);
        if (self.resolved_provider.len > 0) alloc.free(self.resolved_provider);
        if (self.served_model.len > 0) alloc.free(self.served_model);
        if (self.session_id.len > 0) alloc.free(self.session_id);
        freeJsonNoticeTexts(alloc, self.notices);
        if (self.notices.len > 0) alloc.free(self.notices);
        freeToolCallRecords(alloc, self.tool_calls);
    }
};

inline fn failPromptRunResult(err: anytype) @TypeOf(err)!PromptRunResult {
    return @errorCast(failPromptRunResultDynamic(err));
}

noinline fn failPromptRunResultDynamic(err: anyerror) anyerror!PromptRunResult {
    return err;
}

const ResumeTarget = session_store.ResumeTarget;

const AskOptions = struct {
    prompt: []u8,
    resume_target: ?ResumeTarget = null,
    agent: agent_run_flags.Overrides = .{},
    image_paths: std.ArrayList([]u8) = .empty,
    images: std.ArrayList(ImageAttachment) = .empty,
    system_prompt_override: ?[]u8 = null,
    json_output: bool = false,
    stream_events: bool = false,
    prompt_permissions: bool = false,
    timeout_ms: ?usize = null,
    quiet: bool = false,
    no_save: bool = false,
    no_color: bool = false,
    settings_overrides: std.ArrayList(config_runtime.SettingOverride) = .empty,

    fn deinit(self: *AskOptions, alloc: Allocator) void {
        self.settings_overrides.deinit(alloc);
        if (self.resume_target) |*target| freeAskResumeTarget(alloc, target);
        alloc.free(self.prompt);
        for (self.image_paths.items) |p| alloc.free(p);
        self.image_paths.deinit(alloc);
        for (self.images.items) |image| types.freeImageAttachment(alloc, image);
        self.images.deinit(alloc);
        if (self.system_prompt_override) |s| alloc.free(s);
        self.agent.deinit(alloc);
    }
};

const ToolCallRecord = struct {
    name: []u8,
    status: []u8,
    action: ?ShellAction = null,
    error_category: ?workspace_diagnostics.ToolCallOutcome = null,
    error_code: ?[]u8 = null,
    command_result_json: ?[]u8 = null,
    ask_question_text: ?[]u8 = null,
    web_search_completion: ?types.WebSearchCompletion = null,
    web_fetch_completion: ?types.WebFetchCompletion = null,
};

const PendingToolProgress = struct {
    call_id: []u8,
    tool_name: []u8,
    text: ?[]u8 = null,
    visible: bool = false,
    stream_started: bool = false,

    fn deinit(self: PendingToolProgress, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.tool_name);
        if (self.text) |text| alloc.free(text);
    }
};

fn postAskReport(
    raw: ?*anyopaque,
    _: *subagent_tool_host.Runtime,
    delivery: subagent_tool_host.Delivery,
) subagent_tool_host.PostReportError!void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    const alloc = std.heap.c_allocator;
    const text = switch (delivery) {
        .report => |report| try subagent_reports.message(alloc, report, ctx.turn_settings.max_tool_result_bytes),
        .message => |message| try subagent_reports.messageText(alloc, message.agent, message.child_id, message.text, ctx.turn_settings.max_tool_result_bytes, null, message.user_typed),
    };
    ctx.worker.postMail(alloc, .{
        .prompt = text,
        .images = &.{},
        .model = &.{},
        .api_key = &.{},
        .permission_mode = ctx.permission_mode,
        .history = &.{},
        .grants = &.{},
        .author = .child,
        .mail = if (delivery == .report) .report else .message,
    }) catch |err| {
        alloc.free(text);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.QueueFull => error.QueueFull,
            else => error.AgentGone,
        };
    };
}

fn freeToolCallRecord(alloc: Allocator, record: ToolCallRecord) void {
    alloc.free(record.name);
    alloc.free(record.status);
    if (record.error_code) |code| alloc.free(code);
    if (record.command_result_json) |json| alloc.free(json);
    if (record.ask_question_text) |text| alloc.free(text);
}

fn freeToolCallRecords(alloc: Allocator, records: []ToolCallRecord) void {
    for (records) |record| freeToolCallRecord(alloc, record);
    if (records.len > 0) alloc.free(records);
}

const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const PermissionApprovalPromptResult = enum {
    approve,
    deny,
    unavailable,
};
const NotifyAttentionFn = *const fn (?*anyopaque) void;
const PermissionApprovalPromptFn = *const fn (?*anyopaque, ?*anyopaque, WriteFn, []const u8, ?*anyopaque, NotifyAttentionFn) anyerror!PermissionApprovalPromptResult;
const IsTtyFn = *const fn (?*anyopaque) bool;
const StdinHungUpFn = *const fn (?*anyopaque) bool;
const ReadStdinLineFn = *const fn (?*anyopaque, Allocator) anyerror![]u8;
const LoadStartupStateFn = *const fn (Allocator, oauth_transport.Provider, host.SecretStore, []const u8, usize, ?model_provider.ProviderId, ?[]const u8, []const config_runtime.SettingOverride) anyerror!startup_state.StartupState;
const LoadStartupStateWithAuthModeFn = *const fn (Allocator, oauth_transport.Provider, host.SecretStore, []const u8, usize, credentials.AuthMode, ?model_provider.ProviderId, ?[]const u8, []const config_runtime.SettingOverride) anyerror!startup_state.StartupState;
const InitializeSessionStoresFn = *const fn (*AskContext) anyerror!void;
const LoadSkillsFn = *const fn (
    Allocator,
    []const u8,
    skill_contract.RootPolicy,
) skill_loading.LoadSkillsError!skill_loading.LoadedSkills;
const ProcessQueuedPromptFn = *const fn (*agent_runtime.Agent, *const agent_runtime.AgentRuntimeDeps, ?agent_runtime.SemanticPresentationSink, agent_runtime.LifecycleContext, agent_runtime.Config, worker_runtime.QueuedPrompt) anyerror!void;
const PersistYoloAcknowledgmentFn = *const fn (Allocator) config_runtime.CommitAttempt;

const RunDeps = struct {
    stdin_ctx: ?*anyopaque = null,
    stdout_ctx: ?*anyopaque = null,
    stderr_ctx: ?*anyopaque = null,
    permission_approval_prompt_ctx: ?*anyopaque = null,
    write_stdout: WriteFn = writeRealStdout,
    write_stderr: WriteFn = writeRealStderr,
    permission_approval_prompt: PermissionApprovalPromptFn = promptRealPermissionApproval,
    stdin_is_tty: IsTtyFn = realStdinIsTty,
    read_stdin_line: ReadStdinLineFn = readOwnedStdinLine,
    stdin_hung_up: StdinHungUpFn = realStdinHungUp,
    stdout_is_tty: IsTtyFn = realStdoutIsTty,
    stderr_is_tty: IsTtyFn = realStderrIsTty,
    load_startup_state: LoadStartupStateFn = loadStartupStateDefault,
    load_startup_state_with_auth_mode: LoadStartupStateWithAuthModeFn = startup_state.loadStartupStateForRunWithOverrides,
    initialize_session_stores: InitializeSessionStoresFn = initializeSessionStoresDefault,
    load_skills: LoadSkillsFn = skill_loading.loadSkills,
    context_registry: context_contract.Registry,
    tool_set: tool_set_contract.ToolSet,
    load_mcp_host: ?mcp_host.LoadFn = null,
    process_queued_prompt: ProcessQueuedPromptFn = processQueuedPromptDefault,
    persist_yolo_acknowledgment: PersistYoloAcknowledgmentFn = persistYoloAcknowledgmentDefault,
    install_headless_interrupt: bool = false,
    stdin_source: StdinSource = .real,
};

const OutputMode = enum {
    quiet,
    json,
    stream_events,
    raw,
    terminal,
    terminal_no_color,

    fn isTerminal(self: OutputMode) bool {
        return self == .terminal or self == .terminal_no_color;
    }

    fn capturesJson(self: OutputMode) bool {
        return self == .json or self == .stream_events;
    }

    fn streamsEvents(self: OutputMode) bool {
        return self == .stream_events;
    }
};

const RunOptions = struct {
    output_mode: OutputMode,
    prompt_permissions: bool = false,
    images: []const ImageAttachment = &.{},
    command_timeout_ms: ?usize = null,
    save_session: bool = true,
    resume_target: ?ResumeTarget = null,
    color_enabled: bool = true,
    provider_override: ?model_provider.ProviderId = null,
    model_override: ?[]const u8 = null,
    settings_overrides: []const config_runtime.SettingOverride = &.{},
    effort_override: ?types.ReasoningEffort = null,
    fast_override: ?bool = null,
    ultrafast_override: ?bool = null,
    provider_order_override: ?[]const []const u8 = null,
    provider_strict_override: ?bool = null,
    deps: RunDeps,
};

fn buildAskGatewayToolProjection(
    alloc: Allocator,
    registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    mode_id: []const u8,
    options: tool_projection_mod.Options,
    has_child_capability: bool,
    sandbox_on: bool,
) !tool_projection_mod.EffectiveToolProjection {
    return shell_projection.buildModelToolProjection(alloc, registry, tool_set, mode_id, options, .{
        .process_only = !has_child_capability,
        .runner = sandbox_on,
    });
}

const StdinSource = union(enum) {
    real,
    tty,
    bytes: []const u8,
    read_error,
};

const stdin_prompt_resource_byte_limit: usize = 8 * 1024 * 1024;

const ChildSignIn = struct {
    api_key: []u8,
    credential_source: ?types.CredentialSource,
    account_id: ?[]u8,
    gateway_team: ?[]u8,

    fn capture(alloc: Allocator, ctx: *AskContext) !ChildSignIn {
        ctx.credential_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.credential_mutex.unlock(io_mod.getIo());
        return captureLocked(alloc, ctx);
    }

    fn captureLocked(alloc: Allocator, ctx: *AskContext) !ChildSignIn {
        const api_key = try alloc.dupe(u8, ctx.api_key);
        errdefer secret.zeroAndFree(alloc, api_key);
        const account_id = if (ctx.account_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (account_id) |value| alloc.free(value);
        const gateway_team = if (ctx.gateway_team) |value| try alloc.dupe(u8, value) else null;
        return .{
            .api_key = api_key,
            .credential_source = ctx.credential_source,
            .account_id = account_id,
            .gateway_team = gateway_team,
        };
    }

    fn apply(self: ChildSignIn, tool_ctx: *tool_runtime.Context) void {
        tool_ctx.api_key = self.api_key;
        tool_ctx.credential_source = self.credential_source;
        tool_ctx.account_id = self.account_id;
        tool_ctx.gateway_team = self.gateway_team;
    }

    fn deinit(self: *ChildSignIn, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.api_key);
        if (self.account_id) |value| alloc.free(value);
        if (self.gateway_team) |value| alloc.free(value);
    }
};

const AskContext = struct {
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    workspace_root: []const u8,
    workspace_access: workspace_access.WorkspaceAccess = .{},
    mcp_call_agent_id: std.atomic.Value(u32) = .init(0),
    cli_prompt_mutex: std.Io.Mutex = .init,
    credential_mutex: std.Io.Mutex = .init,
    api_key: []const u8 = "",
    gateway_team: ?[]const u8 = null,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    refreshed_credential: ?credentials.Credential = null,
    provider: model_provider.ProviderId = .gateway,
    model_catalog_access: credentials.CatalogAccess = .{ .public_only = .no_credential },
    model: []const u8 = "",
    turn_settings: worker_runtime.AgentTurnSettings = .{},
    agent_step_limit: usize = 0,
    context_limits: config_runtime.context_limits.Values = .{},
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    persisted_ultrafast_mode: bool = false,
    resolved_provider: ?[]u8 = null,
    served_model: ?[]u8 = null,
    permission_mode: PermissionMode = .ask,
    permission_rules: types.PermissionRuleSet = .{},
    mode_id: []const u8,
    auto_classifier: permission_auto_classifier.Classifier =
        permission_auto_classifier.Classifier.disabled(),
    worker: WorkerRuntime = .{},
    use_process_interrupt_flag: bool = false,
    terminal_client: terminal_client_runtime.Runtime = .{},
    managed_executions: managed_execution.Runtime,
    ephemeral_command_replay: command_replay_store.EphemeralStore,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    loaded_skills: skill_loading.LoadedSkills = .{},
    v2_store: ?session_adapter.Store = null,
    v2: ?*session_adapter.Session = null,
    v2_children: ?*subagent_child_state.V2Children = null,
    v2_preferences: ?session_codec.DurableSessionPreferences = null,
    session_write_mutex: std.Io.Mutex = .init,
    workspace_capture: bool = false,
    sandbox_policy: ?*sandbox_policy.Policy = null,
    turn_capture: turn_capture.TurnCapture = .{},
    requested_resume: ?ResumeTarget = null,
    seed_provider: model_provider.ProviderId = .gateway,
    seed_model: []const u8 = "",
    command_timeout_ms: ?usize = null,
    session: SessionRuntime,
    skills_dir: []u8 = &.{},
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    context_enabled: bool = true,
    mcp_host: ?*mcp_host.Host = null,
    mcp_elicitation_capabilities: @import("../mcp/elicitation.zig").Capabilities = .{},
    failed: bool = false,
    output_write_failed: bool = false,
    output_reader_gone: bool = false,
    output_terminal_hung_up: bool = false,
    mcp_terminal_hung_up: std.atomic.Value(bool) = .init(false),
    typed_error_code: ?[]const u8 = null,
    auth_failure: ?auth_runtime.FailureSnapshot = null,
    output_mode: OutputMode = .raw,
    prompt_permissions: bool = false,
    presenter: ?*ask_presentation.Runtime = null,
    pending_tool_progress: std.ArrayList(PendingToolProgress) = .empty,
    deferred_tool_progress: std.ArrayList([]u8) = .empty,
    pending_tool_progress_mutex: std.Io.Mutex = .init,
    raw_boundary_pending: bool = false,
    response_output_start: usize = 0,
    response_has_model_output_start: bool = false,
    response_restart_pending: bool = false,
    raw_trailing_newlines: u8 = 0,
    raw_has_output: bool = false,
    has_model_output: bool = false,
    command_output_line_open: bool = false,
    assistant_output: std.ArrayList(u8) = .empty,
    final_output: std.ArrayList(u8) = .empty,
    final_source: std.ArrayList(u8) = .empty,
    notice_log: JsonNoticeLog = .{},
    tool_call_records: std.ArrayList(ToolCallRecord) = .empty,
    tool_call_records_mutex: std.Io.Mutex = .init,
    stream_events_mutex: std.Io.Mutex = .init,
    web_search_progress_mutex: std.Io.Mutex = .init,
    step_count: usize = 0,
    usage_total: types.Usage = .{},
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime,
    capability_resolver: gateway_provider.CapabilityResolver = .{},
    lifecycle_runtime: hooks.Runtime,
    lifecycle_view: hooks.RuntimeView,
    user_hooks: ?hooks_host.Runtime = null,
    active_turn_id: u64 = 0,
    user_turn_id: u64 = 0,
    image_snapshot_temp_dir: ?[]u8 = null,
    prompt_snapshot_committed: bool = false,
    last_recovery_status: ?types.RouteRecoveryStatus = null,
    last_recovery_notice_kind: ?types.RouteRecoveryStatus.Kind = null,
    last_recovery_notice_attempt: usize = 0,
    retry_budget_exhausted: bool = false,

    fn init(alloc: Allocator, cfg: Config, deps: RunDeps, workspace_root: []const u8) AskContext {
        const lifecycle_runtime = hooks.Runtime.init(alloc);
        return .{
            .alloc = alloc,
            .cfg = cfg,
            .deps = deps,
            .workspace_root = workspace_root,
            .model = cfg.default_model,
            .seed_model = cfg.default_model,
            .mode_id = cfg.mode_registry.default_mode_id,
            .session = session_runtime.SessionRuntime.init(cfg.max_history_turns),
            .web_search_runtime = web_search_runtime.Runtime.init(.{
                .provider = cfg.provider_set.gateway.fx_search.?,
            }),
            .terminal_client = terminal_client_runtime.Runtime.init(
                cfg.process_provider,
            ),
            .managed_executions = managed_execution.Runtime.init(alloc),
            .ephemeral_command_replay = command_replay_store.EphemeralStore.init(alloc),
            .lifecycle_runtime = lifecycle_runtime,
            .lifecycle_view = hooks.RuntimeView.empty(),
        };
    }

    fn dispatchAttentionRequired(self: *AskContext, kind: hooks.AttentionKind) void {
        agent_runtime.dispatchAttentionRequiredCheckpoint(self.lifecycleContext(), .{
            .turn_id = self.active_turn_id,
            .kind = kind,
        });
    }

    fn deinit(self: *AskContext) void {
        if (self.presenter) |presenter| {
            if (presenter.freed) debug_trace.logf("ask", "the presentation was freed before the ask's subagents were joined", .{});
        }
        self.terminal_client.closeOwnedTerminals();
        if (self.subagent_host) |subagent_host| subagent_host.deinit();
        self.subagent_host = null;
        if (self.v2_children) |children| {
            children.deinit();
            self.alloc.destroy(children);
        }
        self.v2_children = null;
        self.managed_executions.deinit();
        self.terminal_client.deinit();
        self.workspace_access.deinit(self.alloc);
        self.worker.deinit(std.heap.c_allocator);
        if (self.sandbox_policy) |loaded| loaded.destroy();
        self.sandbox_policy = null;
        self.turn_capture.deinit();
        if (comptime turn_capture.supported) turn_capture.finishMaintenance();
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        if (self.refreshed_credential) |*credential| credential.deinit(self.alloc);
        self.capability_resolver.deinit(self.alloc);
        self.lifecycle_runtime.deinit();
        if (self.user_hooks) |*rt| rt.deinit();
        if (self.v2) |v2| v2.close();
        self.v2 = null;
        if (self.v2_store) |*store| store.deinit(self.alloc);
        self.v2_store = null;
        if (self.v2_preferences) |*preferences| preferences.deinit(self.alloc);
        self.v2_preferences = null;
        self.ephemeral_command_replay.deinit();
        self.permission_rules.deinit(self.alloc);
        self.session.deinit(self.alloc);
        if (self.skills_dir.len > 0) self.alloc.free(self.skills_dir);
        self.context_snapshot.deinit(self.alloc);
        if (self.mcp_host != null) mcp_host.signalServersForExit();
        if (self.image_snapshot_temp_dir) |path| {
            image_attachments.cleanupSnapshotDir(path);
            self.alloc.free(path);
        }
        self.assistant_output.deinit(self.alloc);
        self.final_output.deinit(self.alloc);
        self.final_source.deinit(self.alloc);
        self.notice_log.deinit(self.alloc);
        for (self.pending_tool_progress.items) |progress| progress.deinit(self.alloc);
        self.pending_tool_progress.deinit(self.alloc);
        for (self.deferred_tool_progress.items) |progress| self.alloc.free(progress);
        self.deferred_tool_progress.deinit(self.alloc);
        for (self.tool_call_records.items) |record| {
            freeToolCallRecord(self.alloc, record);
        }
        self.tool_call_records.deinit(self.alloc);
        if (self.resolved_provider) |provider| self.alloc.free(provider);
        if (self.served_model) |model| self.alloc.free(model);
        self.loaded_skills.deinit(self.alloc);
    }

    fn lifecycleContext(self: *AskContext) agent_runtime.LifecycleContext {
        return .{
            .view = self.lifecycle_view,
            .scope = .{
                .kind = .ask,
                .workspace_root = self.workspace_root,
                .session_id = self.activeSessionId(),
            },
            .outcome_allocator = self.alloc,
            .user_hooks = if (self.user_hooks) |*rt| rt else null,
            .trust_required = true,
        };
    }

    fn cancelFlag(self: *AskContext) *std.atomic.Value(bool) {
        if (comptime supports_headless_interrupt) {
            if (self.use_process_interrupt_flag) {
                return &headless_interrupt.cancel_requested;
            }
        }
        return &self.worker.worker_cancel_requested;
    }

    fn checkCancellation(self: *AskContext) !void {
        if (self.cancelFlag().load(.seq_cst)) return error.Cancelled;
    }

    fn takeTurnUsage(self: *AskContext) void {
        self.usage_total.add(self.session.agent.turn_usage);
        self.session.agent.turn_usage = .{};
    }

    fn processInterruptRequested(self: *const AskContext) bool {
        if (comptime supports_headless_interrupt) {
            return self.use_process_interrupt_flag and
                headless_interrupt.cancel_requested.load(.seq_cst);
        }
        return false;
    }

    fn workspaceCaptureContext(self: *AskContext) ?turn_capture.Context {
        if (!self.workspace_capture) return null;
        const v2 = self.v2 orelse return null;
        const store = self.v2_store orelse return null;
        return .{ .session = v2, .home = store.home, .path = self.workspace_root, .alloc = std.heap.c_allocator, .cancel = self.turnCancelFlag() };
    }

    fn turnCancelFlag(self: *AskContext) *std.atomic.Value(bool) {
        if (comptime supports_headless_interrupt) {
            if (self.use_process_interrupt_flag) {
                return &headless_interrupt.cancel_requested;
            }
        }
        return &self.worker.turn_cancel_requested;
    }

    fn activeSessionId(self: *const AskContext) ?[]const u8 {
        return if (self.v2) |v2| v2.id() else null;
    }

    fn sessionChildCapability(self: *AskContext) ?*session_child_store.SessionChildCapability {
        const v2 = self.v2 orelse return null;
        return v2.childCapability() catch |err| {
            debug_trace.logf("session", "event=sessions_v2_side_files_unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
            return null;
        };
    }

    fn imageSnapshotStorageDir(self: *AskContext) ![]u8 {
        return session_store.imageSnapshotTempDir(self.alloc, &self.image_snapshot_temp_dir);
    }

    fn captureImageAttachment(self: *AskContext, attachment: *ImageAttachment) !void {
        const snapshot_dir = try self.imageSnapshotStorageDir();
        defer self.alloc.free(snapshot_dir);
        try image_attachments.captureImageSnapshotWithBudget(
            self.alloc,
            attachment,
            snapshot_dir,
            .{ .cancel_flag = self.cancelFlag() },
        );
        if (self.v2 != null) try image_attachments.inlineCapturedSnapshot(self.alloc, attachment);
    }

    fn captureImageAttachments(self: *AskContext, attachments: []ImageAttachment) !void {
        const snapshot_dir = try self.imageSnapshotStorageDir();
        defer self.alloc.free(snapshot_dir);
        try image_attachments.captureImageSnapshots(
            self.alloc,
            attachments,
            snapshot_dir,
            .{ .cancel_flag = self.cancelFlag() },
        );
        if (self.v2 != null) try image_attachments.inlineCapturedSnapshots(self.alloc, attachments);
    }

    fn updateStaleShellHandles(self: *AskContext, history: []const session_runtime.HistoryTurn) void {
        self.session.has_stale_shell_handles = session_runtime.detectStaleShellHandles(
            self.alloc,
            history,
            &self.managed_executions,
        ) catch |err| blk: {
            debug_trace.logf(
                "session",
                "event=stale_shell_handle_scan outcome=skipped err={s}",
                .{@errorName(err)},
            );
            break :blk false;
        };
    }

    fn initializeSessionStores(self: *AskContext) !void {
        self.v2_store = session_adapter.Store.openFromEnv(self.alloc) catch |err| {
            if (err == error.OutOfMemory or self.requested_resume != null) return err;
            debug_trace.logf("session", "event=ask_session_store_unavailable backend=v2 error={s}", .{@errorName(err)});
            try self.writeStderr("fx ask: warning: session persistence unavailable; error=");
            try self.writeStderr(@errorName(err));
            try self.writeStderr("; continuing without saving\n");
            return;
        };
        errdefer {
            self.v2_store.?.deinit(self.alloc);
            self.v2_store = null;
        }
        const store = &self.v2_store.?;
        const seed_preferences = session_codec.DurableSessionPreferences{
            .provider = self.seed_provider,
            .model = @constCast(self.seed_model),
            .effort = self.turn_settings.effort,
            .fast_mode = self.turn_settings.fast_mode,
            .ultrafast_mode = self.persisted_ultrafast_mode,
        };
        store.notice = .{ .context = self, .emit = conversionNotice };
        const v2 = if (self.requested_resume) |target|
            session_adapter.Session.resumeSession(self.alloc, store, switch (target) {
                .last => .last,
                .id => |id| .{ .id = id },
            }, self.workspace_root, .ask) catch |err| {
                if (store.conversionProblem()) |problem| {
                    self.writeStderr("fx ask: the session can't be converted: ") catch {};
                    self.writeSafeLine(problem);
                    if (err == error.InvalidSessionFormat) return error.SessionConversionRefused;
                }
                return err;
            }
        else blk: {
            var permission_state = try self.session.snapshotPermissionState(self.alloc);
            defer permission_state.deinit(self.alloc);
            break :blk try session_adapter.Session.create(self.alloc, store, self.workspace_root, .ask, .{
                .preferences = seed_preferences,
                .language = self.session.languageSnapshot(),
                .permission_state = permission_state,
            });
        };
        errdefer v2.close();

        if (self.requested_resume != null) {
            var restored = try v2.restore(self.alloc);
            defer restored.deinit(self.alloc);
            try self.session.restoreWithPermissionState(
                self.alloc,
                restored.language,
                restored.history,
                restored.permission_state orelse .{},
            );
            updateStaleShellHandles(self, restored.history);
            if (restored.preferences) |preferences| {
                self.v2_preferences = preferences;
                restored.preferences = null;
                self.provider = preferences.provider;
                self.model = preferences.model;
                self.turn_settings.effort = preferences.effort;
                self.turn_settings.fast_mode = preferences.fast_mode;
                self.turn_settings.ultrafast_mode = preferences.ultrafast_mode;
            }
        }
        self.session.configureWebFetchArtifactBlobs(self.alloc, try v2.childCapability(), v2.id());
        try self.startV2SubagentHost(v2);
        self.v2 = v2;
        if (self.cancelIntent()) |flag| v2.watchCancel(flag);
    }

    fn cancelIntent(self: *const AskContext) ?*std.atomic.Value(bool) {
        if (comptime supports_headless_interrupt) {
            if (self.use_process_interrupt_flag) return &headless_interrupt.cancel_requested;
        }
        return null;
    }

    fn startV2SubagentHost(self: *AskContext, v2: *session_adapter.Session) !void {
        const children = try self.alloc.create(subagent_child_state.V2Children);
        errdefer self.alloc.destroy(children);
        children.* = subagent_child_state.V2Children.init(self.alloc, v2, self.workspace_root);
        errdefer children.deinit();
        self.subagent_host = subagent_tool_host.Runtime.create(
            self.alloc,
            children,
            .{ .context = self, .resolve_fn = resolveAskSubagentAuthority },
            .{ .context = self, .run_fn = runAskChild },
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf("subagent", "ask subagent host unavailable root_id={s} err={s}", .{ v2.id(), @errorName(err) });
            children.deinit();
            self.alloc.destroy(children);
            return;
        };
        self.subagent_host.?.authority_resolver.toolbox_behind = &self.toolbox_behind;
        self.v2_children = children;
        self.subagent_host.?.report_sink = .{ .context = self, .post_fn = postAskReport };
        self.subagent_host.?.trackUsage();
        self.subagent_host.?.resumeReports(v2);
    }

    fn toolContext(self: *AskContext) tool_runtime.Context {
        const provider_capabilities = self.cfg.provider_set.select(self.provider).capabilities;
        if (provider_capabilities.fx_search) {
            self.web_search_runtime.configure(.{
                .api_key = self.api_key,
                .credential_source = self.credential_source,
                .gateway_team = self.gateway_team,
                .worker_model = self.model,
                .gateway_retry_count = self.cfg.gateway_retry_count,
                .gateway_chat_url = self.cfg.gateway_chat_url,
            });
        }
        var tc: tool_runtime.Context = .{
            .workspace_root = self.workspace_root,
            .sandbox_policy = self.sandbox_policy,
            .access_scope = self.workspace_access.scope(self.workspace_root),
            .ignored_list_entries = self.cfg.ignored_list_entries,
            .max_list_entries = self.cfg.max_list_entries,
            .max_read_file_bytes = self.cfg.max_read_file_bytes,
            .max_read_file_lines = self.cfg.max_read_file_lines,
            .max_read_file_line_len = self.cfg.max_read_file_line_len,
            .max_command_output_bytes = self.cfg.max_command_output_bytes,
            .max_tool_result_bytes = self.turn_settings.max_tool_result_bytes,
            .auto_compact_percent = self.turn_settings.auto_compact_percent,
            .api_key = self.api_key,
            .agent_stream_provider = self.agentStreamProvider(),
            .gateway_team = self.gateway_team,
            .credential_source = self.credential_source,
            .account_id = self.account_id,
            .provider = self.provider,
            .provider_capabilities = provider_capabilities,
            .oauth_transport = self.cfg.gateway_provider.oauth_transport,
            .secret_store = self.cfg.secret_store,
            .model = self.model,
            .reviewer_model = self.turn_settings.review_model,
            .gateway_retry_count = self.cfg.gateway_retry_count,
            .gateway_chat_url = self.cfg.gateway_chat_url,
            .gateway_models_path = self.cfg.gateway_models_path,
            .agent_step_limit = self.agent_step_limit,
            .fast_mode = self.turn_settings.fast_mode,
            .ultrafast_mode = self.turn_settings.ultrafast_mode,
            .effort = self.turn_settings.effort,
            .provider_order = if (self.provider == .gateway) self.turn_settings.provider_order else &.{},
            .provider_strict = self.provider == .gateway and self.turn_settings.provider_strict,
            .first_call_tool_choice = self.turn_settings.first_call_tool_choice,
            .permission_mode = self.permission_mode,
            .permission_grants = &.{},
            .permission_rules = self.permission_rules,
            .tool_registry = self.toolRegistry(),
            .subagent_host = self.subagent_host,
            .subagent_caller_id = self.activeSessionId(),
            .auto_classifier = self.admissionAutoClassifier(),
            .worker = &self.worker,
            .cancel_flag = self.cancelFlag(),
            .session = &self.session,
            .session_allocator = self.alloc,
            .skills_dir = self.skills_dir,
            .context_limits = self.context_limits,
            .context_enabled = self.context_enabled,
            .context_registry = self.deps.context_registry,
            .output_chunk_ctx = @ptrCast(self),
            .on_output_chunk = onCommandOutputChunk,
            .mcp_progress_ctx = @ptrCast(self),
            .on_mcp_progress = onMcpProgress,
            .session_child_capability = self.sessionChildCapability(),
            .ephemeral_command_replay = self.managed_executions.replayStore(),
            .terminal_client = &self.terminal_client,
            .managed_executions = &self.managed_executions,
            .command_timeout_ms = self.command_timeout_ms,
            .web_fetch_runtime = &self.web_fetch_runtime,
            .web_fetch_artifact_store = self.session.webFetchArtifactStore(),
            .web_fetch_artifact_error = self.session.webFetchArtifactError(),
            .web_fetch_progress_ctx = @ptrCast(self),
            .on_web_fetch_progress = onWebFetchProgress,
            .web_search_runtime_ready = false,
            .web_search_backend = if (provider_capabilities.fx_search) self.web_search_runtime.dispatchBackend() else null,
            .web_search_progress_ctx = @ptrCast(self),
            .on_web_search_progress = onWebSearchProgress,
            .model_capability_resolver = .{
                .ctx = @ptrCast(self),
                .resolve_fn = resolveModelCapabilities,
            },
            .model_override_resolver = .{
                .context = @ptrCast(self),
                .resolve_fn = resolveModelOverride,
            },
            .interactive = false,
            .lifecycle_view = self.lifecycle_view,
            .lifecycle_scope = self.lifecycleContext().scope,
            .agent_trace = self.lifecycleContext().agentTrace(),
            .user_turn_id = self.user_turn_id,
        };
        if (self.mcp_host) |h| h.catalog.wire(&tc);
        tc.mcp_input_responder = askInputResponder(@ptrCast(self), self.mcp_elicitation_capabilities, &self.mcp_terminal_hung_up);
        tc.mcp_call_agent = self.mcpCallAgent();
        return tc;
    }

    fn mcpCallAgent(self: *AskContext) mcp_call_capability.AgentCapability {
        return .{ .context = @ptrCast(self), .id = self.mcpCallAgentId(), .open_fn = openMcpCall };
    }

    fn mcpCallAgentId(self: *AskContext) u32 {
        const current = self.mcp_call_agent_id.load(.acquire);
        if (current != 0) return current;
        const fresh = mcp_call_capability.nextAgentId();
        return self.mcp_call_agent_id.cmpxchgStrong(0, fresh, .acq_rel, .acquire) orelse fresh;
    }

    fn openMcpCall(raw: *anyopaque, arena: Allocator, opening: mcp_call_capability.Opening) anyerror!mcp_call_capability.Capability {
        const self: *AskContext = @ptrCast(@alignCast(raw));
        self.credential_mutex.lockUncancelable(io_mod.getIo());
        defer self.credential_mutex.unlock(io_mod.getIo());
        var ctx = cliAdmissionContext(self, &.{}, null);
        ctx.api_key = try arena.dupe(u8, self.api_key);
        ctx.gateway_team = if (self.gateway_team) |team| try arena.dupe(u8, team) else null;
        ctx.account_id = if (self.account_id) |id| try arena.dupe(u8, id) else null;
        ctx.cancel_flag = null;
        return tool_runtime.openBridgeRequest(arena, .{ .ctx = ctx }, opening);
    }

    fn modelVisibleProjectContext(self: *const AskContext) []const u8 {
        if (!self.context_enabled) return "";
        return self.context_snapshot.modelVisibleBytes();
    }

    fn toolRegistry(self: *const AskContext) tool_dispatch.Registry {
        return self.deps.tool_set.registry;
    }

    fn admissionAutoClassifier(self: *AskContext) permission_auto_classifier.Classifier {
        if (self.auto_classifier.enabled()) return self.auto_classifier;
        const reviewer = self.cfg.provider_set.select(self.provider).permission_reviewer orelse
            return permission_auto_classifier.Classifier.disabled();
        return permission_auto_classifier.Classifier.withProvider(self.provider, reviewer, .{
            .credential = self.api_key,
            .credential_source = self.credential_source,
            .account_id = self.account_id,
            .tenant = self.gateway_team,
            .endpoint = self.cfg.gateway_chat_url,
            .reviewer_model = self.turn_settings.review_model,
            .gateway_routing = .on(self.provider, self.turn_settings.provider_order, self.turn_settings.provider_strict),
            .cancel_flag = self.cancelFlag(),
        });
    }

    fn agentStreamProvider(self: *const AskContext) agent_stream_provider.Provider {
        return self.cfg.provider_set.select(self.provider).agent_stream_or_unavailable();
    }

    fn writeStdout(self: *AskContext, text: []const u8) !void {
        self.deps.write_stdout(self.deps.stdout_ctx, text) catch |err| {
            if (err == error.OutputReaderGone or err == error.BrokenPipe) {
                self.output_reader_gone = true;
            } else if (err == error.TerminalHungUp) {
                self.output_terminal_hung_up = true;
            } else {
                self.output_write_failed = true;
            }
            return err;
        };
    }

    fn emitStreamEventLine(self: *AskContext, line: []const u8) !void {
        const io = io_mod.getIo();
        self.stream_events_mutex.lockUncancelable(io);
        defer self.stream_events_mutex.unlock(io);
        try self.writeStdout(line);
    }

    fn writeStderr(self: *AskContext, text: []const u8) !void {
        try self.deps.write_stderr(self.deps.stderr_ctx, text);
    }

    fn conversionNotice(context: ?*anyopaque, text: []const u8) void {
        const self: *AskContext = @ptrCast(@alignCast(context.?));
        self.writeStderr("fx ask: ") catch return;
        self.writeSafeLine(text);
    }

    fn writeSafeLine(self: *AskContext, text: []const u8) void {
        const safe = text_utils.dupeTerminalSafeText(self.alloc, text) catch |err| {
            debug_trace.logf("convert", "action=NoticeDropped err={s} bytes={d}", .{ @errorName(err), text.len });
            return;
        };
        defer self.alloc.free(safe);
        self.writeLine(safe) catch {};
    }

    fn writeLine(self: *AskContext, text: []const u8) !void {
        try self.writeStderr(text);
        try self.writeStderr("\n");
    }
};

pub fn run(alloc: Allocator, args: []const [:0]const u8, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !u8 {
    return runWithDeps(alloc, args, cfg, .{
        .load_startup_state = loadStartupStateDefault,
        .context_registry = context_registry,
        .tool_set = tool_set,
        .load_mcp_host = cfg.load_mcp_host,
        .install_headless_interrupt = true,
    });
}

fn selectOutputMode(quiet: bool, json: bool, stdout_is_tty: bool, no_color: bool) OutputMode {
    if (json) return .json;
    if (quiet) return .quiet;
    if (!stdout_is_tty) return .raw;
    return if (no_color) .terminal_no_color else .terminal;
}

const OutputModeOptions = struct {
    quiet: bool = false,
    json: bool = false,
    stream_events: bool = false,
    stdout_is_tty: bool = false,
    no_color: bool = false,
};

fn selectAskOutputMode(opts: OutputModeOptions) OutputMode {
    if (opts.stream_events) return .stream_events;
    return selectOutputMode(opts.quiet, opts.json, opts.stdout_is_tty, opts.no_color);
}

fn interruptStreamResultExitCode(stream_events: bool) u8 {
    const code = headless_interrupt_exit_code;
    if (stream_events) {
        debug_trace.logf("cli_ask", "stream result dropped reason=interrupted exit={d}", .{code});
    }
    return code;
}

fn traceDroppedStreamResult(stream_events: bool, err: anyerror) void {
    if (stream_events) {
        debug_trace.logf("cli_ask", "stream result dropped reason={s}", .{@errorName(err)});
    }
}

fn writeAskPlainErrorMessage(alloc: Allocator, deps: RunDeps, err: anyerror) !void {
    debug_trace.logf("cli_ask", "ask error err={s}", .{@errorName(err)});
    if (config_runtime.configuredProviderMessage(alloc, err) catch null) |message| {
        defer alloc.free(message);
        try deps.write_stderr(deps.stderr_ctx, "fx ask: ");
        try deps.write_stderr(deps.stderr_ctx, message);
        try deps.write_stderr(deps.stderr_ctx, "\n");
        return;
    }
    var words: [128]u8 = undefined;
    try deps.write_stderr(deps.stderr_ctx, "fx ask: ");
    try deps.write_stderr(
        deps.stderr_ctx,
        config_runtime.modelNotSelectedMessage(err) orelse types.plainErrorText(@errorName(err), &words),
    );
    try deps.write_stderr(deps.stderr_ctx, "\n");
}

fn handleParseAskError(
    alloc: Allocator,
    args: []const [:0]const u8,
    cfg: Config,
    deps: RunDeps,
    problem: AskUsageProblem,
    err: anyerror,
) !u8 {
    const mode = parseErrorModeFromArgs(args);
    return writeParseAskErrorResponse(alloc, cfg, deps, problem, mode, err) catch |write_err| {
        traceDroppedStreamResult(mode == .stream_events, write_err);
        return write_err;
    };
}

fn writeParseAskErrorResponse(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    problem: AskUsageProblem,
    mode: ParseErrorMode,
    err: anyerror,
) !u8 {
    const spec: struct {
        code: u8,
        err_name: []const u8,
        stderr_msg: ?[]const u8 = null,
        write_usage: bool = false,
        use_problem: bool = false,
    } = switch (err) {
        error.MissingPrompt => .{
            .code = output_contracts.usage_exit_code,
            .err_name = @errorName(err),
            .stderr_msg = "fx ask: missing prompt\n",
            .write_usage = true,
        },
        error.NoSaveResumeConflict => .{
            .code = output_contracts.usage_exit_code,
            .err_name = "InvalidAskArgs",
            .stderr_msg = "fx ask: --no-save cannot be used with --resume\n",
            .write_usage = true,
        },
        error.PromptResourceLimitExceeded => .{
            .code = 1,
            .err_name = @errorName(err),
            .stderr_msg = "fx ask: prompt exceeds the local input safety limit\n",
        },
        error.PromptInputReadFailed => .{
            .code = 1,
            .err_name = @errorName(err),
            .stderr_msg = "fx ask: failed to read prompt from stdin\n",
        },
        error.InvalidAskArgs => .{
            .code = output_contracts.usage_exit_code,
            .err_name = @errorName(err),
            .use_problem = true,
            .write_usage = true,
        },
        error.InvalidPromptText => .{
            .code = 1,
            .err_name = @errorName(err),
            .stderr_msg = "fx ask: prompt must be valid UTF-8 and contain no NUL bytes\n",
        },
        else => return err,
    };

    if (mode != .json) {
        if (spec.use_problem) try writeAskUsageProblem(alloc, deps, problem);
        if (spec.stderr_msg) |msg| try deps.write_stderr(deps.stderr_ctx, msg);
        if (spec.write_usage) try writeAskUsage(deps, cfg.command_usage);
    }
    if (mode != .text) {
        try writeErrorResultOutput(alloc, deps, mode == .stream_events, spec.err_name, spec.code);
    }
    return spec.code;
}

fn writeErrorResultOutput(
    alloc: Allocator,
    deps: RunDeps,
    stream_events: bool,
    err_name: []const u8,
    exit_code: u8,
) !void {
    const encoded = try renderResultObject(alloc, .{
        .exit_code = exit_code,
        .assistant_output = &.{},
        .error_code = err_name,
    }, stream_events);
    defer alloc.free(encoded);
    try deps.write_stdout(deps.stdout_ctx, encoded);
}

fn askElicitationCapabilities(
    output_mode: OutputMode,
    stdin_is_tty: bool,
    stderr_is_tty: bool,
) @import("../mcp/elicitation.zig").Capabilities {
    if (!output_mode.isTerminal() or !stdin_is_tty or !stderr_is_tty) return .{};
    return .{ .form = true, .url = true };
}

fn askInputResponder(
    context: *anyopaque,
    capabilities: mcp_elicitation.Capabilities,
    hung_up: *const std.atomic.Value(bool),
) ?tool_mcp_runtime.InputResponder {
    if (!capabilities.any()) return null;
    return .{
        .context = context,
        .capabilities = capabilities,
        .legacy_url_manual_completion = true,
        .callback = respondToAskMcpInput,
        .declined_notice = tellAskMcpDeclined,
        .hung_up = hung_up,
    };
}

fn checkHeadlessCancellation(deps: RunDeps) !void {
    if (comptime supports_headless_interrupt) {
        if (deps.install_headless_interrupt and
            headless_interrupt.cancel_requested.load(.seq_cst))
        {
            return error.Cancelled;
        }
    }
}

fn startupCancelFlag(deps: RunDeps, never: *std.atomic.Value(bool)) *std.atomic.Value(bool) {
    if (comptime supports_headless_interrupt) {
        if (deps.install_headless_interrupt) return &headless_interrupt.cancel_requested;
    }
    return never;
}

fn writeAskUsage(deps: RunDeps, usage: []const u8) !void {
    try deps.write_stderr(deps.stderr_ctx, "usage: fx ");
    try deps.write_stderr(deps.stderr_ctx, usage);
    try deps.write_stderr(deps.stderr_ctx, "\n");
}

fn askErrorNotice(err: anyerror) ?[]const u8 {
    if (auth_runtime.preparationFailureNotice(err)) |notice| return notice;
    if (config_runtime.modelNotSelectedMessage(err)) |message| return message;
    if (mcp_verbs.profileConfigNotice(err)) |notice| return notice;
    return switch (err) {
        error.ImagePreparationFailed => image_attachments.image_preparation_failed_notice,
        error.ModelImageCapabilityUnavailable => image_attachments.model_image_capability_unavailable_notice,
        else => null,
    };
}

fn runWithDeps(alloc: Allocator, args: []const [:0]const u8, cfg: Config, deps: RunDeps) !u8 {
    var interrupt_scope = try headless_interrupt.Scope.install(
        deps.install_headless_interrupt,
    );
    defer interrupt_scope.restoreAndRedeliver();

    var problem: AskUsageProblem = .none;
    var options = parseAskOptions(alloc, args, deps.stdin_source, &problem) catch |err| {
        return handleParseAskError(alloc, args, cfg, deps, problem, err);
    };
    defer options.deinit(alloc);

    return runWithParsedOptions(alloc, &options, cfg, deps, &interrupt_scope) catch |err| {
        traceDroppedStreamResult(options.stream_events, err);
        return err;
    };
}

fn runWithParsedOptions(
    alloc: Allocator,
    options: *AskOptions,
    cfg: Config,
    deps: RunDeps,
    interrupt_scope: anytype,
) !u8 {
    if (interrupt_scope.requested()) return interruptStreamResultExitCode(options.stream_events);
    if (options.image_paths.items.len > 0) {
        const workspace_root = try io_mod.realpathAlloc(alloc, ".");
        defer alloc.free(workspace_root);
        if (!try preflightAskImages(alloc, workspace_root, options, deps)) return 1;
    }
    if (interrupt_scope.requested()) return interruptStreamResultExitCode(options.stream_events);

    var effective_cfg = cfg;
    if (options.system_prompt_override) |sp| {
        effective_cfg.prompt_policy.system_prompt = sp;
    }

    const no_color = options.no_color or terminal_env.colorDisabled();
    const output_mode = selectAskOutputMode(.{
        .quiet = options.quiet,
        .json = options.json_output,
        .stream_events = options.stream_events,
        .stdout_is_tty = deps.stdout_is_tty(deps.stdout_ctx),
        .no_color = no_color,
    });
    const result = runPromptInternal(alloc, options.prompt, options.agent.permission, effective_cfg, .{
        .output_mode = output_mode,
        .prompt_permissions = options.prompt_permissions,
        .images = if (options.images.items.len > 0) options.images.items else &.{},
        .command_timeout_ms = options.timeout_ms,
        .save_session = !options.no_save,
        .resume_target = options.resume_target,
        .color_enabled = !no_color,
        .provider_override = options.agent.provider,
        .model_override = options.agent.model,
        .effort_override = options.agent.effort,
        .fast_override = options.agent.fast,
        .ultrafast_override = options.agent.ultrafast,
        .provider_order_override = options.agent.provider_order,
        .provider_strict_override = options.agent.provider_strict,
        .settings_overrides = options.settings_overrides.items,
        .deps = deps,
    }) catch |err| {
        if (interrupt_scope.requested()) return interruptStreamResultExitCode(options.stream_events);
        if (err == error.OutOfMemory or
            err == error.TerminalHungUp or
            err == error.TerminalInputClosed or
            err == error.OutputReaderGone or
            err == error.OutputWriteFailed)
        {
            return err;
        }
        if (err == error.SessionConversionRefused) {
            if (options.json_output or options.stream_events) {
                try writeErrorResultOutput(alloc, deps, options.stream_events, @errorName(error.InvalidSessionFormat), 1);
            }
            return 1;
        }
        if (err == error.OneOffSessionNotResumable and !options.json_output) {
            try deps.write_stderr(
                deps.stderr_ctx,
                "fx ask: subagent child sessions cannot be resumed directly; message the named agent from its parent session\n",
            );
            if (options.stream_events) {
                try writeErrorResultOutput(alloc, deps, true, @errorName(err), 1);
            }
            return 1;
        }
        if (err == error.UnavailableReasoningEffort) {
            const code = output_contracts.usage_exit_code;
            if (options.json_output or options.stream_events) {
                try writeErrorResultOutput(alloc, deps, options.stream_events, @errorName(err), code);
            }
            return code;
        }
        if (err == error.UnknownConfiguredProvider) {
            const from_flag = options.agent.provider != null;
            const code: u8 = if (from_flag) output_contracts.usage_exit_code else 1;
            const name = if (options.agent.provider) |provider| provider.label() else config_runtime.providerEnvOverride() orelse "";
            if (!options.json_output) {
                const message = try config_runtime.unknownProviderMessage(alloc, name);
                defer alloc.free(message);
                try deps.write_stderr(deps.stderr_ctx, "fx ask: ");
                try deps.write_stderr(deps.stderr_ctx, message);
                try deps.write_stderr(deps.stderr_ctx, "\n");
            }
            if (options.json_output or options.stream_events) {
                try writeErrorResultOutput(alloc, deps, options.stream_events, @errorName(err), code);
            }
            return code;
        }
        if (!options.json_output) {
            if (askErrorNotice(err)) |notice| {
                try deps.write_stderr(deps.stderr_ctx, "fx ask: ");
                try deps.write_stderr(deps.stderr_ctx, notice);
                try deps.write_stderr(deps.stderr_ctx, "\n");
            } else if (options.stream_events) {
                try writeAskPlainErrorMessage(alloc, deps, err);
            } else {
                return err;
            }
        }
        if (options.json_output or options.stream_events) {
            try writeErrorResultOutput(alloc, deps, options.stream_events, @errorName(err), 1);
        }
        return 1;
    };
    defer result.deinit(alloc);

    if (result.interrupted or interrupt_scope.requested()) {
        return interruptStreamResultExitCode(options.stream_events);
    }
    if (result.output_reader_gone) return error.OutputReaderGone;
    if (result.mcp_terminal_hung_up or result.output_terminal_hung_up) return error.TerminalHungUp;
    if (result.output_write_failed) return error.OutputWriteFailed;

    if (options.json_output or options.stream_events) {
        const encoded = try renderResultObject(alloc, result, options.stream_events);
        defer alloc.free(encoded);
        if (interrupt_scope.requested()) return interruptStreamResultExitCode(options.stream_events);
        try deps.write_stdout(deps.stdout_ctx, encoded);
    }

    return if (interrupt_scope.requested())
        headless_interrupt_exit_code
    else
        result.exit_code;
}

fn preflightAskImages(
    alloc: Allocator,
    workspace_root: []const u8,
    options: *AskOptions,
    deps: RunDeps,
) !bool {
    for (options.image_paths.items) |image_path| {
        const attachment = image_attachments.loadUserImageAttachment(
            alloc,
            workspace_root,
            image_path,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            const reason = switch (err) {
                error.FileNotFound => "image file not found",
                error.UnsupportedImageType => "unsupported image type",
                error.ImageTooLarge => image_attachments.image_too_large_notice,
                else => @errorName(err),
            };
            if (!options.json_output) {
                var message: std.Io.Writer.Allocating = .init(alloc);
                defer message.deinit();
                try message.writer.print("fx ask: failed to attach image \"{s}\": {s}\n", .{ image_path, reason });
                try deps.write_stderr(deps.stderr_ctx, message.written());
            }
            if (options.json_output or options.stream_events) {
                const detail = try alloc.print("{s}: {s}", .{ @errorName(err), image_path });
                defer alloc.free(detail);
                try writeErrorResultOutput(alloc, deps, options.stream_events, detail, 1);
            }
            return false;
        };
        var attachment_owned = true;
        errdefer if (attachment_owned) types.freeImageAttachment(alloc, attachment);
        try options.images.append(alloc, attachment);
        attachment_owned = false;
    }
    return true;
}

pub fn runPrompt(alloc: Allocator, prompt: []const u8, agent: agent_run_flags.Overrides, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !u8 {
    const result = try runPromptWithRunFlags(alloc, prompt, agent, cfg, context_registry, tool_set, .raw);
    defer result.deinit(alloc);
    if (result.output_reader_gone) return error.OutputReaderGone;
    if (result.mcp_terminal_hung_up or result.output_terminal_hung_up) return error.TerminalHungUp;
    if (result.output_write_failed) return error.OutputWriteFailed;
    return result.exit_code;
}

pub fn runPromptCapture(alloc: Allocator, prompt: []const u8, agent: agent_run_flags.Overrides, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !PromptRunResult {
    return runPromptWithRunFlags(alloc, prompt, agent, cfg, context_registry, tool_set, .json);
}

fn runPromptWithRunFlags(
    alloc: Allocator,
    prompt: []const u8,
    agent: agent_run_flags.Overrides,
    cfg: Config,
    context_registry: context_contract.Registry,
    tool_set: tool_set_contract.ToolSet,
    output_mode: OutputMode,
) !PromptRunResult {
    return runPromptInternal(alloc, prompt, agent.permission, cfg, .{
        .output_mode = output_mode,
        .images = &.{},
        .provider_override = agent.provider,
        .model_override = agent.model,
        .effort_override = agent.effort,
        .fast_override = agent.fast,
        .ultrafast_override = agent.ultrafast,
        .provider_order_override = agent.provider_order,
        .provider_strict_override = agent.provider_strict,
        .deps = .{
            .context_registry = context_registry,
            .tool_set = tool_set,
            .load_mcp_host = cfg.load_mcp_host,
        },
    });
}

fn missingCredentialResult(
    alloc: Allocator,
    options: RunOptions,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
) !PromptRunResult {
    const status = auth_runtime.StatusSnapshot{
        .required_source = auth_runtime.requestedSource(provider, preferred),
    };
    const message = status.missingHelp(.cli).?;
    try options.deps.write_stderr(options.deps.stderr_ctx, "fx ask: ");
    try options.deps.write_stderr(options.deps.stderr_ctx, message);
    try options.deps.write_stderr(options.deps.stderr_ctx, "\n");
    return .{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .error_code = "MissingCredentials",
    };
}

const AskExitScope = struct {
    alloc: Allocator,
    owned_prompt: ?[]u8 = null,
    startup: ?*startup_state.StartupState = null,
    shutdown_command_auth: bool = false,
    gateway_pool: ?*http_pool.HttpPool = null,
    owned_resumed_model: ?[]u8 = null,
    presenter: ?*?ask_presentation.Runtime = null,
    ctx: ?*AskContext = null,
    routed_credential: ?*?credentials.Credential = null,
    token_pass_run: ?*?token_pass_check.Check = null,
    restored_image_catalog: ?[]types.ImageAttachment = null,
    current_images: ?[]types.ImageAttachment = null,
    delete_unreferenced_images: bool = false,
    authorized_image_catalog: ?[]types.ImageAttachment = null,
    tool_projection: ?*tool_projection_mod.EffectiveToolProjection = null,
    context_history: ?[]types.HistoryTurn = null,
    title_task: ?*session_title_generation.Task = null,
    toolbox_arena_state: ?*std.heap.ArenaAllocator = null,

    noinline fn release(self: *const AskExitScope) void {
        if (self.toolbox_arena_state) |arena| arena.deinit();
        if (self.title_task) |task| completeAskTitleTask(self.ctx.?, task);
        if (self.context_history) |h| types.freeHistoryTurnSlice(self.alloc, h);
        if (self.tool_projection) |proj| proj.deinit(self.alloc);
        if (self.authorized_image_catalog) |cat| types.freeImageAttachmentSlice(self.alloc, cat);
        if (self.delete_unreferenced_images and !self.ctx.?.prompt_snapshot_committed) {
            image_attachments.deleteUnreferencedImageSnapshots(self.current_images.?, self.restored_image_catalog.?);
        }
        if (self.current_images) |imgs| types.freeImageAttachmentSlice(self.alloc, imgs);
        if (self.restored_image_catalog) |cat| types.freeImageAttachmentSlice(self.alloc, cat);
        if (self.token_pass_run) |tp_ptr| {
            if (tp_ptr.*) |*check| check.finish(self.alloc, "ask_finished");
        }
        if (self.routed_credential) |cred_ptr| {
            if (cred_ptr.*) |*cred| cred.deinit(self.alloc);
        }
        if (self.ctx) |c| c.deinit();
        if (self.presenter) |p_ptr| {
            if (p_ptr.*) |*value| value.deinit();
        }
        if (self.owned_resumed_model) |m| self.alloc.free(m);
        if (self.gateway_pool) |pool| {
            if (pool.deinit() == .destroyed) self.alloc.destroy(pool);
        }
        if (self.shutdown_command_auth) command_auth.shutdown();
        if (self.startup) |s| s.deinit(self.alloc);
        if (self.owned_prompt) |p| self.alloc.free(p);
    }
};

fn runPromptInternal(alloc: Allocator, prompt: []const u8, permission_override: ?PermissionMode, initial_cfg: Config, options: RunOptions) !PromptRunResult {
    var cfg = initial_cfg;
    var scope: AskExitScope = .{ .alloc = alloc };
    defer scope.release();
    const owned_prompt = try alloc.dupe(u8, prompt);
    scope.owned_prompt = owned_prompt;

    try checkHeadlessCancellation(options.deps);
    var never_interrupted = std.atomic.Value(bool).init(false);
    var startup_transport: oauth_transport.Cancellable = .{
        .inner = cfg.gateway_provider.oauth_transport,
        .cancel_flag = startupCancelFlag(options.deps, &never_interrupted),
        .cancel_until_sent = true,
    };
    var startup = if (cfg.auth_mode == .host_managed)
        try options.deps.load_startup_state_with_auth_mode(
            alloc,
            startup_transport.provider(),
            cfg.secret_store,
            cfg.default_model,
            cfg.default_agent_step_limit,
            cfg.auth_mode,
            options.provider_override,
            options.model_override,
            options.settings_overrides,
        )
    else
        try options.deps.load_startup_state(
            alloc,
            startup_transport.provider(),
            cfg.secret_store,
            cfg.default_model,
            cfg.default_agent_step_limit,
            options.provider_override,
            options.model_override,
            options.settings_overrides,
        );
    scope.startup = &startup;
    scope.shutdown_command_auth = true;
    try checkHeadlessCancellation(options.deps);
    applyAskThemeChoice(startup.theme);
    cfg.provider_set.definitions = startup.configured_providers.definitions;
    if (io_mod.getenv("FX_BENCH") == null) {
        if (alloc.create(http_pool.HttpPool)) |pool| {
            pool.* = http_pool.HttpPool.init(alloc);
            scope.gateway_pool = pool;
            cfg.provider_set.useGatewayHttpPool(pool);
            if (startup.provider == .gateway) pool.warmAsync(gateway_client.resolveChatUrlForWarmup(cfg.gateway_chat_url));
        } else |_| {}
    }

    var permission_mode = toCorePermissionMode(startup.permission_mode);
    const mode_id: []const u8 = cfg.mode_registry.default_mode_id;
    if (permission_override) |explicit| permission_mode = explicit;

    if (permission_mode == .yolo and !startup.yolo_acknowledged) {
        try emitHeadlessYoloWarning(alloc, options);
    }

    for (startup.config_diagnostics) |diagnostic| {
        var notice_writer: std.Io.Writer.Allocating = .init(alloc);
        defer notice_writer.deinit();
        if (diagnostic.note()) |text| {
            const label: []const u8 = if (diagnostic.isWarning()) "warning" else "note";
            try notice_writer.writer.print("fx ask: {s}: {s}", .{ label, text });
        } else {
            try notice_writer.writer.print(
                "fx ask: config {s}: {s}",
                .{ @tagName(diagnostic.layer), @tagName(diagnostic.cause) },
            );
            try config_runtime.writeDiagnosticMetadata(&notice_writer.writer, diagnostic);
        }
        try notice_writer.writer.writeByte('\n');
        const notice = try notice_writer.toOwnedSlice();
        defer alloc.free(notice);
        try options.deps.write_stderr(options.deps.stderr_ctx, notice);
    }

    try startup_state.applyWorkspaceLaunch(
        &startup,
        alloc,
        cfg.additional_directories,
        cfg.saved_directories_suppressed,
    );
    try checkHeadlessCancellation(options.deps);

    if (cfg.auth_mode == .local and
        options.resume_target == null and startup.credential == null)
    {
        if (startup.credential_load_failure) |failure| {
            if (failure.err == error.GoogleSignInRequired) return error.GoogleSignInRequired;
            if (failure.source == .google_subscription and auth_runtime.isGoogleSessionDamagedError(failure.err)) {
                return error.GoogleSessionDamaged;
            }
            if (auth_runtime.preparationError(auth_runtime.classifyCredentialFailure(failure.source, failure.err))) |err| return err;
        }
        return missingCredentialResult(alloc, options, startup.provider, startup.credential_source_preference);
    }

    var presenter: ?ask_presentation.Runtime = null;
    scope.presenter = &presenter;
    var ctx = AskContext.init(alloc, cfg, options.deps, startup.workspace_root);
    scope.ctx = &ctx;
    ctx.use_process_interrupt_flag = options.deps.install_headless_interrupt;
    try ctx.checkCancellation();
    var worker_events_drained = false;
    ctx.workspace_access = startup.takeWorkspaceAccess();
    ctx.output_mode = options.output_mode;
    ctx.prompt_permissions = options.prompt_permissions;
    ctx.mcp_elicitation_capabilities = askElicitationCapabilities(
        options.output_mode,
        options.deps.stdin_is_tty(options.deps.stdin_ctx),
        options.deps.stderr_is_tty(options.deps.stderr_ctx),
    );
    ctx.command_timeout_ms = options.command_timeout_ms;
    ctx.model = startup.selected_model;
    ctx.provider = startup.provider;
    ctx.seed_provider = startup.seed_provider;
    ctx.seed_model = startup.seed_model;
    ctx.requested_resume = options.resume_target;
    ctx.agent_step_limit = startup.agent_step_limit;
    ctx.context_limits = startup.context_limits;
    ctx.context_limits.applyCommandLine(cfg.context_limit_overrides);
    ctx.toolbox_behind = config_runtime.tool_placement.behindToolbox(startup.tool_placement, cfg.tool_placement_overrides);
    ctx.turn_settings = worker_runtime.AgentTurnSettings.fromStartup(&startup);
    ctx.persisted_ultrafast_mode = startup.configured_ultrafast_mode;
    ctx.permission_mode = permission_mode;
    ctx.mode_id = mode_id;
    ctx.permission_rules = try takeCorePermissionRules(alloc, &startup);
    ctx.context_enabled = startup.context_enabled;
    ctx.workspace_capture = startup.workspace_capture;
    ctx.user_hooks = hooks_host.Runtime.init(std.heap.c_allocator, .{
        .enabled = startup.experimental_hooks,
        .home = io_mod.homeDir(),
        .workspace_root = ctx.workspace_root,
    }) catch |err| blk: {
        debug_trace.logf("hooks", "could not start hooks: {s}", .{@errorName(err)});
        break :blk null;
    };
    if (comptime !host_target.is_wasm) {
        if (startup.sandbox_execution) ctx.sandbox_policy = sandbox_policy.loadForProcess(alloc);
    }
    ctx.session.setConversationLanguageFromUserMessage(owned_prompt);
    if (options.save_session) {
        try ctx.checkCancellation();
        try options.deps.initialize_session_stores(&ctx);
        try ctx.checkCancellation();
        if (options.provider_override != null or config_runtime.providerEnvOverride() != null) {
            ctx.provider = startup.provider;
            ctx.model = startup.selected_model;
        }
        if (startup.model_source == .process_override) {
            ctx.model = startup.selected_model;
        } else if (ctx.requested_resume != null) {
            scope.owned_resumed_model = try alloc.dupe(u8, ctx.model);
            ctx.model = scope.owned_resumed_model.?;
        }
        if (startup.ultrafast_process_override) |ultrafast| ctx.turn_settings.ultrafast_mode = ultrafast;
        ctx.session.setConversationLanguageFromUserMessage(owned_prompt);
    }

    var run_values: session_codec.RunValues = .{ .durable_provider_model = startup.durable_provider_model };
    if (options.provider_override != null) {
        run_values.provider = .{ .value = ctx.provider, .source = .flag };
    } else if (config_runtime.providerEnvOverride() != null) {
        run_values.provider = .{ .value = ctx.provider, .source = .env };
    }
    if (startup.model_source == .process_override) {
        run_values.model = .{ .value = ctx.model, .source = .env };
    }
    if (options.model_override) |model| {
        ctx.model = model;
        run_values.model = .{ .value = model, .source = .flag };
    }
    if (options.effort_override) |effort| {
        ctx.turn_settings.effort = effort;
        run_values.effort = .{ .value = effort, .source = .flag };
    }
    if (options.fast_override) |fast| {
        ctx.turn_settings.fast_mode = fast;
        if (fast) ctx.turn_settings.ultrafast_mode = false;
        run_values.fast_mode = .{ .value = fast, .source = .flag };
    } else if (options.model_override != null and ctx.requested_resume == null and
        startup.fast_mode_source == .compiled_default)
    {
        ctx.turn_settings.fast_mode = false;
        run_values.fast_mode = .{ .value = false, .source = .flag };
    }
    if (options.ultrafast_override) |ultrafast| {
        ctx.turn_settings.ultrafast_mode = ultrafast;
        if (ultrafast) ctx.turn_settings.fast_mode = false;
        run_values.ultrafast_mode = .{ .value = ultrafast, .source = .flag };
    } else if (options.model_override != null and ctx.requested_resume == null and
        startup.ultrafast_mode_source == .compiled_default)
    {
        ctx.turn_settings.ultrafast_mode = false;
        run_values.ultrafast_mode = .{ .value = false, .source = .flag };
    }
    const run_choices = session_codec.runChoices(run_values);
    if (options.provider_order_override) |order| {
        ctx.turn_settings.provider_order = order;
    }
    if (options.provider_strict_override) |strict| {
        ctx.turn_settings.provider_strict = strict;
    }
    if (options.output_mode.isTerminal()) {
        presenter = try ask_presentation.Runtime.init(alloc, .{
            .model = ctx.model,
            .effort = if (ctx.turn_settings.effort.isDefault()) "" else ctx.turn_settings.effort.displayLabel(),
            .fast_mode = ctx.turn_settings.fast_mode,
            .ultrafast_mode = ctx.turn_settings.ultrafast_mode,
        }, options.output_mode == .terminal_no_color);
        presenter.?.command_rows = .{
            .registry = ctx.toolRegistry(),
            .workspace_root = ctx.workspace_root,
            .sessions = .{ .terminal_client = &ctx.terminal_client, .managed_executions = &ctx.managed_executions },
        };
        ctx.presenter = &presenter.?;
        if (presenter.?.themeNotice()) |text| {
            try presenter.?.pushNotice(.{ .topic = "theme", .tone = .warning, .body = text });
        }
    }

    var routed_credential: ?credentials.Credential = null;
    scope.routed_credential = &routed_credential;
    if (cfg.auth_mode == .host_managed) {
        ctx.api_key = "";
        ctx.gateway_team = null;
        ctx.credential_source = .host_managed;
        ctx.account_id = null;
        ctx.model_catalog_access = .host_managed;
    } else {
        const startup_matches_final_model = if (startup.credential) |credential|
            startup.provider.same_authority(ctx.provider) and model_provider.authorizesCredential(ctx.provider, credential.source)
        else
            false;
        const startup_credential_is_final = startup_matches_final_model and
            !credentials.sourceRefreshable(startup.credential.?.source);
        const credential: *const credentials.Credential = if (startup_credential_is_final)
            &startup.credential.?
        else routed: {
            const preferred_source = if (model_provider.authorizesCredential(ctx.provider, startup.credential_source_preference))
                startup.credential_source_preference
            else
                null;
            var routed_transport: oauth_transport.Cancellable = .{
                .inner = cfg.gateway_provider.oauth_transport,
                .cancel_flag = startupCancelFlag(options.deps, &never_interrupted),
                .cancel_until_sent = true,
            };
            routed_credential = try auth_runtime.prepareCredential(
                alloc,
                routed_transport.provider(),
                cfg.secret_store,
                ctx.provider,
                preferred_source,
            );
            if (routed_credential == null) {
                return missingCredentialResult(alloc, options, ctx.provider, preferred_source);
            }
            break :routed &routed_credential.?;
        };
        try ctx.checkCancellation();
        ctx.api_key = credential.token;
        ctx.gateway_team = credential.gatewayTeam();
        ctx.credential_source = credential.source;
        ctx.account_id = credential.accountId();
        ctx.model_catalog_access = credentials.catalogAccessForCredentialAndAccount(
            credential.source,
            credential.token,
            credential.gatewayTeam(),
            credential.accountId(),
        );
    }

    var token_pass_run: ?token_pass_check.Check = null;
    scope.token_pass_run = &token_pass_run;
    const token_pass_source: ?credentials.Source = if (comptime std_builtin.is_test)
        null
    else if (ctx.provider == .gateway and cfg.auth_mode != .host_managed)
        ctx.credential_source
    else
        null;
    if (token_pass_source) |source| {
        if (token_pass_check.name(alloc, source, ctx.api_key, ctx.account_id, ctx.gateway_team)) |named| {
            token_pass_run = .{
                .named = named,
                .home = io_mod.homeDir(),
                .use = if (options.save_session) .read_and_save else .read_only,
            };
            token_pass_run.?.begin(
                alloc,
                cfg.provider_set.select(.gateway).credits orelse gateway_provider.unavailable_credits_provider,
                .{ .credential = ctx.api_key, .credential_source = source, .tenant = ctx.gateway_team },
            );
            const nothing_chose_model = startup.model_source == .compiled_default and
                options.model_override == null and
                ctx.requested_resume == null and
                ctx.session.agent.history.items.len == 0;
            if (nothing_chose_model) token_pass_run.?.awaitAnswer(alloc, null);
            if (nothing_chose_model and !token_pass_run.?.has_pass and !token_pass_run.?.answered) {
                _ = resolveModelCapabilities(&ctx, alloc, ctx.model) catch |err| {
                    debug_trace.logf("token_pass", "catalog not loaded for the start model err={s}", .{@errorName(err)});
                };
                _ = token_pass_run.?.observeCatalog(alloc);
            }
            if (token_pass_run.?.has_pass and nothing_chose_model) {
                debug_trace.logf("token_pass", "start model={s}", .{token_pass.default_model});
                ctx.model = token_pass.default_model;
                if (options.fast_override == null) ctx.turn_settings.fast_mode = false;
                if (options.ultrafast_override == null) ctx.turn_settings.ultrafast_mode = false;
            }
        }
    }

    if (options.effort_override) |effort| {
        if (try chosenEffortRejection(&ctx, alloc, effort)) |message| {
            defer alloc.free(message);
            if (options.output_mode != .json) {
                try ctx.writeStderr("fx ask: ");
                try ctx.writeStderr(message);
                try ctx.writeStderr("\n");
            }
            return error.UnavailableReasoningEffort;
        }
    }
    if (run_choices.any()) if (ctx.v2) |v2| {
        ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.session_write_mutex.unlock(io_mod.getIo());
        try saveRunChoices(alloc, v2, run_choices);
    };
    if (run_choices.provider_not_kept) |not_kept| if (ctx.v2 != null) {
        const line = try not_kept.text(alloc);
        defer alloc.free(line);
        try ctx.writeStderr("fx ask: note: ");
        try ctx.writeStderr(line);
        try ctx.writeStderr("\n");
    };

    const restored_image_catalog = try ctx.session.snapshotImageCatalog(alloc, &.{});
    scope.restored_image_catalog = restored_image_catalog;
    const restored_image_bounds = try image_attachments.calculate_next_image_id(restored_image_catalog);

    const current_images = try types.dupeImageAttachmentSlice(alloc, options.images);
    scope.current_images = current_images;
    scope.delete_unreferenced_images = options.save_session;
    if (current_images.len > 0) {
        try ctx.checkCancellation();
        _ = std.math.add(
            usize,
            restored_image_bounds.next_id,
            current_images.len - 1,
        ) catch return failPromptRunResult(error.ImageIdOverflow);
        for (current_images, 0..) |*image, index| image.id = restored_image_bounds.next_id + index;
        try ctx.captureImageAttachments(current_images);
        try ctx.checkCancellation();
    }

    const authorized_image_catalog = try ctx.session.snapshotImageCatalog(alloc, current_images);
    scope.authorized_image_catalog = authorized_image_catalog;

    try ctx.checkCancellation();
    ctx.loaded_skills = try options.deps.load_skills(
        alloc,
        startup.workspace_root,
        cfg.skill_root_policy,
    );
    const loaded_skills = &ctx.loaded_skills;
    try ctx.checkCancellation();
    skill_runtime.traceDiagnostics("ask_startup", loaded_skills.diagnostics);
    ctx.skills_dir = loaded_skills.dir;
    loaded_skills.dir = &.{};
    if (startup.context_enabled) {
        try ctx.checkCancellation();
        var instructions: runtime_user_hooks.InstructionFilterState = .{ .lifecycle = ctx.lifecycleContext() };
        ctx.context_snapshot = try ctx.deps.context_registry.gatherDefaultSnapshot(alloc, .{
            .workspace_root = startup.workspace_root,
            .access_scope = ctx.workspace_access.scope(ctx.workspace_root),
            .context_limits = ctx.context_limits,
            .instruction_filter = instructions.filter(),
        });
        try ctx.checkCancellation();
        for (ctx.context_snapshot.notices) |notice| try pushContextNotice(@ptrCast(&ctx), notice);
    }

    try ctx.checkCancellation();
    if (options.deps.load_mcp_host) |load_host| {
        ctx.mcp_host = try load_host(alloc, startup.workspace_root, ctx.toolRegistry(), .{ .questions = ctx.mcp_elicitation_capabilities });
        if (ctx.mcp_host) |h| try reportUnapprovedMcpServers(&ctx, h);
    }
    try ctx.checkCancellation();
    const session_child_capability = ctx.sessionChildCapability();
    var tool_projection = try buildAskGatewayToolProjection(alloc, ctx.cfg.mode_registry, options.deps.tool_set, ctx.mode_id, .{
        .permission_mode = ctx.permission_mode,
        .permission_rules = ctx.permission_rules,
        .subagent_available = ctx.subagent_host != null,
        .behind_toolbox = ctx.toolbox_behind.slice(),
    }, session_child_capability != null, ctx.sandbox_policy != null);
    scope.tool_projection = &tool_projection;

    const context_history = try ctx.session.snapshotHistory(alloc);
    scope.context_history = context_history;
    ctx.active_turn_id = debug_trace.nextTurnId();
    ctx.user_turn_id = ctx.active_turn_id;

    const job: worker_runtime.QueuedPrompt = .{
        .turn_id = ctx.active_turn_id,
        .author = .user,
        .prompt = owned_prompt,
        .images = current_images,
        .authorized_image_catalog = authorized_image_catalog,
        .model = @constCast(ctx.model),
        .api_key = @constCast(ctx.api_key),
        .gateway_team = if (ctx.gateway_team) |team| @constCast(team) else null,
        .credential_source = ctx.credential_source,
        .account_id = if (ctx.account_id) |account_id| @constCast(account_id) else null,
        .provider = ctx.provider,
        .permission_mode = ctx.permission_mode,
        .history = context_history,
        .unversioned_history_count = ctx.session.unversionedHistoryEnd(),
        .grants = &.{},
        .context_snapshot = ctx.context_snapshot,
        .stale_shell_handles = ctx.session.takeStaleShellHandles(),
        .agent_settings = ctx.turn_settings,
    };

    const deps = agentRuntimeDeps(&ctx);
    const semantic_presentation = if (ctx.presenter) |value| value.semanticSink() else null;
    try ctx.checkCancellation();
    const title_task = maybeStartAskTitleTask(
        &ctx,
        startup.session_title_generation,
        owned_prompt,
        options.save_session and ctx.requested_resume == null,
    );
    scope.title_task = title_task;
    var toolbox_arena_state = std.heap.ArenaAllocator.init(alloc);
    scope.toolbox_arena_state = &toolbox_arena_state;
    const toolbox_mcp_servers = try toolboxMcpServerNames(toolbox_arena_state.allocator(), &ctx);
    const turn_config: agent_runtime.Config = .{
        .system_prompt = cfg.prompt_policy.system_prompt,
        .model_prompt_overlay = cfg.prompt_policy.modelPromptOverlay(ctx.model),
        .skill_catalog = .{ .skills = loaded_skills.skills, .diagnostics = loaded_skills.diagnostics },
        .toolbox_mcp_servers = toolbox_mcp_servers,
        .toolbox_behind = tool_projection.toolbox_builtins,
        .gateway_retry_count = cfg.gateway_retry_count,
        .gateway_chat_url = cfg.gateway_chat_url,
        .advertised_tool_names = tool_projection.advertised_names,
        .advertised_functions = tool_projection.advertised_functions,
        .provider_capabilities = cfg.provider_set.select(ctx.provider).capabilities,
        .custom_tool_guidance = tool_projection.custom_guidance,
        .agent_step_limit = startup.agent_step_limit,
        .max_tool_result_bytes = ctx.turn_settings.max_tool_result_bytes,
        .auto_compact_percent = ctx.turn_settings.auto_compact_percent,
        .cancel_flag = ctx.cancelFlag(),
        .recovery_retry_budget_ms = recovery_policy.retryBudgetFromValue(io_mod.getenv("FX_TEST_RECOVERY_RETRY_BUDGET_MS")),
        .recovery_retry_budget_exhausted = &ctx.retry_budget_exhausted,
        .fast_mode = ctx.turn_settings.fast_mode,
        .ultrafast_mode = ctx.turn_settings.ultrafast_mode,
        .effort = ctx.turn_settings.effort,
        .provider_order = if (ctx.provider == .gateway) ctx.turn_settings.provider_order else &.{},
        .provider_strict = ctx.provider == .gateway and ctx.turn_settings.provider_strict,
        .first_call_tool_choice = ctx.turn_settings.first_call_tool_choice,
        .workspace_root = ctx.workspace_root,
        .access_scope = ctx.workspace_access.scope(ctx.workspace_root),
        .context_limits = ctx.context_limits,
        .session_child_capability = session_child_capability,
        .ephemeral_command_replay = if (session_child_capability == null)
            &ctx.ephemeral_command_replay
        else
            null,
    };
    if (options.output_mode.streamsEvents()) {
        const line = try renderTurnStartEventJson(
            alloc,
            ctx.activeSessionId() orelse "",
            ctx.model,
            ctx.provider.label(),
        );
        defer alloc.free(line);
        try ctx.emitStreamEventLine(line);
    }
    if (try runAskTurn(&ctx, alloc, options, &deps, semantic_presentation, turn_config, job, false)) |early| return early;
    while (ctx.subagent_host) |tree| {
        try stopTreeOnTerminalHangUp(&ctx, tree, .none);
        if (ctx.retry_budget_exhausted) {
            tree.closeTree();
            break;
        }
        switch (tree.awaitMailOrQuiet(&ctx.worker, ctx.cancelFlag())) {
            .quiet, .stopped => break,
            .mail => {},
            .approvals_unanswered => {
                const refused = tree.refuseUnansweredApprovals();
                if (refused == 0) {
                    debug_trace.eventf("mailbox", "approvals_refusal_empty", .{}, "reason=nothing_refused", .{});
                    if (ctx.cancelFlag().load(.seq_cst)) break;
                    _ = ctx.worker.waitForPostOrNudgeTimeout(subagent_tool_host.Runtime.cancel_poll);
                }
                continue;
            },
        }
        const turn_id = debug_trace.nextTurnId();
        const next = ctx.worker.takeQueuedPromptForTurn(std.heap.c_allocator, turn_id) orelse continue;
        defer worker_runtime.freeQueuedPrompt(std.heap.c_allocator, next);
        var turn_marked = true;
        defer if (turn_marked) ctx.worker.finishProcessing();
        try ctx.checkCancellation();
        const history = try ctx.session.snapshotHistory(alloc);
        defer types.freeHistoryTurnSlice(alloc, history);
        const image_catalog = try ctx.session.snapshotImageCatalog(alloc, &.{});
        defer types.freeImageAttachmentSlice(alloc, image_catalog);
        ctx.active_turn_id = turn_id;
        var follow = job;
        follow.turn_id = ctx.active_turn_id;
        follow.prompt = next.prompt;
        follow.author = next.author;
        follow.delivery = .continuation;
        follow.images = &.{};
        follow.authorized_image_catalog = image_catalog;
        follow.history = history;
        follow.unversioned_history_count = ctx.session.unversionedHistoryEnd();
        try stopTreeOnTerminalHangUp(&ctx, tree, .dropped);
        debug_trace.eventf("mailbox", "ask_next_turn", .{ .turn_id = ctx.active_turn_id }, "author={s}", .{@tagName(next.author)});
        turn_marked = false;
        if (try runAskTurn(&ctx, alloc, options, &deps, semantic_presentation, turn_config, follow, true)) |early| return early;
    }
    worker_events_drained = true;
    if (ctx.presenter) |value| try value.finish();
    if (ctx.output_mode.streamsEvents() and !ctx.processInterruptRequested()) {
        try flushUnclosedStreamToolEnds(&ctx, .failed, null);
    }

    return takePromptRunResult(&ctx, alloc);
}

const QueuedPromptAtHangUp = enum { none, dropped };

fn stopTreeOnTerminalHangUp(ctx: *AskContext, tree: anytype, queued_prompt: QueuedPromptAtHangUp) error{TerminalHungUp}!void {
    if (!ctx.mcp_terminal_hung_up.load(.acquire)) return;
    tree.closeTree();
    debug_trace.logf("cli_ask", "terminal hung up: closed the subagent tree, queued_prompt_dropped={} reason=terminal_hung_up", .{queued_prompt == .dropped});
    return error.TerminalHungUp;
}

fn runAskTurn(
    ctx: *AskContext,
    alloc: Allocator,
    options: RunOptions,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    config: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
    marked: bool,
) !?PromptRunResult {
    const processing = marked or (ctx.subagent_host != null and ctx.worker.beginDirectProcessing(job.turn_id));
    defer if (processing) ctx.worker.finishProcessing();
    ctx.retry_budget_exhausted = false;
    const processed = options.deps.process_queued_prompt(&ctx.session.agent, deps, semantic_presentation, ctx.lifecycleContext(), config, job);
    ctx.takeTurnUsage();
    processed catch |err| switch (err) {
        error.NonInteractivePermissionRequired => {
            if (ctx.output_mode.streamsEvents() and !ctx.processInterruptRequested()) {
                try flushUnclosedStreamToolEnds(ctx, .denied, "NonInteractivePermissionRequired");
            }
            var result = try takePromptRunResult(ctx, alloc);
            result.exit_code = 1;
            result.error_code = "NonInteractivePermissionRequired";
            return result;
        },
        else => {
            if (err == error.TerminalHungUp or
                err == error.TerminalInputClosed or
                err == error.OutputReaderGone or
                err == error.OutputWriteFailed)
            {
                return err;
            }
            if (ctx.output_mode.streamsEvents() and !ctx.processInterruptRequested()) {
                try flushUnclosedStreamToolEnds(ctx, .failed, @errorName(err));
            }
            if (!options.output_mode.capturesJson()) return err;
            var failed_result = try takePromptRunResult(ctx, alloc);
            failed_result.exit_code = 1;
            failed_result.error_code = @errorName(err);
            return failed_result;
        },
    };
    return null;
}

fn maybeStartAskTitleTask(
    ctx: *AskContext,
    setting_enabled: bool,
    prompt: []const u8,
    fresh_session: bool,
) ?*session_title_generation.Task {
    if (comptime @import("builtin").is_test) return null;
    if (comptime @import("builtin").target.os.tag == .wasi) return null;
    if (!setting_enabled or !fresh_session) return null;
    if (ctx.session.agent.history.items.len != 0) return null;
    const session_id = ctx.activeSessionId() orelse return null;
    const bundle = ctx.cfg.provider_set.select(ctx.provider);
    const provider_title_model = bundle.title_model orelse return null;
    const title_model = if (ctx.provider == .gateway) title: {
        _ = resolveModelCapabilities(ctx, ctx.alloc, ctx.model) catch |err| {
            debug_trace.logf("token_pass", "catalog not loaded for the title model err={s}", .{@errorName(err)});
        };
        break :title token_pass_team.modelForSideCall(.title, ctx.model, provider_title_model);
    } else provider_title_model;
    const agent_stream = bundle.agent_stream orelse return null;
    const excerpt = session_title_generation.promptExcerpt(prompt) orelse return null;
    if (ctx.credential_source != .host_managed and ctx.credential_source != .configured and ctx.api_key.len == 0) return null;
    const task = session_title_generation.Task.create(.{
        .session_id = session_id,
        .model = title_model,
        .prompt_excerpt = excerpt,
        .api_key = if (ctx.api_key.len > 0) ctx.api_key else null,
        .gateway_team = ctx.gateway_team,
        .account_id = ctx.account_id,
        .credential_source = ctx.credential_source,
        .reads_shared_sign_in = true,
        .stream_provider = agent_stream,
        .gateway_routing = .on(ctx.provider, ctx.turn_settings.provider_order, ctx.turn_settings.provider_strict),
    }) catch return null;
    task.spawn() catch |err| {
        debug_trace.logf("session", "event=title_generation result=unavailable reason=spawn err={s}", .{@errorName(err)});
        task.destroy();
        return null;
    };
    return task;
}

const title_exit_grace_ms: u32 = 0;

fn completeAskTitleTask(ctx: *AskContext, task: *session_title_generation.Task) void {
    defer task.destroy();
    task.joinOrCancel(ctx.cancelFlag(), title_exit_grace_ms);
    const title = task.takeTitle() orelse return;
    defer std.heap.c_allocator.free(title);
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    if (ctx.v2) |v2| {
        if (!std.mem.eql(u8, v2.id(), task.session_id)) {
            debug_trace.logf("session", "event=title_generation_apply result=dropped reason=session_changed session={s}", .{task.session_id});
            return;
        }
        const installed = v2.installGeneratedTitle(ctx.session.agent.history.items, title) catch |err| {
            debug_trace.logf("session", "event=title_generation_apply result=failed session={s} err={s}", .{ task.session_id, @errorName(err) });
            return;
        };
        if (installed) debug_trace.logf("session", "event=title_generation_apply result=installed session={s}", .{task.session_id});
    }
}

fn writeShellSnapshotNotice(ctx: *AskContext) void {
    var buffer: [shell_snapshot.max_notice_bytes]u8 = undefined;
    const notice = shell_snapshot.processOwner().takeUiNotice(&buffer) orelse return;
    if (ctx.presenter) |presenter| {
        presenter.pushNotice(.{ .topic = "startup", .tone = .warning, .body = notice }) catch return;
        return;
    }
    ctx.writeStderr("fx ask: warning: ") catch return;
    ctx.writeStderr(notice) catch return;
    ctx.writeStderr("\n") catch return;
}

fn writeShellRunNotice(ctx: *AskContext, memory: types.ToolResultMemory) void {
    if (ctx.output_mode != .raw and ctx.output_mode != .quiet) return;
    const notice = memory.notice orelse return;
    var lines = std.mem.splitScalar(u8, notice, '\n');
    while (lines.next()) |line| {
        const safe_line = ctx.alloc.print("{f}", .{text_utils.terminalSafe(line)}) catch return;
        defer ctx.alloc.free(safe_line);
        ctx.writeStderr(safe_line) catch return;
        ctx.writeStderr("\n") catch return;
    }
}

fn takePromptRunResult(ctx: *AskContext, alloc: Allocator) !PromptRunResult {
    writeShellSnapshotNotice(ctx);
    const assistant_output = try alloc.dupe(u8, ctx.assistant_output.items);
    errdefer alloc.free(assistant_output);
    const final_output: []u8 = if (ctx.final_output.items.len > 0)
        try alloc.dupe(u8, ctx.final_output.items)
    else
        @constCast(&.{});
    errdefer if (final_output.len > 0) alloc.free(final_output);
    const final_source: []u8 = if (ctx.final_source.items.len > 0)
        try alloc.dupe(u8, ctx.final_source.items)
    else
        @constCast(&.{});
    errdefer if (final_source.len > 0) alloc.free(final_source);
    const model = try alloc.dupe(u8, ctx.model);
    errdefer alloc.free(model);
    const resolved_provider: []u8 = if (ctx.resolved_provider) |provider|
        try alloc.dupe(u8, provider)
    else
        @constCast(&.{});
    errdefer if (resolved_provider.len > 0) alloc.free(resolved_provider);
    const served_name: []u8 = if (ctx.served_model) |kept|
        try alloc.dupe(u8, kept)
    else
        @constCast(&.{});
    errdefer if (served_name.len > 0) alloc.free(served_name);
    const session_id = if (ctx.v2) |v2|
        try alloc.dupe(u8, if (v2.saved()) v2.id() else "")
    else
        try alloc.dupe(u8, "");
    errdefer if (session_id.len > 0) alloc.free(session_id);
    const subagents = try takeSubagentUsage(ctx, alloc);
    errdefer subagent_usage.freeEntries(alloc, subagents);

    const notices = try dupeJsonNotices(alloc, ctx.notice_log.items.items);
    errdefer {
        freeJsonNoticeTexts(alloc, notices);
        if (notices.len > 0) alloc.free(notices);
    }

    const tool_calls = try takeToolCallRecords(ctx, alloc);

    return .{
        .exit_code = if (ctx.failed) 1 else 0,
        .assistant_output = assistant_output,
        .has_model_output = ctx.has_model_output,
        .final_output = final_output,
        .final_source = final_source,
        .notices = notices,
        .notices_dropped = ctx.notice_log.dropped,
        .interrupted = ctx.processInterruptRequested(),
        .output_write_failed = ctx.output_write_failed,
        .output_reader_gone = ctx.output_reader_gone,
        .output_terminal_hung_up = ctx.output_terminal_hung_up,
        .mcp_terminal_hung_up = ctx.mcp_terminal_hung_up.load(.acquire),
        .model = model,
        .resolved_provider = resolved_provider,
        .served_model = served_name,
        .session_id = session_id,
        .tool_calls = tool_calls,
        .step_count = ctx.step_count,
        .error_code = ctx.typed_error_code,
        .auth_failure = ctx.auth_failure,
        .recovery = ctx.last_recovery_status,
        .usage = ctx.usage_total,
        .subagents = subagents,
    };
}

fn takeSubagentUsage(ctx: *AskContext, alloc: Allocator) ![]subagent_usage.Entry {
    const tree = ctx.subagent_host orelse return &.{};
    return tree.usageSnapshot(alloc);
}

fn takeToolCallRecords(ctx: *AskContext, alloc: Allocator) ![]ToolCallRecord {
    ctx.tool_call_records_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_records_mutex.unlock(io_mod.getIo());
    const owned = if (ctx.tool_call_records.items.len > 0)
        try alloc.dupe(ToolCallRecord, ctx.tool_call_records.items)
    else
        @as([]ToolCallRecord, &.{});
    if (owned.len > 0) ctx.tool_call_records.clearRetainingCapacity();
    return owned;
}

fn agentRuntimeDeps(ctx: *AskContext) agent_runtime.AgentRuntimeDeps {
    return .{
        .ctx = @ptrCast(ctx),
        .agent_stream_provider = ctx.agentStreamProvider(),
        .render_assistant_text = ctx.output_mode.isTerminal(),
        .tool_registry = ctx.toolRegistry(),
        .context_registry = ctx.deps.context_registry,
        .context_enabled = ctx.context_enabled,
        .image_folder_rules = true,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeSteeringBoundary,
        .release_agent_terminal_lease = releaseAgentTerminalLease,
        .append_runtime_context = appendRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call_texts = validateToolCallTexts,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .resolve_unselected_mcp_tool = resolveUnselectedMcpTool,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermissionOutcomeWithRequest,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermissionOutcomeForRuntime,
        .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
        .resolve_command_placement = resolveCommandPlacement,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolActionCompleted,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .execute_tool_call = executeToolCallAuthorized,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .propagate_history_turn = propagateHistoryTurn,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .append_turn_piece = if (ctx.v2 != null) appendTurnPiece else null,
        .save_recovery_record = if (ctx.v2 != null) saveRecoveryRecord else null,
        .cancel_intent = if (ctx.v2 != null) ctx.cancelIntent() else null,
        .session_log_turns = ctx.v2 != null,
        .save_route_recovery_status = if (ctx.v2 != null) saveRouteRecoveryStatus else null,
        .record_usage = if (ctx.v2 != null) recordUsage else null,
        .save_prompt_images = if (ctx.v2 != null) savePromptImages else null,
        .start_workspace_capture = if (ctx.workspaceCaptureContext() != null) startWorkspaceCapture else null,
        .reach_workspace = if (ctx.workspaceCaptureContext() != null) reachWorkspace else null,
        .propagate_grant = propagateGrant,
        .push_event = pushEvent,
        .push_text = pushText,
        .push_tool_lifecycle = pushToolLifecycle,
        .push_diff_block = pushDiffBlock,
        .push_system_notice = pushSystemNotice,
        .push_hook_notice = pushHookNotice,
        .push_context_notice = pushContextNotice,
        .push_session_notice = pushSessionNotice,
        .push_route_recovery_status = pushRouteRecoveryStatus,
        .begin_route_recovery_request = beginRouteRecoveryRequest,
        .push_command_output_complete = pushCommandOutputComplete,
        .push_http_error = pushHttpError,
        .refresh_gateway_credential = refreshGatewayCredential,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .model_catalog_failure = modelCatalogFailure,
        .format_tool_execution_error = formatToolExecutionError,
        .record_tool_call_rejected = recordToolCallRejected,
        .record_tool_call_failed = recordToolCallFailed,
    };
}

fn modelCatalogFailure(raw_ctx: *anyopaque) ?model_catalog.FailureCategory {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.capability_resolver.downFailure();
}

fn releaseAgentTerminalLease(raw_ctx: *anyopaque, session_id: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.release_agent_terminal_lease(ctx.toolContext(), session_id);
}

fn refreshGatewayCredential(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    source: credentials.Source,
    mode: auth_runtime.CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?agent_runtime.RefreshedGatewayCredential {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (mode == .if_needed and auth_runtime.requestPathCredentialVerifiedRecently(source)) {
        debug_trace.logf("auth", "credential refresh skipped source={t} reason=verified_recently", .{source});
        return null;
    }
    var transport: oauth_transport.Cancellable = .{
        .inner = ctx.cfg.gateway_provider.oauth_transport,
        .cancel_flag = ctx.cancelFlag(),
        .cancel_until_sent = true,
    };
    var refreshed = (try auth_runtime.refreshCredentialForAccount(
        transport.provider(),
        ctx.alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    )) orelse return null;
    defer refreshed.deinit(ctx.alloc);
    return .{ .token = try adoptRefreshedAskCredential(ctx, alloc, &refreshed) };
}

fn adoptRefreshedAskCredential(
    ctx: *AskContext,
    worker_alloc: Allocator,
    refreshed: *credentials.Credential,
) ![]u8 {
    ctx.credential_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.credential_mutex.unlock(io_mod.getIo());
    if (ctx.credential_source != refreshed.source) return error.CredentialAuthorityChanged;
    if (!optionalCredentialFieldEqual(ctx.account_id, refreshed.accountId()) or
        !optionalCredentialFieldEqual(ctx.gateway_team, refreshed.gatewayTeam()))
    {
        return error.CredentialAuthorityChanged;
    }

    const worker_token = try worker_alloc.dupe(u8, refreshed.token);
    errdefer secret.zeroAndFree(worker_alloc, worker_token);
    if (ctx.refreshed_credential) |*current| current.deinit(ctx.alloc);
    ctx.refreshed_credential = refreshed.*;
    refreshed.token = &.{};
    refreshed.account_id = null;
    refreshed.team_id = null;
    refreshed.team_slug = null;

    const current = &ctx.refreshed_credential.?;
    ctx.api_key = current.token;
    ctx.credential_source = current.source;
    ctx.account_id = current.accountId();
    ctx.gateway_team = current.gatewayTeam();
    ctx.model_catalog_access = credentials.catalogAccessForCredentialAndAccount(
        current.source,
        current.token,
        current.gatewayTeam(),
        current.accountId(),
    );
    return worker_token;
}

fn optionalCredentialFieldEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn resolveModelCapabilities(raw_ctx: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const bundle = ctx.cfg.provider_set.select(ctx.provider);
    const catalog = bundle.model_catalog orelse return bundle.fallbackModelCapabilities(model);
    return ctx.capability_resolver.resolveWithin(
        ctx.alloc,
        catalog,
        .{
            .access = ctx.model_catalog_access,
            .endpoint = ctx.cfg.gateway_models_path,
            .cancel_flag = ctx.cancelFlag(),
        },
        model,
        bundle.fallbackModelCapabilities(model),
        gateway_provider.catalog_connect_wait_ms,
    );
}

fn saveRunChoices(alloc: Allocator, v2: *session_adapter.Session, choices: session_codec.RunChoices) !void {
    var current = try v2.currentPreferences(alloc);
    defer current.deinit(alloc);
    try v2.setPreferences(current.withRunChoices(choices));
}

fn chosenEffortRejection(ctx: *AskContext, alloc: Allocator, effort: types.ReasoningEffort) !?[]u8 {
    if (effort.isDefault()) return null;
    const capabilities = resolveModelCapabilities(ctx, alloc, ctx.model) catch return null;
    return switch (try model_capabilities.effortVerdict(alloc, capabilities, ctx.capability_resolver.state != .failed, effort, ctx.model)) {
        .listed, .catalog_unread => null,
        .unlisted => |reason| reason,
    };
}

fn availableModelCapabilities(raw_ctx: *anyopaque, model: []const u8) model_capabilities.Capabilities {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.capability_resolver.available(
        model,
        ctx.cfg.provider_set.select(ctx.provider).fallbackModelCapabilities(model),
    );
}

fn resolveModelOverride(raw_ctx: ?*anyopaque, alloc: Allocator, raw_model: []const u8) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx.?));
    const bundle = ctx.cfg.provider_set.select(ctx.provider);
    if (!bundle.capabilities.authoritative_model_catalog) return .no_catalog;
    const catalog_provider = bundle.model_catalog orelse return .no_catalog;
    _ = ctx.capability_resolver.resolveWithin(
        ctx.alloc,
        catalog_provider,
        .{
            .access = ctx.model_catalog_access,
            .endpoint = ctx.cfg.gateway_models_path,
            .cancel_flag = ctx.cancelFlag(),
        },
        raw_model,
        bundle.fallbackModelCapabilities(raw_model),
        gateway_provider.catalog_connect_wait_ms,
    ) catch return .no_catalog;
    const entries = ctx.capability_resolver.catalogEntries() orelse return .no_catalog;
    var ids = try model_catalog.projectModelIds(alloc, entries);
    defer {
        for (ids.items) |id| alloc.free(id);
        ids.deinit(alloc);
    }
    return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
}

fn finalizeTurn(raw_ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
    std.debug.assert(turn_id != 0);
    _ = disposition;
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (outcome == .failed or outcome == .paused) {
        ctx.failed = true;
    }
    if (outcome == .completed) discard_restarted_json_preview(ctx);
}

fn takeSteeringBoundary(
    raw_ctx: *anyopaque,
    arena: Allocator,
    turn_id: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (kind == .cancelled) return .interrupt;
    return ctx.worker.takeSteeringBoundaryInto(std.heap.c_allocator, arena, turn_id, kind);
}

fn appendRuntimeContext(raw_ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.deps.context_registry.appendDefaultTransient(.{
        .workspace_root = ctx.workspace_root,
        .access_scope = ctx.workspace_access.scope(ctx.workspace_root),
        .interactive = false,
        .permission_mode = ctx.permission_mode,
        .model = model,
        .subagents = if (ctx.subagent_host) |team_host| try team_host.teamNote(arena, ctx.active_turn_id) else null,
    }, arena, messages);
}

fn appendStaticContext(raw_ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.deps.context_registry.appendDefaultStatic(.{
        .project_context = ctx.modelVisibleProjectContext(),
    }, arena, messages);
}

fn toolboxMcpServerNames(arena: Allocator, ctx: *AskContext) ![]const []const u8 {
    const live_host = ctx.mcp_host orelse return &.{};
    return live_host.catalog.serverNames(arena);
}

fn snapshotMcpDefinition(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.snapshotMcpDefinition(ctx.toolContext(), arena, name, known);
}

fn resolveUnselectedMcpTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.resolveUnselectedMcpTool(ctx.toolContext(), arena, name);
}

fn validateToolCallTexts(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try ctx.cfg.mode_registry.toolPolicyDeniedJson(arena, ctx.deps.tool_set, ctx.mode_id, call.name)) |reason| {
        return .{ .result = .{ .failure = reason } };
    }
    return tool_runtime.validateToolCallTexts(ctx.toolContext(), arena, call);
}

fn checkToolAvailability(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.checkToolAvailability(ctx.toolContext(), arena, call);
}

fn cliAdmissionContext(
    ctx: *AskContext,
    advertised_dynamic_tool_names: []const []const u8,
    review_turn: ?permission_auto_classifier.ReviewTurnContext,
) tool_runtime.Context {
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        ctx.toolContext(),
        advertised_dynamic_tool_names,
    );
    tool_ctx.permission_review_turn = review_turn;
    const hung_up_prompt = cliPermissionPromptHungUp(ctx.output_mode, ctx.prompt_permissions, std.Io.File.stdin().handle);
    if (cliContextPermissionPromptAllowed(ctx) or hung_up_prompt) {
        tool_ctx.permission_prompter = .{
            .context = @ptrCast(ctx),
            .request_fn = requestCliPermission,
        };
    }
    return tool_ctx;
}

fn requestPreparedFileMutationPermissionOutcomeForRuntime(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = cliAdmissionContext(ctx, advertised_dynamic_tool_names, review_turn);
    return finishCliPermissionOutcome(
        ctx,
        tool_ctx,
        arena,
        call,
        permission_mode,
        try tool_admission.requestPreparedFileMutationPermissionOutcome(
            tool_ctx.admissionInputWithLiveAuthority(live_authority),
            arena,
            call,
            prepared,
            permission_mode,
            local_grants,
        ),
    );
}

fn requestToolPermissionOutcomeWithRequest(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = cliAdmissionContext(ctx, advertised_dynamic_tool_names, review_turn);
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    return finishCliPermissionOutcome(
        ctx,
        tool_ctx,
        arena,
        call,
        permission_mode,
        if (revalidation) |request| switch (request) {
            .action => |action| try tool_admission.revalidateLiveActionPermissionOutcome(
                tool_ctx.admissionInputWithLiveAuthority(live_authority),
                arena,
                call,
                permission_mode,
                local_grants,
                action.authority,
                action.human_approval,
            ),
        } else try tool_admission.requestPermissionOutcome(
            tool_ctx.admissionInputWithLiveAuthority(live_authority),
            arena,
            call,
            permission_mode,
            local_grants,
        ),
    );
}

inline fn failPermissionOutcome(err: anytype) @TypeOf(err)!command_admission.PermissionOutcome {
    return @errorCast(failPermissionOutcomeDynamic(err));
}

noinline fn failPermissionOutcomeDynamic(err: anyerror) anyerror!command_admission.PermissionOutcome {
    return err;
}

fn finishCliPermissionOutcome(
    ctx: *AskContext,
    tool_ctx: tool_runtime.Context,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    outcome: command_admission.PermissionOutcome,
) !command_admission.PermissionOutcome {
    if (outcome.decision != .permission_required) return outcome;
    const label = try tool_presentation.formatPlainAction(arena, .{
        .tool_registry = tool_ctx.tool_registry,
        .call = call,
        .workspace_root = tool_ctx.workspace_root,
    });
    switch (outcome.requirement orelse .approval_required) {
        .configured_rule => try writeBlockedActionGuidance(
            ctx,
            "fx ask: permission required by configured rule",
            label,
            "noninteractive_permission_prompt_unavailable",
            "fx ask: rerun in the interactive shell to approve this action, or add a narrow matching permission rule before retrying\n",
        ),
        .approval_required => try writeBlockedActionGuidance(
            ctx,
            "fx ask: permission required for tool execution in noninteractive mode",
            label,
            "noninteractive_permission_prompt_unavailable",
            if (permission_mode == .auto)
                "fx ask: human approval is required for this action; use the interactive shell to approve it, or add a narrow matching permission rule\n"
            else
                "fx ask: rerun with --auto to review this exact action automatically, or use the interactive shell to approve it\n",
        ),
    }
    try recordToolCallRejected(
        @ptrCast(ctx),
        arena,
        call,
        "Permission required",
        null,
        null,
    );
    return failPermissionOutcome(error.NonInteractivePermissionRequired);
}

const TestReviewTurn = struct {
    tool_calls: [1]ToolCall,
    root_messages: [1][]const u8,

    fn init(root_text: []const u8, call: ToolCall) TestReviewTurn {
        return .{
            .tool_calls = .{call},
            .root_messages = .{root_text},
        };
    }

    fn context(self: *const TestReviewTurn) permission_auto_classifier.ReviewTurnContext {
        return .{
            .model = "openai/gpt-5",
            .pending_assistant = .{ .role = .assistant, .tool_calls = &self.tool_calls },
            .target_call_id = self.tool_calls[0].id,
            .origin = .root,
            .trusted_root_context = self.root_messages[0],
        };
    }
};

fn writeBlockedActionGuidance(
    ctx: *AskContext,
    headline: []const u8,
    label: []const u8,
    reason: []const u8,
    hint: []const u8,
) !void {
    if (ctx.presenter) |presenter| {
        const body = try ctx.alloc.print("{s}\nfx ask: blocked action: {s}\nfx ask: reason={s}\n{s}", .{ headline, label, reason, std.mem.trimEnd(u8, hint, "\n") });
        defer ctx.alloc.free(body);
        return presenter.pushNotice(.{ .topic = "permission", .tone = .warning, .body = body });
    }
    try ctx.writeLine(headline);
    try ctx.writeStderr("fx ask: blocked action: ");
    try ctx.writeStderr(label);
    try ctx.writeStderr("\nfx ask: reason=");
    try ctx.writeStderr(reason);
    try ctx.writeStderr("\n");
    try ctx.writeStderr(hint);
}

fn requestCliPermission(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    _: ToolCall,
    _: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return switch (try promptCliPermissionApproval(ctx, request.label)) {
        .approve => permission_request.OwnedPermissionResponse.init(alloc, .once, null),
        .deny => permission_request.OwnedPermissionResponse.init(alloc, .deny, null),
        .unavailable => error.PermissionPromptUnavailable,
    };
}

fn promptCliPermissionApproval(
    ctx: *AskContext,
    label: []const u8,
) !PermissionApprovalPromptResult {
    if (cliPermissionPromptHungUp(ctx.output_mode, ctx.prompt_permissions, std.Io.File.stdin().handle)) return error.TerminalHungUp;
    if (!cliContextPermissionPromptAllowed(ctx)) return .unavailable;
    ctx.cli_prompt_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.cli_prompt_mutex.unlock(io_mod.getIo());
    const outside = ctx.presenter != null and (std.Io.File.stdin().isTty(io_mod.getIo()) catch false);
    if (outside) try ctx.presenter.?.beginOutsidePrompt();
    defer if (outside) ctx.presenter.?.endOutsidePrompt();
    return try ctx.deps.permission_approval_prompt(
        ctx.deps.permission_approval_prompt_ctx,
        ctx.deps.stderr_ctx,
        ctx.deps.write_stderr,
        label,
        ctx,
        notifyAskPermissionAttention,
    );
}

fn notifyAskPermissionAttention(raw: ?*anyopaque) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    ctx.dispatchAttentionRequired(.permission);
}

fn cliPermissionPromptAllowed(
    output_mode: OutputMode,
    prompt_permissions: bool,
    stdin_is_tty: bool,
) bool {
    return switch (output_mode) {
        .raw, .terminal, .terminal_no_color => true,
        .json, .stream_events, .quiet => prompt_permissions and stdin_is_tty,
    };
}

fn cliPermissionPromptHungUp(output_mode: OutputMode, prompt_permissions: bool, stdin_fd: std.posix.fd_t) bool {
    return cliPermissionPromptAllowed(output_mode, prompt_permissions, true) and terminal_hangup.terminalHungUp(stdin_fd);
}

fn cliContextPermissionPromptAllowed(ctx: *const AskContext) bool {
    return cliPermissionPromptAllowed(
        ctx.output_mode,
        ctx.prompt_permissions,
        ctx.deps.stdin_is_tty(ctx.deps.stdin_ctx),
    );
}

fn describeToolAction(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .workspace_root = ctx.workspace_root,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
        .command_placement = call.command_placement,
    });
}

fn resolveToolActionDisplayTarget(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        ctx.toolRegistry(),
        ctx.workspace_root,
        &ctx.terminal_client,
        &ctx.managed_executions,
        call,
    );
}

fn resolveCommandPlacement(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_admission.runCommandPlacement(ctx.toolContext().admissionInput(), arena, call);
}

fn describeToolActionCompleted(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .completed)) |line| return line;
    return tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .workspace_root = ctx.workspace_root,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
        .command_placement = call.command_placement,
    });
}

fn describeToolActionDenied(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, call, .{ .stopped = label })) |line| return line;
    const action = try tool_presentation.formatPlainAction(arena, .{
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .workspace_root = ctx.workspace_root,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
        .command_placement = call.command_placement,
    });
    return arena.print("{s}: {s}", .{ label, action });
}

fn lifecycleDynamicMcpToolAvailable(ctx: *AskContext, name: []const u8, advertised_dynamic_tool_names: []const []const u8) bool {
    const capability = lifecycleDynamicMcpAvailability(ctx);
    return dynamicMcpToolAvailable(ctx.toolRegistry(), name, advertised_dynamic_tool_names, capability.context, capability.has_tool, capability.access);
}

fn lifecycleDynamicMcpAvailability(ctx: *AskContext) tool_mcp_runtime.RuntimeCapabilities {
    if (ctx.mcp_host) |h| return h.catalog.runtimeCapabilities();
    return .{};
}

fn dynamicMcpToolAvailable(registry: tool_dispatch.Registry, name: []const u8, advertised_dynamic_tool_names: []const []const u8, mcp_ctx: ?*anyopaque, has_tool: ?McpHasToolFn, access: tool_mcp_runtime.Access) bool {
    if (!tool_presentation.isAdvertisedDynamicMcpName(registry, name, advertised_dynamic_tool_names)) return false;
    const raw_ctx = mcp_ctx orelse return false;
    const has = has_tool orelse return false;
    return has(raw_ctx, name, access);
}

fn permissionTargetForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        ctx.toolContext(),
        advertised_dynamic_tool_names,
    );
    return tool_admission.permissionTargetForCall(tool_ctx.admissionInput(), arena, call);
}

fn executeToolCallAuthorized(
    raw_ctx: *anyopaque,
    request: agent_runtime.ToolExecutionRequest,
) !ToolExecutionResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    try markQuestionBreak(ctx, request.call_allocator, request.call);
    var tool_ctx = ctx.toolContext();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_messages = request.root_user_messages;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    tool_ctx.session_grants = request.session_grants;
    tool_ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
    tool_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    const result = tool_runtime.executeToolCallAuthorized(
        tool_ctx,
        request,
    ) catch |err| {
        captureToolExecutionError(ctx, request, err);
        return err;
    };
    captureToolExecutionResult(ctx, request, result);
    return result;
}

fn markQuestionBreak(ctx: *AskContext, call_allocator: Allocator, call: ToolCall) !void {
    var scratch_state = std.heap.ArenaAllocator.init(call_allocator);
    defer scratch_state.deinit();
    const carried = try toolbox.carriedCall(scratch_state.allocator(), call.name, call.arguments_json);
    const ran_name = if (carried) |carried_call| carried_call.name else call.name;
    if (!std.mem.eql(u8, ran_name, types.user_question_tool_name)) return;
    if (ctx.raw_has_output) ctx.raw_boundary_pending = true;
}

fn captureToolExecutionError(
    ctx: *AskContext,
    request: agent_runtime.ToolExecutionRequest,
    err: anyerror,
) void {
    if (ctx.output_mode.capturesJson()) {
        appendToolCallRecordBestEffort(
            ctx,
            request.call,
            "error",
            null,
            .runtime_failed,
            @errorName(err),
        );
    }
}

fn captureToolExecutionResult(
    ctx: *AskContext,
    request: agent_runtime.ToolExecutionRequest,
    result: ToolExecutionResult,
) void {
    if (ctx.output_mode.capturesJson()) {
        appendToolCallRecordBestEffort(
            ctx,
            request.call,
            if (result.status == .failure) "error" else "success",
            result,
            if (result.status == .failure)
                if (result.command_result_json != null) .command_failed else .tool_failed
            else
                null,
            null,
        );
    }
    if (result.status == .failure and result.finish_turn) {
        ctx.failed = true;
        ctx.typed_error_code = result.status_detail;
    }
}

fn publishCommittedFileHandoff(
    _: *anyopaque,
    _: file_mutation.CommittedFileHandoff,
) agent_runtime.SecondaryPublicationReport {
    return .{ .diff = .skipped, .tracker = .skipped };
}

fn recordToolCallRejected(
    raw_ctx: *anyopaque,
    _: Allocator,
    call: ToolCall,
    model_output: []const u8,
    _: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!ctx.output_mode.capturesJson()) return;
    appendToolCallRecordBestEffort(
        ctx,
        call,
        "error",
        .{
            .status = .failure,
            .model_output = model_output,
            .command_result_json = command_result_json,
        },
        .rejected,
        "rejected",
    );
}

fn recordToolCallFailed(
    raw_ctx: *anyopaque,
    _: Allocator,
    call: ToolCall,
    model_output: []const u8,
    _: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!ctx.output_mode.capturesJson()) return;
    appendToolCallRecordBestEffort(
        ctx,
        call,
        "error",
        .{
            .status = .failure,
            .model_output = model_output,
            .command_result_json = command_result_json,
        },
        .tool_failed,
        "tool_failed",
    );
}

fn appendToolCallRecordBestEffort(
    ctx: *AskContext,
    call: ToolCall,
    status: []const u8,
    result: ?ToolExecutionResult,
    error_category: ?workspace_diagnostics.ToolCallOutcome,
    error_code: ?[]const u8,
) void {
    appendToolCallRecord(
        ctx,
        call,
        status,
        result,
        error_category,
        error_code,
    ) catch |err| {
        debug_trace.logf(
            "cli_ask",
            "tool-call capture dropped name={s} status={s} err={s}",
            .{ call.name, status, @errorName(err) },
        );
    };
}

fn appendToolCallRecord(
    ctx: *AskContext,
    call: ToolCall,
    status: []const u8,
    result: ?ToolExecutionResult,
    error_category: ?workspace_diagnostics.ToolCallOutcome,
    explicit_error_code: ?[]const u8,
) !void {
    ctx.tool_call_records_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_records_mutex.unlock(io_mod.getIo());

    var scratch_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const ran: ToolCall = if (try toolbox.carriedCall(scratch, call.name, call.arguments_json)) |carried| ran: {
        var effective = call;
        effective.name = carried.name;
        effective.arguments_json = carried.arguments_json;
        break :ran effective;
    } else call;
    const name = try ctx.alloc.dupe(u8, ran.name);
    errdefer ctx.alloc.free(name);
    const owned_status = try ctx.alloc.dupe(u8, status);
    errdefer ctx.alloc.free(owned_status);
    const is_shell = std.mem.eql(u8, ran.name, "shell");
    const action = if (is_shell and error_category != null)
        shell_action_for_call(scratch, ran)
    else
        null;
    const error_code = if (is_shell and error_category != null)
        try ctx.alloc.dupe(
            u8,
            explicit_error_code orelse shell_failure_code(
                scratch,
                error_category.?,
                result,
            ),
        )
    else
        null;
    errdefer if (error_code) |code| ctx.alloc.free(code);
    const command_result_json = if (result) |execution|
        if (execution.command_result_json) |json|
            try ctx.alloc.dupe(u8, json)
        else
            null
    else
        null;
    errdefer if (command_result_json) |json| ctx.alloc.free(json);
    const ask_question_text = try questionTextForAskCall(ctx.alloc, ran);
    errdefer if (ask_question_text) |text| ctx.alloc.free(text);

    try ctx.tool_call_records.append(ctx.alloc, .{
        .name = name,
        .status = owned_status,
        .action = action,
        .error_category = if (is_shell) error_category else null,
        .error_code = error_code,
        .command_result_json = command_result_json,
        .ask_question_text = ask_question_text,
        .web_search_completion = if (result) |execution| execution.web_search_completion else null,
        .web_fetch_completion = if (result) |execution| execution.web_fetch_completion else null,
    });
}

fn shell_action_for_call(arena: Allocator, call: ToolCall) ?ShellAction {
    if (!std.mem.eql(u8, call.name, "shell")) return null;
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        call.arguments_json,
        .{},
    ) catch return null;
    const root = switch (parsed) {
        .object => |object| object,
        else => return null,
    };
    const request = (tool_args.unwrapRequest(arena, root) catch return null) orelse return null;
    const action = switch (request.get("action") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    return std.meta.stringToEnum(ShellAction, action);
}

fn shell_failure_code(
    arena: Allocator,
    category: workspace_diagnostics.ToolCallOutcome,
    result: ?ToolExecutionResult,
) []const u8 {
    return switch (category) {
        .succeeded => "tool_failed",
        .rejected => "rejected",
        .runtime_failed => "runtime_failed",
        .command_failed => command_failure_code(arena, result),
        .tool_failed => shell_tool_failure_code(arena, result),
    };
}

fn command_failure_code(
    arena: Allocator,
    result: ?ToolExecutionResult,
) []const u8 {
    const json = (result orelse return "command_failed").command_result_json orelse
        return "command_failed";
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch
        return "command_failed";
    const object = switch (parsed) {
        .object => |value| value,
        else => return "command_failed",
    };
    if (json_bool(object, "termination_indeterminate")) return "termination_indeterminate";
    if (json_bool(object, "output_incomplete")) return "output_incomplete";
    if (json_bool(object, "timed_out")) return "timeout";
    if (json_has_value(object, "signal")) return "signal";
    if (json_nonzero_int(object, "exit_code")) return "nonzero_exit";
    return "command_failed";
}

fn shell_tool_failure_code(
    arena: Allocator,
    result: ?ToolExecutionResult,
) []const u8 {
    const body = (result orelse return "tool_failed").model_output;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return "tool_failed";
    const root = switch (parsed) {
        .object => |value| value,
        else => return "tool_failed",
    };
    const failure = switch (root.get("error") orelse return "tool_failed") {
        .object => |value| value,
        else => return "tool_failed",
    };
    const tool = switch (failure.get("tool") orelse return "tool_failed") {
        .string => |value| value,
        else => return "tool_failed",
    };
    if (!std.mem.eql(u8, tool, "shell")) return "tool_failed";
    const code = switch (failure.get("code") orelse return "tool_failed") {
        .string => |value| value,
        else => return "tool_failed",
    };
    if (!safe_error_code(code)) return "tool_failed";
    return code;
}

fn safe_error_code(code: []const u8) bool {
    if (code.len == 0 or code.len > 64) return false;
    for (code) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

fn json_bool(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .bool => |value| value,
        else => false,
    };
}

fn json_has_value(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .null => false,
        else => true,
    };
}

fn json_nonzero_int(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .integer => |value| value != 0,
        else => false,
    };
}

fn questionTextForAskCall(alloc: Allocator, call: ToolCall) !?[]u8 {
    if (!std.mem.eql(u8, call.name, "ask_user_question")) return null;
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        call.arguments_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    var questions_value = parsed.value.object.get("questions") orelse return null;
    tool_args.normalizeCompositeArrayValue(parsed.arena.allocator(), &questions_value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (questions_value != .array or questions_value.array.items.len == 0) return null;
    const first = questions_value.array.items[0];
    if (first != .object) return null;
    const question_value = first.object.get("question") orelse return null;
    if (question_value != .string) return null;
    const text = std.mem.trim(u8, question_value.string, " \t\r\n");
    if (text.len == 0) return null;
    const max_question_text_bytes: usize = 256;
    return try alloc.dupe(
        u8,
        text_utils.utf8PrefixByBytes(text, max_question_text_bytes),
    );
}

fn propagateHistoryTurn(raw_ctx: *anyopaque, turn: HistoryTurn) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var prepared = try ctx.session.prepareHistoryEntry(ctx.alloc, turn);
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurn(ctx.alloc, prepared);
    if (ctx.workspaceCaptureContext()) |context| _ = ctx.turn_capture.end(context, &ctx.session_write_mutex);
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    if (ctx.v2) |v2| {
        try v2.prepareTurn(&prepared);
        const capture_token = ctx.turn_capture.token();
        const committed = if (capture_token) |token|
            v2.commitTurnWithCaptures(prepared, ctx.session.languageSnapshot(), token)
        else
            v2.commitTurn(prepared, ctx.session.languageSnapshot());
        committed catch |err| {
            if (session_adapter.writeMayHaveLanded(err)) ctx.prompt_snapshot_committed = true;
            return err;
        };
        ctx.turn_capture.committed(capture_token);
        ctx.session.commitPreparedHistoryEntry(ctx.alloc, prepared);
        prepared_owned = false;
        ctx.prompt_snapshot_committed = true;
        return;
    }
    ctx.session.commitPreparedHistoryEntry(ctx.alloc, prepared);
    prepared_owned = false;
}

fn commitContextCompaction(
    raw_ctx: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    const prepared = try session_runtime.prepareCompactedHistory(ctx.alloc, ctx.session.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(ctx.session.agent.history.items) });
    errdefer types.freeHistoryTurnSlice(ctx.alloc, prepared);
    if (ctx.v2) |v2| {
        try v2.commitCompaction(summary, active_prefix != null, retained_from);
        if (active_prefix != null) ctx.prompt_snapshot_committed = true;
    }
    ctx.session.commitCompactedHistory(ctx.alloc, prepared);
}

fn appendTurnPiece(raw_ctx: *anyopaque, progress: agent_runtime.TurnProgress) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    const v2 = ctx.v2 orelse return;
    v2.appendProgressWithRecord(
        progress.user,
        progress.execution,
        progress.saved_execution,
        .{ .calls = progress.running_calls, .assistant = progress.running_assistant },
        progress.recovery_record,
    ) catch |err| {
        debug_trace.logf("session", "event=sessions_v2_stream_failed session={s} err={s}", .{ v2.id(), @errorName(err) });
        return err;
    };
    ctx.prompt_snapshot_committed = true;
}

fn saveRecoveryRecord(raw_ctx: *anyopaque, record: types.RecoveryRecordWrite) !bool {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    const v2 = ctx.v2 orelse return false;
    return v2.saveRecovery(record);
}

fn recordUsage(raw_ctx: *anyopaque, usage: types.Usage) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    const v2 = ctx.v2 orelse return;
    try v2.recordUsage(usage);
}

fn saveRouteRecoveryStatus(raw_ctx: *anyopaque, status: types.RouteRecoveryStatus) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    const v2 = ctx.v2 orelse return;
    try v2.saveModelRecovery(status);
}

fn savePromptImages(raw_ctx: *anyopaque, alloc: std.mem.Allocator, images: []types.ImageAttachment) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_write_mutex.unlock(io_mod.getIo());
    const v2 = ctx.v2 orelse return;
    v2.savePromptImages(alloc, images) catch |err| {
        debug_trace.logf("session", "event=sessions_v2_prompt_images_inline session={s} err={s}", .{ v2.id(), @errorName(err) });
    };
}

fn startWorkspaceCapture(raw_ctx: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (step == .settle) return ctx.turn_capture.settle();
    const context = ctx.workspaceCaptureContext() orelse return;
    switch (step) {
        .begin => ctx.turn_capture.begin(context, fresh),
        .capture => ctx.turn_capture.start(context, &ctx.session_write_mutex),
        .settle => unreachable,
    }
}

fn reachWorkspace(raw_ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const context = ctx.workspaceCaptureContext() orelse return;
    ctx.turn_capture.reach(context, dir, tool_name, &ctx.session_write_mutex);
}

fn propagateGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) !void {}

fn pushEvent(raw_ctx: *anyopaque, event: WorkerEvent) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    switch (event) {
        .clear_route_recovery_status => {
            ctx.last_recovery_status = null;
            ctx.last_recovery_notice_kind = null;
        },
        .provider_resolved => |slug| {
            if (ctx.resolved_provider) |old| ctx.alloc.free(old);
            ctx.resolved_provider = try ctx.alloc.dupe(u8, slug);
        },
        .model_call => |record| try noteServedModel(ctx, record.served_model),
        .turn_phase_update => |update| {
            if (ctx.presenter) |presenter| {
                presenter.setThinking(update.phase == .thinking) catch |err| {
                    debug_trace.logf("cli_ask", "ask thinking indicator update failed err={s}", .{@errorName(err)});
                };
            }
        },
        .finish_prompt => |finished| {
            ctx.final_output.clearRetainingCapacity();
            ctx.final_source.clearRetainingCapacity();
            if (finished.terminal_outcome == .completed) switch (finished.turn) {
                .assistant => |turn| {
                    const presentation = @import("../agent/runtime/assistant_stream.zig");
                    const text = finished.presentation_text orelse turn.assistant;
                    const normalized = try presentation.normalizeAssistantTextForDisplay(ctx.alloc, text);
                    defer ctx.alloc.free(normalized);
                    try ctx.final_output.appendSlice(ctx.alloc, presentation.textForCompletedPresentation(text, normalized));
                    try ctx.final_source.appendSlice(ctx.alloc, turn.assistant);
                },
                .compacted_summary, .interrupted => {},
            };
        },
        else => {},
    }
}

fn pushText(raw_ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    switch (emission) {
        .assistant_started => {
            discard_restarted_json_preview(ctx);
            ctx.response_output_start = ctx.assistant_output.items.len;
            ctx.response_has_model_output_start = ctx.has_model_output;
        },
        .assistant_restarted => |text| switch (ctx.output_mode) {
            .raw => try writeRawAssistantBytes(ctx, text),
            .json, .stream_events => {
                ctx.response_restart_pending = true;
                try ctx.writeStderr(text);
            },
            .quiet => try ctx.writeStderr(text),
            .terminal, .terminal_no_color => try ctx.presenter.?.pushText(text),
        },
        .assistant_source => |text| switch (ctx.output_mode) {
            .raw, .json, .stream_events => try pushRawAssistantText(ctx, text),
            .quiet, .terminal, .terminal_no_color => {},
        },
        .assistant_rendered => |text| switch (ctx.output_mode) {
            .terminal, .terminal_no_color => try ctx.presenter.?.pushText(text),
            .quiet, .json, .stream_events, .raw => {},
        },
        .operational, .turn_failure, .saved_reply => |text| switch (ctx.output_mode) {
            .terminal, .terminal_no_color => try ctx.presenter.?.pushText(text),
            .quiet, .json, .stream_events, .raw => try ctx.writeStderr(text),
        },
    }
}

fn discard_restarted_json_preview(ctx: *AskContext) void {
    if (!ctx.response_restart_pending) return;
    debug_trace.logf("agent", "discarding interrupted JSON preview bytes={d}", .{ctx.assistant_output.items.len - ctx.response_output_start});
    ctx.assistant_output.shrinkRetainingCapacity(ctx.response_output_start);
    ctx.response_restart_pending = false;
    ctx.has_model_output = ctx.response_has_model_output_start;
    ctx.raw_has_output = ctx.assistant_output.items.len > 0;
    ctx.raw_boundary_pending = ctx.raw_has_output;
    ctx.raw_trailing_newlines = if (std.mem.endsWith(u8, ctx.assistant_output.items, "\n\n"))
        2
    else if (std.mem.endsWith(u8, ctx.assistant_output.items, "\n"))
        1
    else
        0;
}

fn pushRawAssistantText(ctx: *AskContext, text: []const u8) !void {
    if (text.len == 0) return;
    if (ctx.raw_boundary_pending and ctx.raw_has_output) {
        const separator = if (ctx.raw_trailing_newlines >= 2)
            ""
        else if (ctx.raw_trailing_newlines == 1)
            "\n"
        else
            "\n\n";
        try writeRawAssistantBytes(ctx, separator);
    }
    ctx.raw_boundary_pending = false;
    try writeRawAssistantBytes(ctx, text);
}

fn hasNonWhitespaceByte(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (!std.ascii.isWhitespace(byte)) return true;
    }
    return false;
}

fn writeRawAssistantBytes(ctx: *AskContext, text: []const u8) !void {
    if (ctx.output_mode.capturesJson()) {
        try ctx.assistant_output.appendSlice(ctx.alloc, text);
        if (hasNonWhitespaceByte(text)) ctx.has_model_output = true;
    }
    if (ctx.output_mode == .raw) try ctx.writeStdout(text);
    if (text.len == 0) return;
    ctx.raw_has_output = true;
    var trailing: usize = 0;
    while (trailing < text.len and text[text.len - trailing - 1] == '\n') : (trailing += 1) {}
    ctx.raw_trailing_newlines = if (trailing == text.len)
        @min(2, ctx.raw_trailing_newlines + @as(u8, @intCast(@min(trailing, 2))))
    else
        @intCast(@min(trailing, 2));
}

fn pushToolLifecycle(raw_ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.output_mode.isTerminal()) {
        try ctx.presenter.?.pushToolLifecycle(event);
    }
    switch (event) {
        .provisional => |provisional| if (!ctx.output_mode.isTerminal()) {
            if (provisional.tool_name) |tool_name| {
                try beginPendingToolProgress(ctx, provisional.id.call_id, tool_name);
            }
        },
        .authoritative_started => |started| {
            ctx.step_count += 1;
            if (!ctx.output_mode.isTerminal()) {
                try beginPendingToolProgress(ctx, started.id.call_id, started.tool_name);
            }
            if (ctx.output_mode.streamsEvents()) {
                try emitToolStartStreamEvent(ctx, started);
            }
            if (ctx.raw_has_output) ctx.raw_boundary_pending = true;
        },
        .progress => |progress| if (!ctx.output_mode.isTerminal()) {
            try publishPendingToolProgress(ctx, progress.id.call_id, progress.text);
        },
        .turn_finished => {
            if (ctx.output_mode.streamsEvents() and !ctx.processInterruptRequested()) {
                try flushUnclosedStreamToolEnds(ctx, .cancelled, null);
            }
            if (!ctx.output_mode.isTerminal()) clearPendingToolProgress(ctx);
        },
        .terminal => |value| {
            if (ctx.output_mode.streamsEvents()) {
                try emitToolEndStreamEvent(ctx, value);
            }
            if (!ctx.output_mode.isTerminal()) {
                try settlePendingToolProgress(ctx, value.id.call_id, value.outcome);
            }
            writeShellSnapshotNotice(ctx);
            if (value.result_memory) |memory| writeShellRunNotice(ctx, memory);
        },
    }
}

fn startsWithWorkspaceBoundary(path: []const u8, workspace_root_input: []const u8) bool {
    var root_end = workspace_root_input.len;
    while (root_end > 1 and workspace_root_input[root_end - 1] == '/') {
        root_end -= 1;
    }
    const root = workspace_root_input[0..root_end];
    if (root.len <= 1 or root[0] != '/') return false;
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == '/';
}

fn resolvePathOrParent(alloc: Allocator, path: []const u8) Allocator.Error!?[]u8 {
    if (io_mod.realpathAlloc(alloc, path)) |resolved| {
        return resolved;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    var suffix_parts: std.ArrayList([]const u8) = .empty;
    defer suffix_parts.deinit(alloc);

    var cur = path;
    while (true) {
        const dir = std.Io.Dir.path.dirname(cur) orelse return null;
        const base = std.Io.Dir.path.basename(cur);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return null;
        try suffix_parts.append(alloc, base);
        if (io_mod.realpathAlloc(alloc, dir)) |resolved_ancestor| {
            defer alloc.free(resolved_ancestor);
            var joined = try alloc.dupe(u8, resolved_ancestor);
            errdefer alloc.free(joined);
            var idx = suffix_parts.items.len;
            while (idx > 0) {
                idx -= 1;
                const next = try std.Io.Dir.path.join(alloc, &.{ joined, suffix_parts.items[idx] });
                alloc.free(joined);
                joined = next;
            }
            return joined;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => cur = dir,
        }
    }
}

fn resolveStreamTargetInWorkspace(
    alloc: Allocator,
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    display_target: ?[]const u8,
) Allocator.Error!?[]u8 {
    const shown = (try toolbox.shownBuiltinRun(alloc, tool_registry, call)) orelse call;
    const spec = tool_registry.lookup(shown.name) orelse return null;
    if (spec.executor_kind == .web_search or spec.executor_kind == .subagent or spec.executor_kind == .run_command) return null;
    const args = tool_args.parseToolArgsObject(alloc, shown.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (presentation.label_arg_kind != .path) return null;
    const raw_target = display_target orelse
        shown.resolved_display_target orelse
        tool_dispatch.presentationLabelValue(presentation, args) orelse
        return null;
    if (raw_target.len <= 1 or raw_target[0] != '/') return null;
    if (startsWithWorkspaceBoundary(raw_target, workspace_root)) return null;
    const resolved = (try resolvePathOrParent(alloc, raw_target)) orelse return null;
    if (!startsWithWorkspaceBoundary(resolved, workspace_root)) return null;
    return resolved;
}

fn formatStreamStartTarget(
    alloc: Allocator,
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    display_target: ?[]const u8,
) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const resolved = try resolveStreamTargetInWorkspace(
        scratch_state.allocator(),
        tool_registry,
        workspace_root,
        call,
        display_target,
    );
    var resolved_call = call;
    if (resolved) |path| resolved_call.resolved_display_target = path;
    return tool_presentation.formatShortSafeTarget(alloc, .{
        .tool_registry = tool_registry,
        .call = resolved_call,
        .workspace_root = workspace_root,
        .display_target = resolved orelse display_target,
    });
}

fn emitToolStartStreamEvent(ctx: *AskContext, started: anytype) !void {
    if (!try markPendingToolStreamStarted(ctx, started.id.call_id)) return;
    var target_arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer target_arena.deinit();
    const target = try formatStreamStartTarget(
        target_arena.allocator(),
        ctx.toolRegistry(),
        ctx.workspace_root,
        .{
            .id = started.id.call_id,
            .name = started.tool_name,
            .arguments_json = started.arguments_json orelse "{}",
            .resolved_display_target = started.resolved_display_target,
        },
        started.resolved_display_target,
    );
    const line = try renderToolStartEventJson(
        ctx.alloc,
        started.id.call_id,
        started.tool_name,
        target,
    );
    defer ctx.alloc.free(line);
    try ctx.emitStreamEventLine(line);
}

fn emitToolEndStreamEvent(ctx: *AskContext, value: anytype) !void {
    const claimed = try claimPendingToolStreamEnd(ctx, value.id.call_id);
    defer if (claimed.tool_name) |name| ctx.alloc.free(name);
    const tool_name = claimed.tool_name orelse "";
    const err_text: ?[]const u8 = if (value.outcome.kind != .completed and value.outcome.summary.len > 0)
        value.outcome.summary
    else
        null;
    const end_line = try renderToolEndEventJson(
        ctx.alloc,
        value.id.call_id,
        tool_name,
        @tagName(value.outcome.kind),
        err_text,
    );
    defer ctx.alloc.free(end_line);
    if (claimed.needs_start) {
        const start_line = try renderToolStartEventJson(
            ctx.alloc,
            value.id.call_id,
            tool_name,
            "",
        );
        defer ctx.alloc.free(start_line);
        const combined = try ctx.alloc.print("{s}{s}", .{ start_line, end_line });
        defer ctx.alloc.free(combined);
        try ctx.emitStreamEventLine(combined);
        return;
    }
    try ctx.emitStreamEventLine(end_line);
}

fn markPendingToolStreamStarted(ctx: *AskContext, call_id: []const u8) !bool {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    const pending = findPendingToolProgressLocked(ctx, call_id) orelse return true;
    if (pending.stream_started) return false;
    pending.stream_started = true;
    return true;
}

const ClaimedToolStreamEnd = struct {
    tool_name: ?[]u8,
    needs_start: bool,
};

fn claimPendingToolStreamEnd(ctx: *AskContext, call_id: []const u8) !ClaimedToolStreamEnd {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    const pending = findPendingToolProgressLocked(ctx, call_id) orelse return .{
        .tool_name = null,
        .needs_start = true,
    };
    const needs_start = !pending.stream_started;
    pending.stream_started = true;
    return .{
        .tool_name = try ctx.alloc.dupe(u8, pending.tool_name),
        .needs_start = needs_start,
    };
}

fn flushUnclosedStreamToolEnds(
    ctx: *AskContext,
    outcome_kind: types.ToolOutcomeKind,
    err_text: ?[]const u8,
) !void {
    if (!ctx.output_mode.streamsEvents()) return;
    var open_calls: std.ArrayList(PendingToolProgress) = .empty;
    defer {
        for (open_calls.items) |entry| entry.deinit(ctx.alloc);
        open_calls.deinit(ctx.alloc);
    }
    {
        ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
        var idx: usize = 0;
        while (idx < ctx.pending_tool_progress.items.len) {
            if (!ctx.pending_tool_progress.items[idx].stream_started) {
                idx += 1;
                continue;
            }
            const removed = ctx.pending_tool_progress.swapRemove(idx);
            open_calls.append(ctx.alloc, removed) catch |err| {
                removed.deinit(ctx.alloc);
                return err;
            };
        }
    }
    for (open_calls.items) |entry| {
        const line = try renderToolEndEventJson(
            ctx.alloc,
            entry.call_id,
            entry.tool_name,
            @tagName(outcome_kind),
            err_text,
        );
        defer ctx.alloc.free(line);
        try ctx.emitStreamEventLine(line);
    }
}

fn beginPendingToolProgress(ctx: *AskContext, call_id: []const u8, tool_name: []const u8) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    const already_started = if (findPendingToolProgressLocked(ctx, call_id)) |existing|
        existing.stream_started
    else
        false;
    discardPendingToolProgressLocked(ctx, call_id);

    const owned_id = try ctx.alloc.dupe(u8, call_id);
    errdefer ctx.alloc.free(owned_id);
    const owned_name = try ctx.alloc.dupe(u8, tool_name);
    errdefer ctx.alloc.free(owned_name);
    try ctx.pending_tool_progress.append(ctx.alloc, .{
        .call_id = owned_id,
        .tool_name = owned_name,
        .stream_started = already_started,
    });
}

fn publishPendingToolProgress(ctx: *AskContext, call_id: []const u8, text: []const u8) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());

    const pending = findPendingToolProgressLocked(ctx, call_id) orelse return;
    const owned_text = try ctx.alloc.dupe(u8, text);
    if (pending.text) |previous| ctx.alloc.free(previous);
    pending.text = owned_text;
    pending.visible = false;
    if (ctx.toolRegistry().lookup(pending.tool_name)) |tool| {
        if (tool.executor_kind == .web_fetch) return;
    }
    if (consumeDeferredToolProgressLocked(ctx, text)) {
        pending.visible = true;
        return;
    }
    try ctx.writeStderr(text);
    try ctx.writeStderr("\n");
    pending.visible = true;
}

fn settlePendingToolProgress(ctx: *AskContext, call_id: []const u8, outcome: types.ToolOutcome) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    var pending = takePendingToolProgressLocked(ctx, call_id) orelse return;
    defer pending.deinit(ctx.alloc);
    const context_deferred = outcome.kind == .deferred and
        std.mem.startsWith(u8, outcome.summary, types.context_deferred_tool_status_label ++ " ");
    const legacy_deferred = outcome.kind == .denied and
        std.mem.startsWith(u8, outcome.summary, types.deferred_tool_result_output ++ ": ");
    if (!context_deferred and !legacy_deferred) return;
    if (!pending.visible) return;
    const text = pending.text orelse return;
    try ctx.deferred_tool_progress.append(ctx.alloc, text);
    pending.text = null;
}

fn discardPendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) void {
    for (ctx.pending_tool_progress.items, 0..) |pending, index| {
        if (!std.mem.eql(u8, pending.call_id, call_id)) continue;
        const removed = ctx.pending_tool_progress.swapRemove(index);
        removed.deinit(ctx.alloc);
        return;
    }
}

fn takePendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) ?PendingToolProgress {
    for (ctx.pending_tool_progress.items, 0..) |pending, index| {
        if (std.mem.eql(u8, pending.call_id, call_id)) {
            return ctx.pending_tool_progress.swapRemove(index);
        }
    }
    return null;
}

fn findPendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) ?*PendingToolProgress {
    for (ctx.pending_tool_progress.items) |*pending| {
        if (std.mem.eql(u8, pending.call_id, call_id)) return pending;
    }
    return null;
}

fn consumeDeferredToolProgressLocked(ctx: *AskContext, text: []const u8) bool {
    for (ctx.deferred_tool_progress.items, 0..) |progress, index| {
        if (!std.mem.eql(u8, progress, text)) continue;
        ctx.alloc.free(ctx.deferred_tool_progress.swapRemove(index));
        return true;
    }
    return false;
}

fn clearPendingToolProgress(ctx: *AskContext) void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    for (ctx.pending_tool_progress.items) |progress| progress.deinit(ctx.alloc);
    ctx.pending_tool_progress.clearRetainingCapacity();
    for (ctx.deferred_tool_progress.items) |progress| ctx.alloc.free(progress);
    ctx.deferred_tool_progress.clearRetainingCapacity();
}

fn onWebSearchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebSearchProgress) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.output_mode.isTerminal()) return;
    const alloc = std.heap.c_allocator;
    const line = tool_presentation.formatWebSearchProgressPlain(alloc, progress) catch return;
    defer alloc.free(line);
    ctx.web_search_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.web_search_progress_mutex.unlock(io_mod.getIo());
    ctx.writeLine(line) catch {};
}

fn onWebFetchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebFetchProgress) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.output_mode.isTerminal()) return;
    const alloc = std.heap.c_allocator;
    const line = tool_presentation.formatWebFetchProgressPlain(alloc, progress) catch return;
    defer alloc.free(line);
    ctx.web_search_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.web_search_progress_mutex.unlock(io_mod.getIo());
    ctx.writeLine(line) catch {};
}

fn pushSystemNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    recordNotice(ctx, "system", "neutral", text);
    if (ctx.presenter) |presenter| return presenter.pushNotice(.{
        .topic = "",
        .tone = .neutral,
        .body = text,
    });
    try writeNoticeLine(ctx, text);
}

fn pushHookNotice(raw_ctx: *anyopaque, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    recordNotice(ctx, "hooks", switch (tone) {
        .neutral => "neutral",
        .warning => "warning",
    }, text);
    if (ctx.presenter) |presenter| return presenter.pushNotice(.{
        .topic = "hooks",
        .tone = switch (tone) {
            .neutral => .neutral,
            .warning => .warning,
        },
        .body = text,
    });
    try writeNoticeLine(ctx, text);
}

fn recordNotice(ctx: *AskContext, topic: []const u8, tone: []const u8, text: []const u8) void {
    if (!ctx.output_mode.capturesJson()) return;
    ctx.notice_log.record(ctx.alloc, topic, tone, text);
}

fn writeNoticeLine(ctx: *AskContext, text: []const u8) !void {
    try ctx.writeStderr("[notice] ");
    try ctx.writeStderr(text);
    try ctx.writeStderr("\n");
}

fn noteServedModel(ctx: *AskContext, served: ?[]const u8) !void {
    const kept: ?[]u8 = if (served) |name| try ctx.alloc.dupe(u8, name) else null;
    if (ctx.served_model) |old| ctx.alloc.free(old);
    ctx.served_model = kept;
}

fn pushSessionNotice(raw_ctx: *anyopaque, _: []const u8, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!try ctx.session.claimContextNotice(ctx.alloc, text)) return;
    try pushSystemNotice(raw_ctx, text);
}

fn pushContextNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!try ctx.session.claimContextNotice(ctx.alloc, text)) return;
    if (ctx.presenter) |presenter| {
        const body = try types.renderContextNoticeBody(ctx.alloc, text);
        defer ctx.alloc.free(body);
        return presenter.pushNotice(.{
            .topic = "context",
            .tone = .warning,
            .body = body,
            .visibility = .full_only,
        });
    }
    try pushSystemNotice(raw_ctx, text);
}

fn beginRouteRecoveryRequest(raw_ctx: *anyopaque) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.last_recovery_status = null;
    ctx.last_recovery_notice_kind = null;
}

fn pushRouteRecoveryStatus(raw_ctx: *anyopaque, status: types.RouteRecoveryStatus) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.last_recovery_status = status;
    const notice = switch (status.kind) {
        .waiting, .retrying, .need_user => notice: {
            const changed = ctx.last_recovery_notice_kind != status.kind or
                ctx.last_recovery_notice_attempt != status.attempt;
            ctx.last_recovery_notice_kind = status.kind;
            ctx.last_recovery_notice_attempt = status.attempt;
            break :notice changed and ctx.output_mode != .quiet;
        },
        .recovered, .failed => false,
        .terminal_provider_error => true,
        .unsafe_assistant_output,
        .unsafe_tool_start,
        .content_filter,
        => !ctx.output_mode.capturesJson() and ctx.output_mode != .quiet,
    };
    if (!notice) return;
    var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try pushSystemNotice(raw_ctx, status.label(&label_buf));
}

fn pushDiffBlock(raw_ctx: *anyopaque, payload: agent_runtime.DiffEntryPayload) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.presenter) |presenter| return presenter.pushDiffBlock(payload);
    defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    try ctx.writeStderr(payload.preview);
}

fn pushCommandOutputComplete(raw_ctx: *anyopaque, _: ?types.ToolLifecycleId) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.output_mode.isTerminal() or !ctx.command_output_line_open) return;
    try ctx.writeStderr("\n");
    ctx.command_output_line_open = false;
}

fn pushHttpError(raw_ctx: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.failed = true;
    const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
    ctx.auth_failure = auth_failure;
    const message = if (auth_failure) |failure|
        try failure.renderText(ctx.alloc)
    else
        try gateway_error_format.formatHttpErrorMessage(ctx.alloc, status, detail);
    defer ctx.alloc.free(message);
    if (ctx.presenter) |presenter| {
        const was_finished = presenter.finished;
        presenter.finish() catch |err| {
            debug_trace.logf("cli_ask", "ask presenter finish before http error failed err={s}", .{@errorName(err)});
        };
        if (!was_finished) try ctx.writeStderr("\n");
    }
    try ctx.writeStderr("fx ask: ");
    try ctx.writeStderr(message);
    try ctx.writeStderr("\n");
    if (ctx.output_mode.capturesJson()) {
        try ctx.assistant_output.appendSlice(ctx.alloc, message);
        try ctx.assistant_output.append(ctx.alloc, '\n');
    }
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn onCommandOutputChunk(raw_ctx: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, chunk: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.output_mode.isTerminal()) return;
    try ctx.writeStderr(chunk);
    if (chunk.len > 0) ctx.command_output_line_open = chunk[chunk.len - 1] != '\n';
}

fn onMcpProgress(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    pushToolLifecycle(raw_ctx, .{ .progress = .{
        .id = lifecycle_id,
        .text = text,
    } }) catch |err| {
        debug_trace.logf("mcp", "failed to publish ask MCP progress err={s}", .{@errorName(err)});
    };
}

fn reportUnapprovedMcpServers(ctx: *AskContext, h: *mcp_host.Host) !void {
    for (h.notes) |note| {
        try ctx.writeStderr("note: ");
        try ctx.writeStderr(note);
        try ctx.writeStderr("\n");
    }
    var listed = false;
    for (h.runtime.servers()) |s| {
        if (s.held != .waiting_for_approval) continue;
        try ctx.writeStderr(if (listed) ", " else "fx ask: skipped unapproved project MCP servers: ");
        try ctx.writeStderr(s.name);
        listed = true;
    }
    if (listed) try ctx.writeStderr(". Approve with fx mcp approve <name> before retrying.\n");
}

fn tellAskMcpDeclined(raw_ctx: *anyopaque, text: []const u8) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const presenter = ctx.presenter orelse return;
    presenter.pushNotice(.{ .topic = "mcp", .tone = .warning, .body = text }) catch |err| debug_trace.logf("mcp", "MCP declined-question notice not sent err={s}", .{@errorName(err)});
}

fn respondToAskMcpInput(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
) anyerror![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.mcp_terminal_hung_up.load(.acquire)) return error.TerminalHungUp;
    if (!ctx.mcp_elicitation_capabilities.any()) return error.McpInputRequired;
    return mcp_elicitation_interaction.respond(alloc, origin, required, .{
        .questioner = .{ .context = raw_ctx, .ask_fn = askTerminalMcpQuestion },
        .browser = .{ .context = raw_ctx, .open_fn = openAskMcpUrl },
        .capabilities = ctx.mcp_elicitation_capabilities,
    });
}

fn askTerminalMcpQuestion(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!?[][]u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return askTerminalMcpQuestionAnswers(ctx, alloc, entries, deadline_ms, lifecycle_cancel_flag) catch |err| {
        if (err == error.TerminalHungUp) ctx.mcp_terminal_hung_up.store(true, .release);
        return err;
    };
}

fn askTerminalMcpQuestionAnswers(
    ctx: *AskContext,
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!?[][]u8 {
    if (!ctx.mcp_elicitation_capabilities.any()) return null;
    if (ctx.deps.stdin_hung_up(ctx.deps.stdin_ctx)) {
        ctx.mcp_terminal_hung_up.store(true, .release);
        return error.TerminalHungUp;
    }
    const answers = try alloc.alloc([]u8, entries.len);
    var answered: usize = 0;
    var keep = false;
    var drop_reason: []const u8 = "error";
    defer if (!keep) {
        if (answered > 0) debug_trace.logf("cli_ask", "dropped mcp question answers count={d} reason={s}", .{ answered, drop_reason });
        for (answers[0..answered]) |answer| alloc.free(answer);
        alloc.free(answers);
    };
    if (ctx.presenter) |presenter| try presenter.beginOutsidePrompt();
    defer if (ctx.presenter) |presenter| presenter.endOutsidePrompt();
    const complete = readAskMcpAnswers(ctx, alloc, entries, answers, &answered, deadline_ms, lifecycle_cancel_flag) catch |err| {
        drop_reason = if (err == error.TerminalHungUp) "terminal_hung_up" else @errorName(err);
        if (err == error.TerminalHungUp) ctx.mcp_terminal_hung_up.store(true, .release);
        return err;
    };
    if (!complete) {
        drop_reason = "input_ended";
        return null;
    }
    keep = true;
    return answers;
}

fn readAskMcpAnswers(
    ctx: *AskContext,
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    answers: [][]u8,
    answered: *usize,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!bool {
    if (ctx.mcp_terminal_hung_up.load(.acquire)) return error.TerminalHungUp;
    for (entries) |entry| {
        if (ctx.deps.stdin_hung_up(ctx.deps.stdin_ctx)) return error.TerminalHungUp;
        try ctx.writeStderr("\n");
        try ctx.writeStderr(entry.question);
        try ctx.writeStderr("\n");
        for (entry.options, 0..) |option, index| {
            var number_buffer: [32]u8 = undefined;
            const prefix = try std.mem.print(&number_buffer, "  {d}. ", .{index + 1});
            try ctx.writeStderr(prefix);
            try ctx.writeStderr(option.label);
            if (option.description) |description| {
                try ctx.writeStderr(" — ");
                try ctx.writeStderr(description);
            }
            try ctx.writeStderr("\n");
        }
        if (entry.options.len > 0) {
            try ctx.writeStderr("Choose a number or enter a value: ");
        } else {
            try ctx.writeStderr("Enter a value: ");
        }
        ctx.dispatchAttentionRequired(.question);
        const line = try readAskTerminalLine(
            ctx,
            alloc,
            deadline_ms,
            lifecycle_cancel_flag,
        ) orelse {
            if (askAwakeMillis() >= deadline_ms) return error.McpInputTimedOut;
            return false;
        };
        defer alloc.free(line);
        answers[answered.*] = try mapTerminalAnswer(alloc, entry.submission, entry.options, line);
        answered.* += 1;
    }
    return true;
}

fn mapTerminalAnswer(
    alloc: Allocator,
    submission: @FieldType(types.QuestionBatchEntry, "submission"),
    options: []const types.QuestionOption,
    line: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const ordinal = std.fmt.parseInt(usize, trimmed, 10) catch 0;
    if (submission == .choice) {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        if (ordinal > 0 and ordinal <= options.len) {
            try out.writer.print("{{\"option\":{d}}}", .{ordinal - 1});
        } else {
            try text_utils.writeJsonCompact(.{ .value = trimmed }, &out.writer);
        }
        return out.toOwnedSlice();
    }
    if (ordinal > 0 and ordinal <= options.len) return alloc.dupe(u8, options[ordinal - 1].label);
    for (options) |option| {
        if (std.mem.eql(u8, trimmed, option.label)) return alloc.dupe(u8, option.label);
    }
    return alloc.dupe(u8, trimmed);
}

fn openAskMcpUrl(_: ?*anyopaque, alloc: Allocator, url: []const u8) anyerror!bool {
    return url_opener.native_opener.open(alloc, url);
}

const AskReadEvent = union(enum) {
    line: anyerror![]u8,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

const AskReadCondition = struct {
    ctx: *AskContext,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),

    pub fn cancelled(condition: AskReadCondition) bool {
        if (condition.ctx.cancelFlag().load(.acquire)) return true;
        const flag = condition.lifecycle_cancel_flag orelse return false;
        return flag.load(.acquire);
    }

    pub fn expired(condition: AskReadCondition, _: std.Io) bool {
        return askAwakeMillis() >= condition.deadline_ms;
    }
};

const AskReadWatch = select_watch.Watch(AskReadCondition);

fn readAskTerminalLine(
    ctx: *AskContext,
    alloc: Allocator,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) !?[]u8 {
    const Cleanup = struct {
        fn drain(result_alloc: Allocator, select: *std.Io.Select(AskReadEvent), watch: *AskReadWatch) void {
            watch.stop(select.io);
            while (select.cancel()) |item| switch (item) {
                .line => |line_result| {
                    const line = line_result catch continue;
                    result_alloc.free(line);
                },
                .watch => {},
            };
        }
    };

    var watch: AskReadWatch = .{};
    var select_buffer: [2]AskReadEvent = undefined;
    var select: std.Io.Select(AskReadEvent) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.watch, AskReadWatch.run, .{ &watch, select.io, AskReadCondition{
        .ctx = ctx,
        .deadline_ms = deadline_ms,
        .lifecycle_cancel_flag = lifecycle_cancel_flag,
    } });
    select.concurrent(.line, readAskStdinLine, .{ ctx.deps.read_stdin_line, ctx.deps.stdin_ctx, alloc }) catch |err| {
        watch.finish(&select);
        return err;
    };
    const event = select.await() catch |err| {
        Cleanup.drain(alloc, &select, &watch);
        return err;
    };
    return switch (event) {
        .line => |line_result| result: {
            watch.finish(&select);
            break :result try askLineFromResult(line_result);
        },
        .watch => result: {
            Cleanup.drain(alloc, &select, &watch);
            break :result null;
        },
    };
}

fn readAskStdinLine(read: ReadStdinLineFn, stdin_ctx: ?*anyopaque, alloc: Allocator) anyerror![]u8 {
    return read(stdin_ctx, alloc);
}

fn readOwnedStdinLine(_: ?*anyopaque, alloc: Allocator) anyerror![]u8 {
    return readOwnedLine(alloc, std.Io.File.stdin());
}

fn readOwnedLine(alloc: Allocator, file: std.Io.File) anyerror![]u8 {
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io_mod.getIo(), &read_buffer);
    const line = reader.interface.takeDelimiter('\n') catch |err| {
        if (terminal_hangup.lineReadGone(file.handle, err, reader.err)) return error.TerminalHungUp;
        return err;
    };
    const text = line orelse {
        if (terminal_hangup.terminalInputGone(file.handle)) return error.TerminalHungUp;
        return error.EndOfStream;
    };
    return alloc.dupe(u8, text);
}

fn askLineFromResult(line_result: anyerror![]u8) anyerror!?[]u8 {
    const line = line_result catch |err| {
        if (err == error.TerminalHungUp) return err;
        return null;
    };
    return line;
}

fn askAwakeMillis() i64 {
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
        std.math.minInt(i64)
    else
        std.math.maxInt(i64);
}

fn resolveAskSubagentAuthority(
    raw: ?*anyopaque,
    alloc: Allocator,
    root_id: []const u8,
) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    const active_id = if (ctx.v2) |v2| v2.id() else return error.HostAuthorityUnavailable;
    if (!std.mem.eql(u8, active_id, root_id)) {
        return error.HostAuthorityUnavailable;
    }
    const integrations = if (ctx.mcp_host) |h|
        h.catalog.snapshotToolNames(alloc)
    else
        alloc.alloc([]u8, 0);
    const owned_integrations = integrations catch return error.OutOfMemory;
    defer {
        for (owned_integrations) |name| alloc.free(name);
        alloc.free(owned_integrations);
    }
    var mcp_view = if (ctx.mcp_host) |h|
        try h.catalog.snapshotAccessView(alloc, root_id, root_id)
    else
        null;
    defer if (mcp_view) |*view| view.deinit(alloc);
    var permission_state = ctx.session.snapshotPermissionState(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HostAuthorityUnavailable,
    };
    defer permission_state.deinit(alloc);
    return subagent_tool_host.captureHostAuthorityWithMcpView(
        alloc,
        .{
            .tool_set = ctx.deps.tool_set,
            .mode = .{
                .active = .{
                    .registry = ctx.cfg.mode_registry,
                    .id = ctx.mode_id,
                },
            },
        },
        owned_integrations,
        ctx.permission_rules,
        &.{},
        permission_state,
        if (mcp_view) |*view| view else null,
    );
}

const AskUsageProblem = union(enum) {
    none,
    flag: cli_flags.Failure,
    invalid_value: struct { flag: []const u8, value: []const u8 },
    config: cli_config.OverrideProblem,
    resume_folder: []const u8,
};

const AskFlag = enum {
    config,
    permission_mode,
    ask,
    auto,
    full_access,
    yolo,
    provider,
    model,
    effort,
    fast,
    no_fast,
    ultrafast,
    no_ultrafast,
    provider_order,
    provider_strict,
    no_provider_strict,
    image,
    system,
    json,
    stream_events,
    quiet,
    prompt_permissions,
    timeout,
    no_save,
    no_color,
    @"resume",
    resume_id,
};

const ask_flag_ids = cli_flags.idTable(AskFlag, builtin_commands.ask_options);

fn parseAskOptions(alloc: Allocator, args: []const [:0]const u8, stdin: StdinSource, problem: *AskUsageProblem) !AskOptions {
    var opts: AskOptions = .{ .prompt = &.{} };
    errdefer opts.deinit(alloc);

    var prompt_parts: std.ArrayList([]const u8) = .empty;
    defer prompt_parts.deinit(alloc);

    var parser = cli_flags.Parser.init(builtin_commands.ask_options, args);
    while (parser.next() catch {
        problem.* = .{ .flag = parser.failure.? };
        return error.InvalidAskArgs;
    }) |item| {
        const match = switch (item) {
            .positional => |text| {
                try prompt_parts.append(alloc, text);
                continue;
            },
            .option => |option| option,
        };
        const value = match.value orelse "";
        const id = ask_flag_ids[match.index].?;
        if (agent_run_flags.fromId(id)) |flag| {
            opts.agent.apply(alloc, flag, value) catch |err| switch (err) {
                error.InvalidAgentRunValue => return invalidAskValue(problem, match, value),
                else => |other| return other,
            };
            continue;
        }
        switch (id) {
            .permission_mode, .ask, .auto, .full_access, .yolo, .provider, .model, .effort, .fast, .no_fast, .ultrafast, .no_ultrafast, .provider_order, .provider_strict, .no_provider_strict => unreachable,
            .image => try opts.image_paths.append(alloc, try alloc.dupe(u8, value)),
            .system => {
                const owned_prompt = try alloc.dupe(u8, value);
                if (opts.system_prompt_override) |old| alloc.free(old);
                opts.system_prompt_override = owned_prompt;
            },
            .json => {
                opts.json_output = true;
                opts.stream_events = false;
            },
            .stream_events => {
                opts.stream_events = true;
                opts.json_output = false;
            },
            .quiet => opts.quiet = true,
            .prompt_permissions => opts.prompt_permissions = true,
            .timeout => opts.timeout_ms = parseTimeoutMs(value) orelse
                return invalidAskValue(problem, match, value),
            .no_save => opts.no_save = true,
            .no_color => opts.no_color = true,
            .@"resume" => {
                const target = std.mem.trim(u8, value, " \t\r\n");
                if (target.len == 0) return invalidAskValue(problem, match, value);
                const next = try parseAskResumeTarget(alloc, problem, target);
                if (opts.resume_target) |*previous| freeAskResumeTarget(alloc, previous);
                opts.resume_target = next;
            },
            .resume_id => unreachable,
            .config => {
                var override_problem: cli_config.OverrideProblem = .none;
                const override = cli_config.parseOverride(value, &override_problem) catch {
                    problem.* = .{ .config = override_problem };
                    return error.InvalidAskArgs;
                };
                try opts.settings_overrides.append(alloc, override);
            },
        }
    }

    if (prompt_parts.items.len > 0) {
        opts.prompt = try joinPromptSlices(alloc, prompt_parts.items);
    } else {
        opts.prompt = try readPromptFromStdinSource(alloc, stdin);
    }
    if (!text_utils.isModelSafeText(opts.prompt)) return error.InvalidPromptText;
    if (opts.no_save and opts.resume_target != null) return error.NoSaveResumeConflict;

    return opts;
}

fn writeAskUsageProblem(alloc: Allocator, deps: RunDeps, problem: AskUsageProblem) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    switch (problem) {
        .none => return,
        .flag => |failure| {
            try out.writer.writeAll("fx ask: ");
            try failure.write(&out.writer);
            try flag_placement.writeLaunchFlagHint(&out.writer, "ask", failure);
        },
        .invalid_value => |bad| try out.writer.print("fx ask: invalid value for {s}: {f}", .{ bad.flag, text_utils.terminalSafe(bad.value) }),
        .config => |bad| {
            const message = try cli_config.formatOverrideProblem(alloc, bad);
            defer alloc.free(message);
            try out.writer.print("fx ask: {s}", .{message});
        },
        .resume_folder => |folder| try out.writer.print("fx ask: {f} is not a session folder in this profile", .{text_utils.terminalSafe(folder)}),
    }
    try out.writer.writeByte('\n');
    try deps.write_stderr(deps.stderr_ctx, out.written());
}

fn parseAskResumeTarget(alloc: Allocator, problem: *AskUsageProblem, target: []const u8) !ResumeTarget {
    if (std.mem.eql(u8, target, "last")) return .last;
    if (!std.mem.startsWith(u8, target, "/")) return .{ .id = try alloc.dupe(u8, target) };
    const id = session_adapter.sessionIdFromProfileFolder(alloc, io_mod.homeDir(), target) catch |err| switch (err) {
        error.NotSessionFolder => {
            problem.* = .{ .resume_folder = target };
            return error.InvalidAskArgs;
        },
        error.OutOfMemory => return err,
    };
    return .{ .id = id };
}

fn freeAskResumeTarget(alloc: Allocator, target: *ResumeTarget) void {
    switch (target.*) {
        .last => {},
        .id => |id| alloc.free(@constCast(id)),
    }
}

fn invalidAskValue(problem: *AskUsageProblem, match: cli_flags.Match, value: []const u8) error{InvalidAskArgs} {
    problem.* = .{ .invalid_value = .{
        .flag = cli_flags.flagName(builtin_commands.ask_options.flag(match.index)),
        .value = value,
    } };
    return error.InvalidAskArgs;
}

fn emitHeadlessYoloWarning(alloc: Allocator, options: RunOptions) !void {
    if (options.color_enabled and options.deps.stderr_is_tty(options.deps.stderr_ctx)) {
        try options.deps.write_stderr(
            options.deps.stderr_ctx,
            "\x1b[38;5;252m" ++ permissions.yolo_warning_text ++ "\x1b[0m\n",
        );
    } else {
        try options.deps.write_stderr(options.deps.stderr_ctx, permissions.yolo_warning_text ++ "\n");
    }

    var attempt = options.deps.persist_yolo_acknowledgment(alloc);
    defer attempt.deinit(alloc);
    switch (attempt) {
        .outcome => {},
        .failure => |failure| {
            var message: std.Io.Writer.Allocating = .init(alloc);
            defer message.deinit();
            try message.writer.print(
                "fx ask: failed to save full access acknowledgment: {s}\n",
                .{@errorName(failure.err)},
            );
            try options.deps.write_stderr(options.deps.stderr_ctx, message.written());
        },
    }
}

fn persistYoloAcknowledgmentDefault(alloc: Allocator) config_runtime.CommitAttempt {
    return config_runtime.attemptUserPreferences(
        alloc,
        .{ .yolo_acknowledged = true },
    );
}

const ParseErrorMode = enum { text, json, stream_events };

fn parseErrorModeFromArgs(args: []const [:0]const u8) ParseErrorMode {
    var mode: ParseErrorMode = .text;
    var parser = cli_flags.Parser.init(builtin_commands.ask_options, args);
    while (true) {
        const item = (parser.next() catch continue) orelse break;
        const match = switch (item) {
            .positional => continue,
            .option => |option| option,
        };
        const id = ask_flag_ids[match.index] orelse continue;
        switch (id) {
            .json => mode = .json,
            .stream_events => mode = .stream_events,
            else => {},
        }
    }
    return mode;
}

fn parseTimeoutMs(raw: []const u8) ?usize {
    const seconds = std.fmt.parseInt(usize, raw, 10) catch return null;
    return std.math.mul(usize, seconds, std.time.ms_per_s) catch null;
}

fn joinPromptSlices(alloc: Allocator, args: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (args, 0..) |arg, idx| {
        if (idx > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(arg);
    }
    return try out.toOwnedSlice();
}

fn readPromptFromStdinSource(alloc: Allocator, stdin: StdinSource) ![]u8 {
    return readPromptFromStdinSourceWithLimit(alloc, stdin, stdin_prompt_resource_byte_limit);
}

fn readPromptFromStdinSourceWithLimit(
    alloc: Allocator,
    stdin: StdinSource,
    resource_byte_limit: usize,
) ![]u8 {
    const input = switch (stdin) {
        .real => blk: {
            if (terminal_hangup.terminalHungUp(std.Io.File.stdin().handle)) return error.TerminalHungUp;
            if (try std.Io.File.stdin().isTty(io_mod.getIo())) return error.MissingPrompt;
            break :blk try readPromptFromStdin(alloc, resource_byte_limit);
        },
        .tty => return error.MissingPrompt,
        .bytes => |bytes| blk: {
            if (bytes.len > resource_byte_limit) return error.PromptResourceLimitExceeded;
            break :blk try alloc.dupe(u8, bytes);
        },
        .read_error => return error.PromptInputReadFailed,
    };
    errdefer alloc.free(input);

    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return error.MissingPrompt;
    if (trimmed.len == input.len) return input;

    const owned = try alloc.dupe(u8, trimmed);
    alloc.free(input);
    return owned;
}

fn readPromptFromStdin(alloc: Allocator, resource_byte_limit: usize) ![]u8 {
    return readPromptFromFile(alloc, std.Io.File.stdin(), resource_byte_limit);
}

fn readPromptFromFile(alloc: Allocator, file: std.Io.File, resource_byte_limit: usize) ![]u8 {
    const detection_limit = std.math.add(usize, resource_byte_limit, 1) catch
        return error.PromptResourceLimitExceeded;
    var prompt_file = file;
    var reader_err: ?anyerror = null;
    const input = io_mod.readFileToEndWithReaderErr(alloc, &prompt_file, detection_limit, &reader_err) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.PromptResourceLimitExceeded,
        else => {
            if (terminal_hangup.lineReadGone(file.handle, error.ReadFailed, reader_err)) return error.TerminalHungUp;
            return error.PromptInputReadFailed;
        },
    };
    if (input.len == 0 and terminal_hangup.terminalInputGone(file.handle)) {
        alloc.free(input);
        return error.TerminalHungUp;
    }
    return input;
}

fn renderTurnStartEventJson(
    alloc: Allocator,
    session_id: []const u8,
    model: []const u8,
    provider: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"type\":\"turn_start\",\"session_id\":");
    try text_utils.writeJsonCompact(session_id, &out.writer);
    try out.writer.writeAll(",\"model\":");
    try text_utils.writeJsonCompact(model, &out.writer);
    try out.writer.writeAll(",\"provider\":");
    try text_utils.writeJsonCompact(provider, &out.writer);
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

fn renderToolStartEventJson(
    alloc: Allocator,
    call_id: []const u8,
    name: []const u8,
    target: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"type\":\"tool_start\",\"call_id\":");
    try text_utils.writeJsonCompact(call_id, &out.writer);
    try out.writer.writeAll(",\"name\":");
    try text_utils.writeJsonCompact(name, &out.writer);
    try out.writer.writeAll(",\"target\":");
    try text_utils.writeJsonCompact(target, &out.writer);
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

fn renderToolEndEventJson(
    alloc: Allocator,
    call_id: []const u8,
    name: []const u8,
    status: []const u8,
    err_text: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"type\":\"tool_end\",\"call_id\":");
    try text_utils.writeJsonCompact(call_id, &out.writer);
    try out.writer.writeAll(",\"name\":");
    try text_utils.writeJsonCompact(name, &out.writer);
    try out.writer.writeAll(",\"status\":");
    try text_utils.writeJsonCompact(status, &out.writer);
    if (err_text) |text| {
        try out.writer.writeAll(",\"error\":");
        try text_utils.writeJsonCompact(text, &out.writer);
    }
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

fn renderResultObject(alloc: Allocator, result: PromptRunResult, stream_events: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    try out.writer.writeAll(if (stream_events) "{\"type\":\"result\"," else "{");
    try writeFinalJsonFields(&out.writer, result);
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

fn writeFinalJsonFields(writer: *std.Io.Writer, result: PromptRunResult) !void {
    try writer.writeAll("\"output\":");
    try text_utils.writeJsonCompact(result.assistant_output, writer);
    try writer.writeAll(",\"final_output\":");
    try text_utils.writeJsonCompact(result.final_output, writer);
    try writer.print(",\"exit_code\":{d}", .{result.exit_code});
    try writer.writeAll(",\"model\":");
    try text_utils.writeJsonCompact(result.model, writer);
    if (result.served_model.len > 0) {
        try writer.writeAll(",\"served_model\":");
        try text_utils.writeJsonCompact(result.served_model, writer);
    }
    try writer.writeAll(",\"resolved_provider\":");
    if (result.resolved_provider.len > 0) {
        try text_utils.writeJsonCompact(result.resolved_provider, writer);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"session_id\":");
    try text_utils.writeJsonCompact(result.session_id, writer);
    try writer.print(",\"steps\":{d}", .{result.step_count});
    try writer.writeAll(",\"tool_calls\":[");
    for (result.tool_calls, 0..) |tc, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(tc.name, writer);
        try writer.writeAll(",\"status\":");
        try text_utils.writeJsonCompact(tc.status, writer);
        if (tc.action) |action| {
            try writer.writeAll(",\"action\":");
            try text_utils.writeJsonCompact(@tagName(action), writer);
        }
        if (tc.error_category) |category| {
            try writer.writeAll(",\"error\":{\"category\":");
            try text_utils.writeJsonCompact(@tagName(category), writer);
            try writer.writeAll(",\"code\":");
            try text_utils.writeJsonCompact(
                tc.error_code orelse "tool_failed",
                writer,
            );
            try writer.writeByte('}');
        }
        if (tc.command_result_json) |json| {
            try writer.writeAll(",\"command_result\":");
            try writer.writeAll(json);
        }
        if (tc.ask_question_text) |text| {
            try writer.writeAll(",\"question\":");
            try text_utils.writeJsonCompact(text, writer);
        }
        if (tc.web_search_completion) |completion| {
            try writer.print(",\"web_search\":{{\"searches\":{d},\"duration_ms\":{d}}}", .{ completion.searches, completion.duration_ms });
        }
        if (tc.web_fetch_completion) |completion| {
            try writer.writeAll(",\"web_fetch\":{\"url\":");
            try text_utils.writeJsonCompact(completion.url(), writer);
            try writer.print(",\"bytes\":{d},\"status\":{d},\"duration_ms\":{d},\"cache_hit\":{s},\"artifact\":\"{s}\"}}", .{
                completion.bytes,
                completion.status,
                completion.duration_ms,
                if (completion.cache_hit) "true" else "false",
                @tagName(completion.artifact_state),
            });
        }
        try writer.writeAll("}");
    }
    try writer.writeAll("],\"usage\":");
    try writeUsageJson(writer, result.usage);
    if (result.subagents.len > 0) {
        try writer.writeAll(",\"subagents\":[");
        for (result.subagents, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            if (entry.name) |name| {
                try text_utils.writeJsonCompact(name, writer);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"id\":");
            try text_utils.writeJsonCompact(entry.id, writer);
            try writer.writeAll(",\"usage\":");
            try writeUsageJson(writer, entry.usage);
            try writer.writeByte('}');
        }
        try writer.writeByte(']');
    }
    if (result.error_code) |error_code| {
        try writer.writeAll(",\"error\":");
        try text_utils.writeJsonCompact(error_code, writer);
    }
    if (result.auth_failure) |failure| {
        try writer.writeAll(",\"auth_failure\":");
        try failure.writeJson(writer);
    }
    if (result.recovery) |recovery| {
        var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        try writer.writeAll(",\"recovery\":");
        try recovery.report(&label_buf).writeJson(writer);
    }
    if (result.isPartial()) {
        try writer.writeAll(",\"partial\":true");
    }
    try writer.writeAll(",\"notices\":[");
    for (result.notices, 0..) |notice, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"topic\":");
        try text_utils.writeJsonCompact(notice.topic, writer);
        try writer.writeAll(",\"tone\":");
        try text_utils.writeJsonCompact(notice.tone, writer);
        try writer.writeAll(",\"text\":");
        try text_utils.writeJsonCompact(notice.text, writer);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
    if (result.notices_dropped > 0) {
        try writer.print(",\"notices_dropped\":{d}", .{result.notices_dropped});
    }
}

fn writeUsageJson(writer: *std.Io.Writer, usage: types.Usage) !void {
    try writer.writeAll("{\"input_tokens\":");
    try text_utils.writeJsonCompact(usage.input_tokens, writer);
    try writer.writeAll(",\"output_tokens\":");
    try text_utils.writeJsonCompact(usage.output_tokens, writer);
    if (usage.cache_read_tokens) |tokens| try writer.print(",\"cache_read_tokens\":{d}", .{tokens});
    if (usage.cache_write_tokens) |tokens| try writer.print(",\"cache_write_tokens\":{d}", .{tokens});
    try writer.writeAll("}");
}

fn toCorePermissionMode(mode: anytype) PermissionMode {
    return switch (mode) {
        .ask => .ask,
        .auto => .auto,
        .yolo => .yolo,
    };
}

fn takeCorePermissionRules(_: Allocator, startup: *startup_state.StartupState) !types.PermissionRuleSet {
    return startup.takePermissionRules();
}

fn applyAskThemeChoice(settings_theme: ?[]const u8) void {
    var configured: ?[]const u8 = settings_theme;
    if (io_mod.getenv("FX_THEME")) |value| {
        if (value.len > 0) configured = value;
    }
    const value = if (configured) |text| themes.parseValue(text) orelse return else return;
    switch (value) {
        inline .light, .dark => |_, tag| {
            shared_theme.setSource(null, if (tag == .light) .light else .dark);
            ui_render.initTheme(tag == .light, null);
        },
        .off => {
            shared_theme.setSource(null, .off);
            ui_render.applyTheme(shared_theme.off(false), null);
        },
        .named => |name| shared_theme.setSource(name, .none),
        .fx => {},
    }
}

fn loadStartupStateDefault(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    settings_overrides: []const config_runtime.SettingOverride,
) !startup_state.StartupState {
    return startup_state.loadStartupStateForRunWithOverrides(
        alloc,
        transport,
        secret_store,
        default_model,
        default_agent_step_limit,
        .local,
        provider_override,
        model_override,
        settings_overrides,
    );
}

fn initializeSessionStoresDefault(ctx: *AskContext) !void {
    try ctx.initializeSessionStores();
}

fn processQueuedPromptDefault(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, config: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    return agent_runtime.processAgentPrompt(agent, deps, semantic_presentation, lifecycle, config, job);
}

fn promptRealPermissionApproval(
    _: ?*anyopaque,
    stderr_ctx: ?*anyopaque,
    write_stderr: WriteFn,
    label: []const u8,
    attention_ctx: ?*anyopaque,
    notify_attention: NotifyAttentionFn,
) !PermissionApprovalPromptResult {
    const zio = io_mod.getIo();
    const stdin_tty = std.Io.File.stdin().isTty(zio) catch false;
    if (terminal_hangup.terminalHungUp(std.Io.File.stdin().handle)) return error.TerminalHungUp;
    if (!stdin_tty) return .unavailable;

    try write_stderr(stderr_ctx, "fx wants to run:\n  ");
    try write_stderr(stderr_ctx, label);
    try write_stderr(stderr_ctx, "\n\nApprove? [y/N] ");
    notify_attention(attention_ctx);

    var read_buf: [256]u8 = undefined;
    var reader = std.Io.File.stdin().reader(zio, &read_buf);
    const line = reader.interface.takeDelimiter('\n') catch |err| {
        if (terminal_hangup.lineReadGone(std.posix.STDIN_FILENO, err, reader.err)) return error.TerminalHungUp;
        return .deny;
    };
    if (line == null and terminal_hangup.terminalInputGone(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
    const answer = std.mem.trim(u8, line orelse "", " \t\r\n");
    if (answer.len == 1 and (answer[0] == 'y' or answer[0] == 'Y')) return .approve;
    return .deny;
}

fn realStderrIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stderr().isTty(io_mod.getIo()) catch false;
}

fn realStdinIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stdin().isTty(io_mod.getIo()) catch false;
}

fn realStdinHungUp(_: ?*anyopaque) bool {
    if (comptime host_target.is_wasm) return false;
    return terminal_hangup.terminalHungUp(std.posix.STDIN_FILENO);
}

fn realStdoutIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stdout().isTty(io_mod.getIo()) catch false;
}

fn classifyRealOutputError(fd: std.posix.fd_t, err: anyerror, fallback: anyerror) anyerror {
    if (err == error.BrokenPipe) return error.OutputReaderGone;
    if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
    return fallback;
}

fn writeRealStdout(_: ?*anyopaque, text: []const u8) !void {
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        debug_trace.logf("core", "ask output write failed err={s}", .{@errorName(err)});
        return classifyRealOutputError(std.posix.STDOUT_FILENO, err, error.OutputWriteFailed);
    };
}

fn writeRealStderr(_: ?*anyopaque, text: []const u8) !void {
    std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        return classifyRealOutputError(std.posix.STDERR_FILENO, err, err);
    };
}

const TestCapture = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *TestCapture, alloc: Allocator) void {
        self.bytes.deinit(alloc);
    }

    fn write(raw_ctx: ?*anyopaque, text: []const u8) !void {
        const self: *TestCapture = @ptrCast(@alignCast(raw_ctx.?));
        try self.bytes.appendSlice(std.testing.allocator, text);
    }
};

const AskAttentionCapture = struct {
    calls: usize = 0,
    turn_id: u64 = 0,
    kind: ?hooks.AttentionKind = null,

    fn run(raw: *anyopaque, input: hooks.AttentionRequiredInput) hooks.HandlerError!void {
        const self: *AskAttentionCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.turn_id = input.invocation.turn_id orelse 0;
        self.kind = input.kind;
    }
};

const testRecoveryText = types.testRecoveryText;

const TestAskHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*TestAskHome {
        const self = try alloc.create(TestAskHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        try self.map.put("HOME", home);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestAskHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const RefusedStderr = struct {
    written: usize = 0,

    fn write(raw_ctx: ?*anyopaque, text: []const u8) !void {
        const self: *RefusedStderr = @ptrCast(@alignCast(raw_ctx.?));
        self.written += text.len;
        return error.OutputWriteFailed;
    }
};

const OutsideLockRace = struct {
    stderr_calls: std.atomic.Value(usize) = .init(0),
    leaked_writes: std.atomic.Value(usize) = .init(0),
    second_may_start: std.Io.Event = .unset,
    second_done: std.Io.Event = .unset,
    free_blocked: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),

    fn timeout() std.Io.Timeout {
        return .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } };
    }

    fn writeStderr(raw_ctx: ?*anyopaque, _: []const u8) !void {
        const self: *OutsideLockRace = @ptrCast(@alignCast(raw_ctx.?));
        if (self.stderr_calls.fetchAdd(1, .seq_cst) == 0) {
            self.second_may_start.set(std.testing.io);
        } else {
            _ = self.leaked_writes.fetchAdd(1, .seq_cst);
        }
        return error.TerminalHungUp;
    }

    const gate_vtable: std.mem.Allocator.VTable = .{
        .alloc = gateAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = gateFree,
    };

    fn allocator(self: *OutsideLockRace) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &gate_vtable };
    }

    fn gateAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn gateFree(raw_ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *OutsideLockRace = @ptrCast(@alignCast(raw_ctx));
        if (!self.free_blocked.swap(true, .seq_cst)) {
            self.second_done.waitTimeout(std.testing.io, timeout()) catch self.timed_out.store(true, .seq_cst);
        }
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

const ScriptedStdin = struct {
    lines: []const []const u8,
    next: usize = 0,

    fn read(raw_ctx: ?*anyopaque, alloc: Allocator) anyerror![]u8 {
        const self: *ScriptedStdin = @ptrCast(@alignCast(raw_ctx.?));
        if (self.next >= self.lines.len) return error.EndOfStream;
        defer self.next += 1;
        return alloc.dupe(u8, self.lines[self.next]);
    }
};

const RecordingTree = struct {
    closed: bool = false,

    fn closeTree(self: *RecordingTree) void {
        self.closed = true;
    }
};

const CancelBeforeGatedCodexSend = struct {
    cancel: *std.atomic.Value(bool),

    fn provider(self: *CancelBeforeGatedCodexSend) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, _: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *CancelBeforeGatedCodexSend = @ptrCast(@alignCast(raw.?));
        const gate = request.send_gate orelse return error.TestUnexpectedResult;
        self.cancel.store(true, .seq_cst);
        if (gate.cancelBeforeSend()) return error.Cancelled;
        return error.TestUnexpectedResult;
    }
};
