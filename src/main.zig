const std = @import("std");
const agents = @import("core/agents/agents.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("core/shared/io.zig");
const hooks_host = @import("core/hooks_host/hooks_host.zig");
const self_exe = @import("core/shared/self_exe.zig");
const profile_paths = @import("core/shared/profile_paths.zig");
const terminal_env = @import("core/shared/terminal_env.zig");
const env_settings = @import("core/config/env_settings.zig");
const pgso_inflate = @import("core/shared/pgso_inflate.zig");

comptime {
    if (!build_options.libfx) {
        _ = &pgso_inflate.__pgso_inflate_once;
    }
}

pub const version = "0.0.19";

pub const panic = if (builtin.is_test)
    std.debug.FullPanic(std.debug.defaultPanic)
else if (builtin.optimize == .debug)
    std.debug.FullPanic(crash_panic.handle)
else
    crash_panic.SimplePanic(crash_panic.handle);
pub const debug = struct {
    pub const handleSegfault = if (builtin.is_test) std.debug.defaultHandleSegfault else crash_panic.handleSegfault;
};

const app_lifecycle = @import("core/app/app_lifecycle.zig");
const provider_runtime = @import("core/app/provider_runtime.zig");
const auth_runtime = @import("core/auth/auth_runtime.zig");
const command_auth = if (build_options.libfx) struct {} else @import("core/auth/command_auth.zig");
const api_key_validator = @import("core/auth/api_key_validator.zig");
const oauth_transport = @import("core/auth/oauth_transport.zig");
const js_host_auth = @import("core/auth/js_host_auth.zig");
const js_host_clipboard = @import("core/hosts/js_host_clipboard.zig");
const credentials = @import("core/auth/credentials.zig");
const secret = @import("core/auth/secret.zig");
const model_cache_runtime = @import("core/app/model_cache_runtime.zig");
const personal_shortcut_runtime = @import("core/app/personal_shortcut_runtime.zig");
const usage = @import("usage/usage.zig");
const usage_host = @import("core/app/usage_host.zig");
const credits_lookup = @import("core/gateway/credits_lookup.zig");
const token_pass_check = @import("core/gateway/token_pass_check.zig");
const token_pass_runtime = @import("core/app/token_pass_runtime.zig");
const app_auth_runtime = @import("core/app/app_auth_runtime.zig");
const app_host_config_runtime = @import("core/app/app_host_config_runtime.zig");
const app_entry_runtime = @import("core/app/app_entry_runtime.zig");
const crash_panic = @import("core/app/crash_panic.zig");
const acp_runner = @import("core/cli/acp_runner.zig");
const closer = @import("core/agent/runtime/closer.zig");
const acp_server = @import("acp/server.zig");
const app_input_runtime = @import("core/app/app_input_runtime.zig");
const input_full_transcript_runtime = @import("core/app/input_full_transcript_runtime.zig");
const input_submit_runtime = @import("core/app/input_submit_runtime.zig");
const core_input_runtime = @import("core/input/runtime.zig");
const app_bootstrap_runtime = @import("core/app/app_bootstrap_runtime.zig");
const sandbox_policy = @import("core/runner/runner.zig");
const rex_rename = @import("core/rex_rename/rex_rename.zig");
const app_notification_runtime = @import("core/app/app_notification_runtime.zig");
const app_permission_runtime = @import("core/app/app_permission_runtime.zig");
const app_process_runtime = @import("core/app/app_process_runtime.zig");
const prompt_history_runtime = @import("core/app/prompt_history_runtime.zig");
const app_agent_runtime = @import("core/app/app_agent_runtime.zig");
const skill_loading = @import("core/skills/skill_loading.zig");
const app_render_runtime = @import("core/app/app_render_runtime.zig");
const app_session_runtime = @import("core/app/app_session_runtime.zig");
const app_upgrade_runtime = @import("core/app/app_upgrade_runtime.zig");
const app_worker_runtime = @import("core/app/app_worker_runtime.zig");
const app_agents_runtime = @import("core/app/app_agents_runtime.zig");
const app_monitor_runtime = @import("core/app/app_monitor_runtime.zig");
const render_input = @import("ui/footer/render_input.zig");
const app_profile_runtime = @import("core/app/app_profile_runtime.zig");
const app_theme_runtime = @import("core/app/app_theme_runtime.zig");
const app_instances_runtime = @import("core/app/app_instances_runtime.zig");
const profiles = @import("core/profiles/profiles.zig");
const app_workspace_runtime = @import("core/app/app_workspace_runtime.zig");
const terminal_clipboard_runtime = @import("core/app/terminal_clipboard_runtime.zig");
const app_callbacks = @import("core/app/app_callbacks.zig");
const app_commands = @import("core/app/app_commands.zig");
const trace_report = @import("core/app/trace_report.zig");
const context_contract = @import("core/workspace/context_contract.zig");
const statusline_identity = @import("core/workspace/statusline_identity.zig");
const agent_steps = @import("core/config/agent_steps.zig");
const config_runtime = @import("core/config/config_runtime.zig");
const model_provider = @import("core/config/model_provider.zig");
const js_host_prompt_history = @import("core/session/js_host_prompt_history.zig");
const model_capabilities = @import("core/config/model_capabilities.zig");
const prompt_policy = @import("core/config/prompt_policy.zig");
const builtin_commands = @import("builtins/commands.zig");
const command_specs = @import("core/slash_commands/command_specs.zig");
const builtin_context = @import("builtins/context.zig");
const builtin_gateway = @import("builtins/gateway.zig");
const builtin_providers = @import("builtins/providers.zig");
const gateway_provider = @import("core/gateway/gateway_provider.zig");
const provider_set = @import("core/gateway/provider_set.zig");
const provider_catalog = @import("core/auth/provider_catalog.zig");
const vercel_model_policy = @import("gateway/vercel_model_policy.zig");
const model_catalog = @import("core/gateway/model_catalog.zig");
const agent_stream_provider = @import("core/agent/stream_provider.zig");
const builtin_hooks = @import("builtins/hooks.zig");
const builtin_mcp = @import("builtins/mcp.zig");
const builtin_modes = @import("builtins/modes.zig");
const builtin_skills = @import("builtins/skills.zig");
const host = @import("core/hosts/host.zig");
const host_runtime_profile = @import("core/hosts/runtime_profile.zig");
const js_host_url_opener = @import("core/hosts/js_host_url_opener.zig");
const js_host_workspace = @import("core/hosts/js_host_workspace.zig");
const host_target = @import("core/hosts/target.zig");
const native_host = @import("core/hosts/native.zig");
const debug_trace = @import("core/shared/debug_trace.zig");
const file_index_mod = @import("core/workspace/file_index.zig");
const mcp_host = @import("core/mcp_host/host.zig");
const mcp_access_policy = @import("core/mcp/access_policy.zig");
const app_mcp_runtime = @import("core/app/app_mcp_runtime.zig");
const app_hook_job_runtime = @import("core/app/app_hook_job_runtime.zig");
const app_folder_trust_runtime = @import("core/app/app_folder_trust_runtime.zig");
const app_hook_gate_runtime = @import("core/app/app_hook_gate_runtime.zig");
const app_mods_runtime = if (build_options.libfx) struct {} else @import("core/app/app_mods_runtime.zig");
const skill_commands = @import("core/skills/skill_commands.zig");
const skill_runtime = @import("core/skills/skill_runtime.zig");
const cli_surface = @import("core/cli/cli_surface.zig");
const hooks = @import("core/hooks/hooks.zig");
const subagent_domain = @import("core/subagent/domain.zig");
const subagent_execution = @import("core/subagent/execution.zig");
const subagent_reports = @import("core/subagent/reports.zig");
const agent_frame = @import("core/shared/agent_frame.zig");
const subagent_tool_host = @import("core/subagent/tool_host.zig");
const types = @import("core/shared/types.zig");
const text_utils = @import("core/shared/text_utils.zig");
const image_attachments = @import("core/images/image_attachments.zig");
const clipboard_read_mod = @import("core/images/clipboard_read.zig");
const permissions = @import("core/permissions/permissions.zig");
const command_runner = @import("core/execution/command_runner.zig");
const command_admission = @import("core/permissions/command_admission.zig");
const permission_auto_classifier = @import("core/permissions/auto_classifier.zig");
const agent_runtime = @import("core/agent/agent_runtime.zig");
const assistant_presentation = @import("core/agent/assistant_presentation.zig");
const auto_upgrade = @import("core/upgrade/auto_upgrade.zig");
const update_target = @import("core/upgrade/update_target.zig");

const compiled_update_channel = update_target.Channel.parse(build_options.update_channel) orelse
    @compileError("invalid compiled update channel");
const shell_process_provider = @import("tools/shell/process_provider.zig");
const process_provider = @import("core/execution/process_provider.zig");
const terminal_client_runtime = @import("core/terminal/client.zig");
const terminal_native_session = @import("core/terminal/native_session.zig");
const shell_resolver = @import("core/terminal/shell_resolver.zig");
const rush_embed = @import("rush_app");
const mcp_owner = mcp_host.owner;
const session_runtime = @import("core/session/session.zig");
const session_codec = @import("core/session/session_codec.zig");
const session_child_store = @import("core/session/session_child_store.zig");
const builtin_tools = @import("builtins/tools.zig");
const shell_projection = @import("builtins/shell_projection.zig");
const browser_workspace_tools = @import("builtins/browser_workspace_tools.zig");
const browser_capabilities = @import("core/hosts/browser_capabilities.zig");
const tool_admission = @import("core/tooling/tool_admission.zig");
const tool_projection = @import("core/tooling/tool_projection.zig");
const command_output_content = @import("core/tooling/command_output_content.zig");
const tool_dispatch = @import("core/tooling/tool_dispatch.zig");
const tool_set_contract = @import("core/tooling/tool_set.zig");
const tool_mcp_runtime = @import("core/tooling/tool_mcp_runtime.zig");
const tool_runtime = @import("core/tooling/tool_runtime.zig");
const web_fetch_runtime = @import("core/tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("core/tooling/web_search_runtime.zig");
const worker_runtime = @import("core/agent/worker_runtime.zig");
const continuation = @import("core/continuation/continuation.zig");
const question_prompt = @import("core/agent/question_prompt.zig");
const wait_card = @import("core/agent/wait_card.zig");
const input_completion_runtime = @import("core/app/input_completion_runtime.zig");
const gateway_client = @import("gateway/client.zig");
const http_pool = @import("core/shared/http_pool.zig");
const js_host_stream_provider = @import("gateway/js_host_stream_provider.zig");
const js_host_model_catalog = @import("gateway/js_host_model_catalog.zig");
const url_opener = @import("core/hosts/url_opener.zig");
const event_loop = @import("ui/event_loop.zig");
const loop_timeout = @import("ui/loop_timeout.zig");
const footer_runtime = @import("ui/footer/runtime.zig");
const ui_input = @import("ui/input/runtime.zig");
const input_action = @import("core/input/input_action.zig");
const paste_framing = @import("core/input/paste_framing.zig");
const registered_entities = @import("core/input/registered_entities.zig");
const ui_render = @import("ui/render.zig");
const shell_runtime = @import("ui/shell_runtime.zig");
const cursor_probe = @import("ui/terminal/cursor_probe.zig");
const ui_program_status = @import("ui/terminal/program_status.zig");
const ui_program_resume = @import("ui/terminal/program_resume.zig");
const ui_terminal_progress = @import("ui/terminal/terminal_progress.zig");
const rex_rule = @import("core/rex_rule/rex_rule.zig");
const transcript_runtime = @import("ui/transcript/runtime.zig");
const resume_projection = @import("ui/transcript/resume_projection.zig");
const assistant_pacer = @import("ui/assistant/pacer.zig");
const approval_prompt = @import("core/permissions/approval_prompt.zig");
const permission_request = @import("core/permissions/permission_request.zig");

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const Metrics = types.Metrics;
const StreamState = types.StreamState;
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;
const PermissionMode = types.PermissionMode;
const ReasoningEffort = types.ReasoningEffort;
const ToolPermissionDecision = types.ToolPermissionDecision;
const PermissionGrant = types.PermissionGrant;
const PermissionEngine = permissions.PermissionEngine;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const WorkItem = worker_runtime.WorkItem;
const WorkerRuntime = worker_runtime.WorkerRuntime;
const SessionRuntime = session_runtime.SessionRuntime;
const PromptHistoryRuntime = prompt_history_runtime.PromptHistoryRuntime;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const ApprovalPrompt = approval_prompt.ApprovalPrompt;
const ApprovalScreenState = footer_runtime.ApprovalScreenState;
const QuestionPrompt = question_prompt.QuestionPrompt;
const InputRuntime = core_input_runtime.Runtime;
const TerminalInputRuntime = ui_input.Runtime;
const TerminalState = shell_runtime.TerminalState;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const ResumeProjection = resume_projection.ResumeProjection;
const RawEnviron = io_mod.RawEnviron;

const footer_rows: u16 = 4;
const resize_debounce_ms: i64 = 100;
const max_transcript_bytes: usize = 256 * 1024;
const default_max_agent_steps: usize = agent_steps.default_max_agent_steps;
const native_gateway_provider = builtin_gateway.provider;
const max_history_turns = agents.max_history_turns;
const max_list_entries: usize = 100;
const max_read_file_bytes: usize = 50 * 1024;
const max_read_file_lines: usize = 400;
const max_read_file_line_len: usize = 2000;
const max_command_output_bytes: usize = 64 * 1024;
const input_escape_timeout_ms: i64 = 30;

const max_prompt_history: usize = 100;

const ignored_list_entries = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
};

fn dupeUniqueSkillBindingsFromTokens(
    alloc: Allocator,
    skill_tokens: []const registered_entities.SkillTokenSpan,
) ![]worker_runtime.SkillBinding {
    if (skill_tokens.len == 0) return &.{};

    var bindings: std.ArrayList(worker_runtime.SkillBinding) = .empty;
    errdefer {
        for (bindings.items) |binding| {
            alloc.free(binding.name);
            alloc.free(binding.path);
        }
        bindings.deinit(alloc);
    }

    for (skill_tokens) |token| {
        if (token.name.len == 0 or token.path.len == 0) continue;
        if (skillBindingPathSeen(bindings.items, token.path)) continue;

        const name_copy = try alloc.dupe(u8, token.name);
        var path_copy: []u8 = &.{};
        var appended = false;
        errdefer if (!appended) {
            alloc.free(name_copy);
            if (path_copy.len > 0) alloc.free(path_copy);
        };

        path_copy = try alloc.dupe(u8, token.path);
        try bindings.append(alloc, .{
            .name = name_copy,
            .path = path_copy,
        });
        appended = true;
    }

    if (bindings.items.len == 0) {
        bindings.deinit(alloc);
        return &.{};
    }
    return try bindings.toOwnedSlice(alloc);
}

fn skillBindingPathSeen(bindings: []const worker_runtime.SkillBinding, path: []const u8) bool {
    for (bindings) |binding| {
        if (std.mem.eql(u8, binding.path, path)) return true;
    }
    return false;
}

fn dupeSkillDisplaySpansFromTokens(
    alloc: Allocator,
    skill_tokens: []const registered_entities.SkillTokenSpan,
) ![]worker_runtime.SkillDisplaySpan {
    if (skill_tokens.len == 0) return &.{};

    var spans: std.ArrayList(worker_runtime.SkillDisplaySpan) = .empty;
    errdefer {
        for (spans.items) |span| {
            alloc.free(span.name);
            alloc.free(span.path);
        }
        spans.deinit(alloc);
    }

    for (skill_tokens) |token| {
        if (token.name.len == 0 or token.path.len == 0) continue;

        const name_copy = try alloc.dupe(u8, token.name);
        var path_copy: []u8 = &.{};
        var appended = false;
        errdefer if (!appended) {
            alloc.free(name_copy);
            if (path_copy.len > 0) alloc.free(path_copy);
        };

        path_copy = try alloc.dupe(u8, token.path);
        try spans.append(alloc, .{
            .raw_start = token.raw_start,
            .raw_end = token.raw_end,
            .name = name_copy,
            .path = path_copy,
            .display_source = token.display_source,
            .owns_trailing_separator = token.owns_trailing_separator,
        });
        appended = true;
    }

    if (spans.items.len == 0) {
        spans.deinit(alloc);
        return &.{};
    }
    return try spans.toOwnedSlice(alloc);
}

fn promptCardSkillTokensFromDisplaySpans(
    alloc: Allocator,
    skill_display_spans: []const worker_runtime.SkillDisplaySpan,
) ![]registered_entities.SkillTokenSpan {
    if (skill_display_spans.len == 0) return &.{};
    const tokens = try alloc.alloc(registered_entities.SkillTokenSpan, skill_display_spans.len);
    errdefer alloc.free(tokens);
    for (skill_display_spans, 0..) |span, i| {
        tokens[i] = .{
            .raw_start = span.raw_start,
            .raw_end = span.raw_end,
            .name = span.name,
            .path = span.path,
            .display_source = span.display_source,
            .owns_trailing_separator = span.owns_trailing_separator,
        };
    }
    return tokens;
}

var resize_interlock = shell_runtime.ResizeApprovalInterlock{};
const default_context_registry = context_contract.Registry{ .default_provider = builtin_context.provider };
const WorkspaceHostRuntime = if (host_target.is_wasm) js_host_workspace.Runtime else struct {};
const UserHooksSlot = if (host_target.is_wasm) void else ?hooks_host.Runtime;
const selected_host_profile = host_runtime_profile.host;
const app_api_key_validator = if (host_target.is_wasm)
    api_key_validator.unavailable_provider
else
    builtin_gateway.api_key_validator;
const app_oauth_transport = if (selected_host_profile.js_host_auth)
    js_host_auth.oauth_provider
else if (selected_host_profile.native_auth)
    builtin_gateway.oauth_transport_provider
else
    oauth_transport.unavailable_provider;
const app_secret_store = if (host_target.is_wasm)
    host.unavailable_secret_store
else
    native_host.secret_store;
const wasm_skill_root_policy: @import("core/skills/skill_contract.zig").RootPolicy = .{
    .managed_root_source = null,
};
fn currentBuild() update_target.CurrentBuild {
    return .{
        .channel = compiled_update_channel,
        .version = version,
        .revision = build_options.git_commit,
        .build = build_options.build_number,
    };
}

const App = struct {
    pub const app_version = version;
    pub const host_profile = selected_host_profile;
    pub const input_limits = paste_framing.default_input_limits;
    pub const build_update_channel = compiled_update_channel;
    pub const build_revision = build_options.git_commit;
    const Self = @This();
    const AgentAppRuntime = app_agent_runtime.Runtime(Self);
    const AuthAppRuntime = app_auth_runtime.Runtime(Self);
    const TokenPassCheckRuntime = token_pass_runtime.Runtime(Self);
    const HostConfigAppRuntime = app_host_config_runtime.Runtime(Self);
    const BootstrapAppRuntime = app_bootstrap_runtime.Runtime(Self);
    const ProfileAppRuntime = app_profile_runtime.Runtime(Self);
    const InputAppRuntime = app_input_runtime.Runtime(Self);
    const InputFullTranscriptRuntime = input_full_transcript_runtime.Runtime(Self);
    const InputSubmitRuntime = input_submit_runtime.SubmitRuntime(Self);
    const NotificationAppRuntime = app_notification_runtime.Runtime(
        Self,
        builtin_hooks.notifications.provider(Self),
    );
    const HerdrAppRuntime = builtin_hooks.Runtime(Self);
    const RenderAppRuntime = app_render_runtime.Runtime(Self);
    const SessionAppRuntime = app_session_runtime.Runtime(Self);
    const UpgradeAppRuntime = app_upgrade_runtime.Runtime(Self);
    const WorkerAppRuntime = app_worker_runtime.Runtime(Self);
    const AgentsAppRuntime = app_agents_runtime.Runtime(Self);
    const MonitorAppRuntime = app_monitor_runtime.Runtime(Self);
    const InstancesAppRuntime = app_instances_runtime.Runtime(Self);
    const WorkspaceAppRuntime = app_workspace_runtime.Runtime(Self);
    const TerminalClipboardAppRuntime = terminal_clipboard_runtime.Runtime(Self);

    pub fn requestTerminalClipboardImage(self: *Self) !void {
        if (comptime host_target.is_wasm) {
            return;
        } else {
            try TerminalClipboardAppRuntime.request(self);
        }
    }

    pub fn terminalPasteEventsProven(self: *const Self) bool {
        return self.terminal_input_runtime.pasteEventsProven();
    }

    pub fn contextRegistry(self: *const Self) context_contract.Registry {
        var registry = default_context_registry;
        if (comptime host_profile.js_host_workspace) {
            registry.instruction_files = self.workspace_host.instructionFiles();
        }
        return registry;
    }

    pub fn workspaceHostInfo(self: *const Self) ?*const js_host_workspace.Info {
        if (comptime host_profile.js_host_workspace) return self.workspace_host.info();
        return null;
    }

    pub fn workspaceExecutor(self: *const Self) ?js_host_workspace.Executor {
        if (comptime host_profile.js_host_workspace) return self.workspace_host.executor();
        return null;
    }

    pub fn promptPolicy(_: *const Self, agent: *const agents.Agent) prompt_policy.Policy {
        var policy = builtin_context.prompt_policy;
        if (agent.profile.system_prompt) |system_prompt| policy.system_prompt = system_prompt;
        return policy;
    }

    pub fn slashRegistry(self: *const Self) command_specs.SlashRegistry {
        var registry = builtin_commands.slashRegistry();
        registry.argument_groups = .{ self.mcp.host_completion, self.launch_completion.entries, self.theme_catalog.completions() };
        return registry;
    }

    pub fn skillsCommandProvider(_: *const Self) skill_commands.Provider {
        return builtin_skills.command_provider;
    }

    pub fn urlOpener(_: *const Self) host.UrlOpener {
        return if (comptime host_profile.url_opening)
            url_opener.native_opener
        else if (comptime host_profile.js_host_url_open)
            js_host_url_opener.opener
        else
            host.unavailable_url_opener;
    }

    pub fn writeCrashReport(self: *Self, err: anyerror) anyerror!trace_report.SavedCrashReport {
        return trace_report.writeCrashReport(self, err);
    }

    pub fn creditsProvider(self: *const Self) gateway_provider.CreditsProvider {
        return self.providerSet()
            .select(provider_runtime.provider(self))
            .credits orelse gateway_provider.unavailable_credits_provider;
    }

    pub fn agentStreamProvider(self: *const Self, agent: *const agents.Agent) agent_stream_provider.Provider {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .agent_stream_or_unavailable();
    }

    pub fn sessionTitleModel(self: *const Self, agent: *const agents.Agent) ?[]const u8 {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .title_model;
    }

    pub fn providerCatalog(self: *Self, provider: model_provider.ProviderId) ?model_catalog.Provider {
        return self.providerSet().select(provider).model_catalog;
    }

    pub fn providerCredits(self: *const Self, provider: model_provider.ProviderId) ?gateway_provider.CreditsProvider {
        return self.providerSet().select(provider).credits;
    }

    pub fn cooperativeTransportPulse(self: *Self, agent: *agents.Agent) !void {
        if (comptime !host_target.is_wasm) return;
        if (try event_loop.pump_ready_input(
            self.terminal,
            &self.should_exit,
            RenderAppRuntime.eventLoopCallbacks(self),
        )) |exit_cause| {
            if (exit_cause == .input_closed) self.should_exit = true;
            return;
        }
        try WorkerAppRuntime.tick(
            self,
            agent,
            app_callbacks.Bindings(App).workerEventHandlers(agent),
        );
        try self.flushRequestedFrame();
    }

    pub fn secretStore(self: *const Self) host.SecretStore {
        return self.auth.secret_store;
    }

    pub fn clipboard(_: *const Self) host.Clipboard {
        return if (comptime host_profile.clipboard)
            native_host.clipboard
        else if (comptime host_profile.js_host_clipboard)
            js_host_clipboard.clipboard
        else
            host.unavailable_clipboard;
    }

    pub fn terminalTitle(self: *const Self) host.TerminalTitle {
        return ui_render.terminalTitleFor(&self.shell.stdout_file);
    }

    pub fn hasProgramResumeToken() bool {
        return ui_program_resume.keptToken() != null;
    }

    pub fn putProgramResumeToken(environ: *std.process.Environ.Map) !bool {
        return ui_program_resume.putToken(environ);
    }

    pub fn programResumeToken() ?[]const u8 {
        return ui_program_resume.keptToken();
    }

    pub fn programResumeExecutable(buffer: []u8) ?[]const u8 {
        if (ui_program_resume.programName()) |name| return name;
        var fixed = std.heap.FixedBufferAllocator.init(buffer);
        return self_exe.pathForPeerReexec(fixed.allocator()) catch null;
    }

    pub fn writeProgramStatus(self: *Self, report: []const u8) void {
        self.shell.writeProgramStatus(&self.metrics, report);
    }

    pub fn writeTerminalProgress(self: *Self, report: []const u8) void {
        self.shell.writeTerminalProgress(&self.metrics, report);
    }

    pub fn writeProgramResume(self: *Self, report: []const u8) void {
        self.shell.writeProgramResume(&self.metrics, report);
    }

    pub fn clearMonitorRecord(self: *Self) void {
        if (comptime !host_target.is_wasm) {
            if (self.monitor_enabled) MonitorAppRuntime.clearRecord(self);
        }
    }

    pub fn clearProgramResume(self: *Self) void {
        SessionAppRuntime.clearProgramResume(self);
    }

    alloc: Allocator,
    terminal: TerminalState = .{},

    auth: auth_runtime.Runtime = auth_runtime.Runtime.init(
        app_api_key_validator,
        app_oauth_transport,
        app_secret_store,
    ),
    rex_rename: rex_rename.Renamer = .{},
    provider_selection: provider_runtime.Runtime = provider_runtime.Runtime.init(std.heap.c_allocator),
    model_cache: model_cache_runtime.Runtime = model_cache_runtime.Runtime.init(std.heap.c_allocator, builtin_gateway.models_path),
    personal_shortcuts: personal_shortcut_runtime.State = .{},
    usage_dashboard: usage.Dashboard = usage.Dashboard.init(std.heap.c_allocator, usage_host.unset),
    credits_lookup: credits_lookup.Lookup = .{},
    token_pass_check: token_pass_check.State = .{},
    workspace_root: []u8 = &.{},
    workspace_identity: statusline_identity.Runtime = .{},
    workspace_host: WorkspaceHostRuntime = .{},
    workspace: app_workspace_runtime.State = .{},
    permission_engine: PermissionEngine = .{},
    permission_state: app_permission_runtime.State = .{},
    agent_step_limit: usize = default_max_agent_steps,
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{
        .provider = if (host_profile.web_search) builtin_providers.native.gateway.fx_search else null,
    }),
    web_search_models_path: []const u8 = builtin_gateway.models_path,
    lifecycle_runtime: hooks.Runtime = hooks.Runtime.init(std.heap.c_allocator),
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    user_hooks: UserHooksSlot = if (host_target.is_wasm) {} else null,
    notifications: builtin_hooks.notifications.State = .{},
    herdr: builtin_hooks.Client = .{},
    program_status: ui_program_status.Reporter = .{},
    terminal_progress: ui_terminal_progress.Reporter = .{},
    program_resume: ui_program_resume.Reporter = .{},
    rex_rule: rex_rule.Installer = .{},

    prompt_history: PromptHistoryRuntime = .{},
    requested_resume: ?cli_surface.ResumeTarget = null,
    approval_screen: ApprovalScreenState = .{},

    should_exit: bool = false,
    input_runtime: InputRuntime = .{},
    terminal_input_runtime: TerminalInputRuntime = .{},
    clipboard_read: clipboard_read_mod.Runtime = .{},
    main_agent: agents.Agent = .{},
    screen_owner: ?*agents.Agent = null,
    child_agents: std.ArrayList(*app_agents_runtime.ChildAgent) = .empty,
    next_screen_id: u64 = 1,
    restart_phase: worker_runtime.RestartPhase = .{},
    instances: app_instances_runtime.State = .{},
    agent_on_screen: ?*app_agents_runtime.ChildAgent = null,
    main_screen: app_agents_runtime.ScreenSlot = .{},
    question_lender: ?*app_agents_runtime.ChildAgent = null,
    approval_lender: ?*app_agents_runtime.ChildAgent = null,
    wait_card_lender: ?*app_agents_runtime.ChildAgent = null,
    wait_card_enter_guard: wait_card.EnterGuard = .{},
    model_choice_target: ?*agents.Agent = null,
    prompt_order: u64 = 0,
    child_handoffs: app_agents_runtime.Handoffs = .{},
    shell: TranscriptRuntime = .{},
    sandbox_policy: ?*sandbox_policy.Policy = null,
    monitor_enabled: bool = false,
    pacer: assistant_pacer.AssistantPacer = .{},

    terminal_client: terminal_client_runtime.Runtime = .{},

    upgrader: auto_upgrade.AutoUpgrade = .{},
    mcp: app_mcp_runtime.State = .{},
    folder_trust: app_folder_trust_runtime.State = .{},
    hook_job: app_hook_job_runtime.State = .{},
    hook_gate: app_hook_gate_runtime.State = .{},
    mods: if (build_options.libfx) struct {} else app_mods_runtime.State = .{},
    theme_source: @import("core/themes/themes.zig").Source = .{},
    applied_themes: @import("core/shared/theme.zig").AppliedThemes = .{},
    launch_completion: app_profile_runtime.LaunchCompletion = .{},
    theme_catalog: @import("core/themes/themes.zig").Live = .{},
    theme_sync: app_theme_runtime.State = .{},
    skills: skill_runtime.Runtime = .{},
    file_index: file_index_mod.FileIndex = .{},
    context_enabled: bool = true,
    context_limits: config_runtime.context_limits.Values = .{},
    tool_placement: config_runtime.tool_placement.Overrides = .{},
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    fast_mode: bool = false,
    auto_upgrade_enabled: bool = true,
    rex_resume_rule_enabled: bool = true,

    statusline_context: bool = false,
    statusline_session: bool = false,
    session_title_generation: bool = true,
    rex_session_rename_enabled: bool = true,
    cache_warming: bool = true,

    metrics: Metrics = .{},
    pub fn screenAgent(self: anytype) @TypeOf(&self.main_agent) {
        agents.assertLoopThread(@returnAddress());
        return self.screen_owner orelse &self.main_agent;
    }

    pub fn anyMenuOrPickerActive(self: *const Self, agent: *const agents.Agent) bool {
        return RenderAppRuntime.anyMenuOrPickerActive(self, agent);
    }

    pub fn init(
        alloc: Allocator,
        launch: *cli_surface.InteractiveLaunch,
        auth_mode: credentials.AuthMode,
    ) !Self {
        var app = Self{
            .alloc = alloc,
            .auth = undefined,
            .usage_dashboard = undefined,
            .input_runtime = undefined,
            .shell = TranscriptRuntime.init(),
            .lifecycle_runtime = hooks.Runtime.init(alloc),
            .terminal_client = terminal_client_runtime.Runtime.init(if (comptime host_target.is_wasm)
                process_provider.unavailable_provider
            else
                shell_process_provider.provider),

            .main_agent = .{ .session_persistence = undefined, .session = undefined },
        };
        auth_runtime.Runtime.initIntoWithMode(
            &app.auth,
            app_api_key_validator,
            app_oauth_transport,
            app_secret_store,
            auth_mode,
        );
        app.usage_dashboard = usage.Dashboard.init(
            std.heap.c_allocator,
            usage_host.host(io_mod.homeDir() orelse ""),
        );
        app_session_runtime.Persistence.initInto(&app.main_agent.session_persistence);
        InputRuntime.initInto(&app.input_runtime);
        SessionRuntime.initInto(&app.main_agent.session, max_history_turns);
        app.main_agent.worker.trace_agent = "main";
        if (comptime host_profile.js_host_workspace) {
            app.workspace_host = js_host_workspace.Runtime.init(alloc) catch |err| blk: {
                if (err != error.WorkspaceUnavailable) {
                    debug_trace.logf("workspace", "js host workspace unavailable err={s}", .{@errorName(err)});
                }
                break :blk .{};
            };
        }
        if (comptime host_profile.js_host_prompt_history) {
            if (js_host_prompt_history.available()) {
                _ = app.prompt_history.initializeWithProvider(
                    app.prompt_history.enabled,
                    js_host_prompt_history.provider,
                );
            }
        }
        app.shell.notebook.max_transcript_bytes = max_transcript_bytes;
        if (launch.requested_resume) |target| {
            app.requested_resume = target;
            launch.requested_resume = null;
        }
        errdefer if (app.requested_resume) |*target| target.deinit(alloc);
        app.main_agent.submission.launch_prompt = launch.initial_prompt;
        launch.initial_prompt = null;
        errdefer if (app.main_agent.submission.launch_prompt) |prompt| alloc.free(prompt);

        if (launch.modifiers.profile_name) |name| {
            if (comptime host_profile.tools) {
                try ProfileAppRuntime.applyLaunchProfile(&app, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            }
        }
        const launch_profile = &app.main_agent.profile.profile;
        const launch_model = app_profile_runtime.launchModel(
            launch.modifiers.model_override,
            launch.modifiers.provider_override != null,
            config_runtime.modelEnvOverride(),
            launch_profile.model,
        );
        app.terminal_progress.enabled = ui_terminal_progress.supported();
        try BootstrapAppRuntime.bootstrap(
            &app,
            &app.main_agent,
            footer_rows,
            builtin_gateway.default_model,
            default_max_agent_steps,
            handle_sigwinch,
            .{
                .load_mcp_host = if (comptime host_target.is_wasm) null else builtin_mcp.loadHost,
                .skill_root_policy = if (comptime host_target.is_wasm) wasm_skill_root_policy else builtin_skills.root_policy,
                .terminal_title = app.terminalTitle(),
            },
            .{
                .provider = launch.modifiers.provider_override,
                .model = launch_model,
                .effort = launch.modifiers.effort_override orelse launch_profile.effort,
                .model_from_profile = launch.modifiers.model_override == null and launch_model != null,
                .effort_from_profile = launch.modifiers.effort_override == null and launch_profile.effort != null,
                .fast = launch.modifiers.fast_override,
                .ultrafast = launch.modifiers.ultrafast_override,
                .provider_order = launch.modifiers.provider_order_override,
                .provider_strict = launch.modifiers.provider_strict_override,
                .permission_mode = launch.modifiers.permission_override,
                .upgrade_relaunch = launch.upgrade_relaunch != null,
            },
        );
        errdefer app.deinit();
        if (launch.modifiers.profile_name != null) try ProfileAppRuntime.applyLaunchMode(&app);
        try app.instances.seed.captureProfile(alloc, launch.modifiers.profile_name);
        app.instances.launched = 1;
        app.instances.startup_count = launch.modifiers.instances orelse app_instances_runtime.testHookCount();
        try WorkspaceAppRuntime.applyLaunch(
            &app,
            launch.modifiers.additional_directories,
            launch.modifiers.saved_directories_suppressed,
        );
        if (comptime !host_target.is_wasm) {
            app.provider_selection.ensureGatewayHttpPool();
            if (app.provider_selection.selection().provider == .gateway) {
                if (app.provider_selection.gateway_http_pool) |pool| {
                    pool.warmAsync(gateway_client.resolveChatUrlForWarmup(builtin_gateway.agentChatUrl()));
                }
            }
        }
        app.context_limits.applyCommandLine(launch.modifiers.context_limit_overrides);
        app.toolbox_behind = config_runtime.tool_placement.behindToolbox(app.tool_placement, launch.modifiers.tool_placement_overrides);
        if (launch.modifiers.profile_name != null) {
            if (comptime host_profile.tools) {
                try ProfileAppRuntime.narrowProfileTools(&app, &app.main_agent, builtin_tools.advertisement_set);
            }
        }
        if (comptime host_profile.durable_sessions or host_profile.js_host_sessions) {
            if (app.requested_resume != null) {
                const picks = app.requested_resume.? == .pick;
                const resumed = if (launch.upgrade_relaunch != null)
                    SessionAppRuntime.resumeRequestedSessionAfterUpgrade(
                        &app,
                        &app.main_agent,
                        app_version,
                        build_update_channel,
                        launch.upgrade_relaunch.?.previous_revision orelse "",
                        build_revision,
                    )
                else
                    SessionAppRuntime.resumeRequestedSession(&app, &app.main_agent);
                resumed catch |err| {
                    launch.resume_refusal = SessionAppRuntime.conversionRefusal(&app.main_agent, alloc, err);
                    return err;
                };
                if (picks) app.instances.restore_on_pick = true else app.instances.restore_pending = true;
                SessionAppRuntime.syncTerminalTitle(&app, &app.main_agent);
            } else if (launch.upgrade_relaunch) |relaunch| {
                SessionAppRuntime.writeUpgradeNotice(&app, app_version, build_update_channel, relaunch.previous_revision orelse "", build_revision) catch |err|
                    debug_trace.logf("session", "event=upgrade_notice_unavailable err={s}", .{@errorName(err)});
            } else {
                SessionAppRuntime.queueInterruptedTurnHint(&app);
            }
        }
        const env_disabled = if (io_mod.getenv("FX_AUTO_UPGRADE")) |val| env_settings.autoUpgradeOff(val) else false;
        if (env_disabled or !auto_upgrade.shouldEnableForCurrentExecutable()) {
            app.auto_upgrade_enabled = false;
        }
        if (comptime !host_profile.auto_upgrade) app.auto_upgrade_enabled = false;
        try HostConfigAppRuntime.restore(&app, &app.main_agent, builtin_modes.registry);
        SessionAppRuntime.syncTerminalTitle(&app, &app.main_agent);
        return app;
    }

    pub fn persistAcceptedModel(self: *App, model: []const u8) !void {
        HostConfigAppRuntime.persistModel(self, model);
    }

    pub fn persistAcceptedPermissionMode(self: *App, mode: PermissionMode) !void {
        HostConfigAppRuntime.persistPermissionMode(self, mode);
    }

    pub fn configureNotifications(self: *App, agent: *agents.Agent) !void {
        try HerdrAppRuntime.configure(self, SessionAppRuntime.activeSessionId(agent));
        try NotificationAppRuntime.configure(self);
    }

    pub fn rebindAfterInit(self: *App, agent: *agents.Agent) void {
        SessionAppRuntime.rebindAfterMove(self, agent);
        AgentsAppRuntime.shareRestartPhase(self, agent);
        self.auth.picker_opening = .{ .context = self, .run = closeQueryMenusForAuthPicker };
        if (comptime host_target.is_wasm) {
            self.usage_dashboard.host = usage_host.cooperativeHost(App, self, self.usage_dashboard.host.home);
        }
    }

    pub fn setNotificationPreferences(
        self: *App,
        turn_end: bool,
        attention_required: bool,
        max: bool,
    ) void {
        NotificationAppRuntime.setPreferences(self, .{
            .turn_end = turn_end,
            .attention_required = attention_required,
            .max = max,
        });
    }

    pub fn applyThemeSetting(self: *App, value: ?[]const u8) !bool {
        return RenderAppRuntime.applyThemeSetting(self, value);
    }

    pub fn notificationPreferences(self: *const App) app_notification_runtime.Preferences {
        return NotificationAppRuntime.preferences(self);
    }

    pub fn soundMaxEnabled(self: *const App) bool {
        return NotificationAppRuntime.maxEnabled(self);
    }

    pub fn queueNotification(
        self: *App,
        notification: app_notification_runtime.Notification,
    ) void {
        NotificationAppRuntime.queue(self, notification);
    }

    fn releaseHeldNotifications(self: *App) void {
        NotificationAppRuntime.presentationFinished(self);
    }

    pub fn flushNotifications(self: *App) void {
        NotificationAppRuntime.flush(self);
    }

    pub fn playStartupSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .bloom);
    }

    pub fn playCancelSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .press);
    }

    pub fn playInteractionSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .click);
    }

    pub fn playInputClearedSound(self: *App) void {
        NotificationAppRuntime.playMaxCue(self, .release);
    }

    pub fn playSlashMenuSound(self: *App) void {
        NotificationAppRuntime.playMaxCue(self, .toggle);
    }

    pub fn agentsBusiest(self: *App) app_agents_runtime.Busiest {
        return AgentsAppRuntime.busiest(self);
    }

    pub fn agentsBeganWork(self: *App) bool {
        return AgentsAppRuntime.takeBeganWork(self);
    }

    pub fn needsUserElsewhere(self: *App, buf: []u8) ?app_agents_runtime.BusyAgent {
        return AgentsAppRuntime.needsUserElsewhere(self, buf);
    }

    pub fn queuedWorkElsewhere(self: *App, buf: []u8) ?[]const u8 {
        return AgentsAppRuntime.queuedWorkElsewhere(self, buf);
    }

    pub fn requestTurnYields(self: *App) void {
        AgentsAppRuntime.requestYields(self);
    }

    pub fn releaseTurnYields(self: *App) void {
        AgentsAppRuntime.releaseYields(self);
    }

    pub fn cancelTurnYields(self: *App) void {
        AgentsAppRuntime.cancelYields(self);
    }

    pub fn anyTurnUnheld(self: *App) bool {
        return AgentsAppRuntime.anyTurnUnheld(self);
    }

    pub fn anyTurnRunning(self: *App) bool {
        return AgentsAppRuntime.anyTurnRunning(self);
    }

    pub fn screenSubagentsWorking(self: *App) bool {
        return AgentsAppRuntime.screenSubagentsWorking(self);
    }

    pub fn screenWorkGoing(self: *App) bool {
        return AgentsAppRuntime.screenWorkGoing(self);
    }

    pub fn logHeldWorkForRestart(self: *App) void {
        AgentsAppRuntime.logHeldWork(self);
    }

    pub fn dispatchAttentionRequired(
        self: *App,
        agent: *agents.Agent,
        turn_id: u64,
        kind: hooks.AttentionKind,
    ) void {
        NotificationAppRuntime.dispatchAttentionRequired(self, SessionAppRuntime.activeSessionId(agent), turn_id, kind);
    }

    pub fn startAutoUpgrade(self: *App) void {
        if (self.auto_upgrade_enabled) {
            self.upgrader.start(self.alloc, currentBuild());
        }
    }

    pub fn applyReadyUpgradeShortcut(self: *App, agent: *agents.Agent) !void {
        try UpgradeAppRuntime.applyReadyUpgrade(self, agent);
    }

    pub fn prepareResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.prepareResumeHandoff(agent);
    }

    pub fn requestUpgradeRelaunch(
        self: *App,
        executable_path: []const u8,
    ) !void {
        try self.upgrader.requestRelaunch(executable_path);
    }

    pub fn requestResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) void {
        SessionAppRuntime.requestUpgradeResumeHandoff(agent);
    }

    pub fn cancelResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) void {
        SessionAppRuntime.cancelUpgradeResumeHandoff(agent);
    }

    pub fn takeUpgradeRelaunchRequest(
        self: *App,
    ) ?auto_upgrade.RelaunchRequest {
        return UpgradeAppRuntime.takeRelaunchForExit(self);
    }

    pub fn shutdownForProcessExit(self: *App) app_session_runtime.ShutdownOutcome {
        self.should_exit = true;
        const main_agent = &self.main_agent;
        var shutdown_trace = app_lifecycle.ShutdownStageTrace.init();
        const was_interactive = self.terminal.raw_enabled or self.terminal.signal_handler_installed;
        self.releaseTerminalForProcessExit();
        defer app_lifecycle.uninstallAbnormalExitHandlers();
        shutdown_trace.mark("terminal_released");

        self.auth.leaveProviderPreparationForExit();
        self.auth.leavePromptRefreshesForExit();
        self.herdr.deinit();
        self.stopStream(main_agent);
        main_agent.worker.requestShutdown();
        SessionAppRuntime.requestPersistenceShutdown(main_agent);
        self.upgrader.stopForProcessExit();
        self.rex_rule.stopForProcessExit();
        self.rex_rename.stopForProcessExit();
        self.file_index.requestStop();
        WorkspaceAppRuntime.requestStop(self);
        main_agent.mcp_call.end();
        main_agent.managed_executions.terminateForProcessExit();
        self.clipboard_read.deinit(self.alloc);
        shutdown_trace.mark("background_stops_requested");
        self.terminal_client.closeOwnedTerminals();
        shutdown_trace.mark("terminals_ended");
        AgentsAppRuntime.stopChildren(self, .force);

        if (main_agent.worker_thread) |thread| thread.join();
        shutdown_trace.mark("worker_thread_joined");
        WorkerAppRuntime.settleFinishedPromptsForShutdown(self, main_agent) catch |err| {
            SessionAppRuntime.recordShutdownFailure(main_agent, err);
        };
        self.usage_dashboard.deinit();
        self.credits_lookup.leaveForExit();
        self.token_pass_check.deinit();
        InputSubmitRuntime.clearPendingSubmission(self, main_agent, "shutdown");
        InputSubmitRuntime.discardLaunchPrompt(self, "shutdown");
        self.model_cache.dropHeldModelQuery("shutdown");
        AgentsAppRuntime.liftResumeIntent(self);
        AgentsAppRuntime.shutdownChildren(self);
        const resume_handoff = SessionAppRuntime.finalizePersistenceWithResumeHandoff(self, main_agent) orelse
            self.instances.takeExitHandoff();
        const shutdown_failure = main_agent.session_persistence.shutdown_failure;
        main_agent.worker.deinit(std.heap.c_allocator);
        self.clearPendingImages(main_agent);
        self.shell.stopBackgroundLoads();
        shutdown_trace.mark("transcript_loads_stopped");
        SessionAppRuntime.deinitPersistenceForProcessExit(self, main_agent);
        main_agent.question_prompt.deinit(self.alloc);
        shutdown_trace.mark("persistence_finalized");

        self.auth.deinit(self.alloc);
        shutdown_trace.mark("credentials_saved");
        self.mcp.deinitForProcessExit();
        if (comptime !build_options.libfx) {
            self.mods.deinit();
            self.theme_source.deinit(self.alloc);
        }
        RenderAppRuntime.releaseAppliedThemes(self);
        shutdown_trace.mark("mcp_children_terminated");
        self.hook_gate.deinit();
        if (comptime !host_target.is_wasm) {
            if (self.user_hooks) |*rt| rt.deinit();
            self.user_hooks = null;
        }
        self.hook_job.deinit();
        shutdown_trace.mark("hook_job_joined");
        self.folder_trust.deinit();
        if (comptime !build_options.libfx) command_auth.shutdown();
        shutdown_trace.mark("complete");
        if (was_interactive) app_lifecycle.writeLastShutdownReport(self.alloc, &shutdown_trace);
        return .{ .handoff = resume_handoff, .failure = shutdown_failure };
    }

    pub fn formatResumeHandoff(buffer: []u8, session_id: []const u8) ![]const u8 {
        return ui_render.formatResumeHandoff(buffer, session_id);
    }

    pub fn deinit(self: *App) void {
        const main_agent = &self.main_agent;
        var shutdown_trace = app_lifecycle.ShutdownStageTrace.init();
        const was_interactive = self.terminal.raw_enabled or self.terminal.signal_handler_installed;
        self.auth.stopProviderPreparation();
        self.herdr.deinit();
        self.stopStream(main_agent);
        shutdown_trace.mark("stop_stream");

        main_agent.worker.requestShutdown();
        SessionAppRuntime.requestPersistenceShutdown(main_agent);
        main_agent.mcp_call.end();
        main_agent.managed_executions.shutdown();
        self.terminal_client.closeOwnedTerminals();
        self.upgrader.stop();
        self.rex_rule.deinit();
        self.rex_rename.deinit();
        self.file_index.requestStop();
        WorkspaceAppRuntime.requestStop(self);
        shutdown_trace.mark("background_stops_requested");

        self.releaseTerminal();
        AgentsAppRuntime.stopChildren(self, .cooperative);
        if (main_agent.worker_thread) |thread| thread.join();
        shutdown_trace.mark("worker_thread_joined");
        main_agent.session.closeCacheWarmer();
        WorkerAppRuntime.settleFinishedPromptsForShutdown(self, main_agent) catch |err| {
            SessionAppRuntime.recordShutdownFailure(main_agent, err);
        };
        self.terminal_client.deinit();
        main_agent.managed_executions.deinit();
        main_agent.monitors.deinit();
        self.clipboard_read.deinit(self.alloc);
        self.model_cache.deinit();
        self.usage_dashboard.deinit();
        self.credits_lookup.deinit();
        self.token_pass_check.deinit();
        InputSubmitRuntime.clearPendingSubmission(self, main_agent, "shutdown");
        InputSubmitRuntime.discardLaunchPrompt(self, "shutdown");
        AgentsAppRuntime.shutdownChildren(self);
        SessionAppRuntime.finalizePersistence(self, main_agent);
        shutdown_trace.mark("persistence_finalized");
        main_agent.worker.deinit(std.heap.c_allocator);
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        self.prompt_history.deinit(self.alloc);
        self.clearPendingImages(main_agent);
        main_agent.pending_images.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        AgentsAppRuntime.deinitChildren(self);
        if (self.sandbox_policy) |loaded| loaded.destroy();
        self.sandbox_policy = null;
        self.instances.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        main_agent.session_title.deinit(self.alloc);
        SessionAppRuntime.deinitPersistence(self, main_agent);
        self.provider_selection.deinit();
        if (self.requested_resume) |*target| {
            target.deinit(self.alloc);
            self.requested_resume = null;
        }
        main_agent.session.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        app_permission_runtime.Runtime(App).deinitSessionGrants(self, main_agent);
        main_agent.approval_prompt.deinit(self.alloc);
        main_agent.question_prompt.deinit(self.alloc);

        main_agent.change_tracker.deinit(std.heap.c_allocator);
        for (main_agent.diff_entries.items) |*entry| entry.deinit(std.heap.c_allocator);
        main_agent.diff_entries.deinit(std.heap.c_allocator);
        self.hook_job.deinit();
        shutdown_trace.mark("hook_job_joined");
        self.folder_trust.deinit();
        self.mcp.deinit();
        if (comptime !build_options.libfx) {
            self.mods.deinit();
            self.theme_source.deinit(self.alloc);
        }
        RenderAppRuntime.releaseAppliedThemes(self);
        shutdown_trace.mark("mcp_deinit");
        self.launch_completion.deinit();
        self.theme_catalog.deinit(self.alloc);
        self.skills.deinit(std.heap.c_allocator);
        main_agent.context_snapshot.deinit(self.alloc);
        self.main_agent.profile.deinit();
        self.file_index.deinit(std.heap.c_allocator);
        self.lifecycle_runtime.deinit();
        if (comptime !host_target.is_wasm) {
            self.hook_gate.deinit();
            if (self.user_hooks) |*rt| rt.deinit();
        }

        self.auth.deinit(self.alloc);
        WorkspaceAppRuntime.deinit(self);
        self.workspace_identity.deinit(self.alloc);
        if (self.workspace_root.len > 0) self.alloc.free(self.workspace_root);
        shutdown_trace.mark("complete");
        if (was_interactive) app_lifecycle.writeLastShutdownReport(self.alloc, &shutdown_trace);
    }

    pub fn closeOnHangup(self: *App) void {
        app_lifecycle.closeOnHangup(AgentsAppRuntime.anyTurnProcessing(self));
    }

    pub fn releaseTerminal(self: *App) void {
        if (!self.terminal.raw_enabled and !self.terminal.signal_handler_installed) return;
        app_lifecycle.shutdownInteractiveShell(
            &self.terminal,
            &self.shell,
            &self.metrics,
            self.terminalTitle(),
        );
    }

    pub fn releaseTerminalForProcessExit(self: *App) void {
        if (!self.terminal.raw_enabled and !self.terminal.signal_handler_installed) return;
        app_lifecycle.shutdownInteractiveShellForProcessExit(
            &self.terminal,
            &self.shell,
            &self.metrics,
            self.terminalTitle(),
        );
    }

    pub fn flushBeforeBlockingExternalWork(self: *App) !void {
        try self.flushRequestedFrame();
    }

    pub fn suspendToJobControl(self: *App) !void {
        try self.flushBeforeBlockingExternalWork();
        self.terminalTitle().clear();
        defer SessionAppRuntime.syncTerminalTitle(self, agents.screenAgentOf(self));
        defer self.terminal_progress.invalidate();
        defer self.program_status.invalidate();
        defer AgentsAppRuntime.invalidateSubagentStatus(self);
        try SessionAppRuntime.suspendToJobControl(self, footer_rows);
        self.terminal_input_runtime.terminal_theme_monitor.requestRearm();
    }

    pub fn ensurePromptCredential(self: *App, agent: *agents.Agent) !bool {
        return AuthAppRuntime.admitPromptCredential(self, agent);
    }

    pub fn admitQueuedPromptCredential(self: *App, agent: *agents.Agent) !bool {
        return AuthAppRuntime.admitQueuedPromptCredential(self, agent);
    }

    pub fn adoptRenewedCredential(self: *App, renewed: *const credentials.Credential) !void {
        try AuthAppRuntime.adoptRenewedCredential(self, renewed);
    }

    pub fn restoreSessionCredential(self: *App, previous_provider: model_provider.ProviderId) !void {
        try AuthAppRuntime.restoreSessionCredential(self, previous_provider);
    }

    pub fn startPromptCredentialPrewarm(self: *App) void {
        if (comptime !host_target.is_wasm) {
            AuthAppRuntime.startPromptCredentialPrewarm(self);
        }
    }

    pub fn collectPendingPromptCredential(
        self: *App,
        agent: *agents.Agent,
    ) !app_auth_runtime.PendingPromptCredentialReadiness {
        return AuthAppRuntime.collectPendingPromptCredential(self, agent);
    }

    pub fn retryPendingPromptCredential(
        self: *App,
        agent: *agents.Agent,
    ) !app_auth_runtime.PendingPromptCredentialReadiness {
        return AuthAppRuntime.retryPendingPromptCredential(self, agent);
    }

    pub fn runProviderCommand(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.runProviderCommand(self, agent);
    }

    pub fn requestPromptRetryAfterAuth(_: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.requestPromptRetryAfterAuth(agent);
    }

    pub fn cancelPromptRetryAfterAuth(self: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.cancelPromptRetryAfterAuth(self, agent);
    }

    pub fn resumePromptAfterAuth(self: *App, agent: *agents.Agent) !void {
        try InputSubmitRuntime.resumePromptAfterAuth(self, agent, max_prompt_history);
    }

    pub fn beginRecoverySignIn(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.beginRecoverySignIn(self, agent);
    }

    pub fn closeRecoverySignInForStoredLogin(self: *App, source: credentials.Source) !void {
        try AuthAppRuntime.closeRecoverySignInForStoredLogin(self, source);
    }

    pub fn runLoginCommand(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.runLoginCommand(self, agent);
    }

    pub fn runLogoutCommand(self: *App, agent: *agents.Agent, target: []const u8) !void {
        try AuthAppRuntime.runLogoutCommand(self, agent, target);
    }

    pub fn applyAuthPickerChoice(self: *App, agent: *agents.Agent, choice: auth_runtime.Choice) !void {
        try AuthAppRuntime.applyPickerChoice(self, agent, choice);
    }

    pub fn selectCredentialSource(self: *App, source: credentials.Source) !bool {
        return AuthAppRuntime.selectCredentialSource(self, source);
    }

    pub fn run(self: *App) !void {
        const callbacks = RenderAppRuntime.eventLoopCallbacks(self);
        agents.setMcpCallWake(shell_runtime.wakeLoop);
        while (true) {
            const exit_cause = try event_loop.run(
                self.terminal,
                &self.should_exit,
                loop_timeout.active_ms,
                callbacks,
            );
            switch (exit_cause) {
                .requested_exit => return,
                .input_closed => return error.TerminalInputClosed,
            }
        }
    }

    pub fn loopOwedOutputHandle(ctx: *anyopaque) ?std.posix.fd_t {
        const self: *App = @ptrCast(@alignCast(ctx));
        return self.shell.owedOutputHandle();
    }

    pub fn loopPollTimeoutMs(ctx: *anyopaque, default_timeout_ms: i32) i32 {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (comptime !host_target.is_wasm) {
            return loop_timeout.timeoutMs(self.loopTimeoutFacts());
        }
        return if (self.pacer.hasPending()) default_timeout_ms else loop_timeout.idle_wasm_ms;
    }

    fn loopTimeoutFacts(self: *App) loop_timeout.Facts {
        return .{
            .next_iteration_due = self.takeDrainContinuationDue() or
                self.screenAgent().session_persistence.session_picker_open.replayDue(),
            .first_frame_pending = self.shell.render_requests.hasReason(.first_frame),
            .auth_refresh_active = self.auth.sourceInventoryRefreshActive(),
            .skills_refresh_active = self.skills.refreshActive(),
            .transcript_page_work_active = self.fullTranscriptFocusedWorkActive(),
            .file_listing_hold_pending = InputAppRuntime.fileListingHoldPending(self, app_permission_runtime.monotonicMillis()),
            .pending_input_restore_active = self.pendingInputRestoreActive(),
            .render_pending = self.shell.render_requests.hasPending(),
            .animation_visible = self.shell.render_requests.animation_visible,
            .pacer_pending = self.pacer.hasPending(),
            .agent_active = self.anyAgentLoopActive(),
            .input_pending = self.terminal_input_runtime.hasPendingTerminalInput() or
                self.terminal_input_runtime.native_clear_probe.active() or
                InputAppRuntime.terminalPasteActive(self),
            .gesture_armed = self.anyInputGestureArmed(),
            .resize_pending = resize_interlock.resizePending() or !shell_runtime.resizeLifecycleIdle(&self.shell),
            .open_ui_waiting = self.openUiWaitingForBackground(),
        };
    }

    fn sessionPickerOpenHoldsTheme(self: *App) bool {
        if (self.main_agent.session_persistence.session_picker_open.holdsTheme()) return true;
        for (self.child_agents.items) |child| {
            if (child.agent.session_persistence.session_picker_open.holdsTheme()) return true;
        }
        return false;
    }

    fn anyAgentLoopActive(self: *App) bool {
        if (AgentsAppRuntime.firstOpen(self) and agentLoopActive(&self.main_agent)) return true;
        for (self.child_agents.items) |child| {
            if (agentLoopActive(&child.agent)) return true;
        }
        return false;
    }

    fn agentLoopActive(agent: *agents.Agent) bool {
        return agent.stream.active or agent.worker.isProcessing() or agent.worker.hasPendingEvents();
    }

    fn anyInputGestureArmed(self: *const App) bool {
        const gestures = self.input_runtime.gestures;
        return gestures.ctrlCExitArmed() or
            gestures.escapeClearArmed() or
            gestures.escapeInterruptArmed();
    }

    fn openUiWaitingForBackground(self: *App) bool {
        const picker = &self.input_runtime.picker.file_completion;
        const file_listing_in_flight = picker.active and !picker.indexed and picker.directory_request != null;
        const model_loading = (self.model_cache.menu.active or self.model_cache.holdsModelQuery()) and self.model_cache.isLoading();
        const mcp_loading = self.mcp.host_menu.active and self.mcp.host_menu_tools == .loading;
        const session_picker = &self.screenAgent().session_persistence.session_picker;
        const session_loading = session_picker.isLoading() or
            (session_picker.active and session_picker.loading_more) or
            self.screenAgent().session_persistence.session_picker_open.busy();
        return self.input_runtime.usage_menu.active or
            file_listing_in_flight or
            model_loading or
            mcp_loading or
            session_loading;
    }

    fn takeDrainContinuationDue(self: *App) bool {
        var due = self.main_agent.worker.takeDrainContinuationDue();
        for (self.child_agents.items) |child| {
            if (child.agent.worker.takeDrainContinuationDue()) due = true;
        }
        return due;
    }

    fn fullTranscriptFocusedWorkActive(self: *App) bool {
        return self.shell.fullTranscriptFocusedWorkActive() or
            (self.shell.fullTranscriptOpenOrOpening() and
                self.screenAgent().session_persistence.transcript_archive_read.busy());
    }

    fn pendingInputRestoreActive(self: *App) bool {
        if (comptime !host_profile.durable_sessions) return false;
        return self.screenAgent().session_persistence.pending_input_restore.needsFastPoll();
    }

    fn processNextCooperativePrompt(self: *App, agent: *agents.Agent) !void {
        if (comptime !host_target.is_wasm) return;
        defer SessionAppRuntime.finishDeferredSessionInputReplay(self, agent);
        try app_process_runtime.Runtime(App).processNextCooperativePrompt(
            self,
            agent,
            app_callbacks.Bindings(App).workerEventHandlers(agent),
            flushRequestedFrame,
        );
        try SessionAppRuntime.settlePendingLiveSessionTransition(self, agent);
    }

    fn flushRequestedFrame(self: *App) !void {
        try RenderAppRuntime.flushRequestedFrame(self, self.screenAgent());
    }

    pub fn handleCommand(self: *App, cmd: []const u8) !void {
        try app_commands.Handlers(App).route(self, cmd);
    }

    pub fn clearPendingImages(self: *App, agent: *agents.Agent) void {
        InputAppRuntime.clearPendingImages(self, agent);
    }

    pub fn releasePendingImages(self: *App, agent: *agents.Agent) void {
        InputAppRuntime.releasePendingImages(self, agent);
    }

    pub fn nextImageId(_: *App, agent: *agents.Agent) usize {
        return image_attachments.allocateImageId(&agent.next_image_id);
    }

    pub fn peekNextImageId(_: *const App, agent: *const agents.Agent) usize {
        return agent.next_image_id;
    }

    pub fn captureImageAttachment(self: *App, agent: *agents.Agent, attachment: *types.ImageAttachment) !void {
        try SessionAppRuntime.captureImageAttachment(self, agent, attachment);
    }

    pub fn enqueuePrompt(self: *App, agent: *agents.Agent, prompt: []const u8) !bool {
        return self.enqueuePromptWithSkillBindings(agent, prompt, &.{});
    }

    pub fn enqueuePromptWithSkillBindings(self: *App, agent: *agents.Agent, prompt: []const u8, skill_tokens: []const registered_entities.SkillTokenSpan) !bool {
        return self.enqueueAuthoredPrompt(agent, prompt, skill_tokens, .user);
    }

    pub fn enqueueParentMessage(self: *App, agent: *agents.Agent, message: []const u8) !bool {
        return self.enqueueAuthoredPrompt(agent, message, &.{}, .parent);
    }

    fn enqueueAuthoredPrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        author: types.MessageAuthor,
    ) !bool {
        try AgentAppRuntime.refreshProjectContext(self, agent);
        self.noteModelCatalogActivity();
        agent.session.setConversationLanguageFromUserMessage(prompt);

        if (debug_trace.isScopeEnabled("prompt")) {
            debug_trace.logf(
                "prompt",
                "enqueue bytes={d} stream_active={s} queued_before={d} preview=\"{s}\"",
                .{
                    prompt.len,
                    if (agent.stream.active) "true" else "false",
                    agent.worker.queuedPromptCount(),
                    debug_trace.preview(prompt, 120),
                },
            );
        }
        if (!try self.snapshotAndAdmitInteractivePromptWithSkillBindings(
            agent,
            prompt,
            skill_tokens,
            author,
        )) return false;
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
        return true;
    }

    fn noteModelCatalogActivity(self: *App) void {
        if (comptime !host_profile.cooperative_agent) self.startModelCacheWarmup();
    }

    pub fn adoptPendingUserPrompt(
        self: *App,
        agent: *agents.Agent,
        draft: *const input_submit_runtime.PendingPromptDraft,
    ) !void {
        try self.writeUserPromptCardWithSkillBindings(
            agent,
            .{ .text = draft.prompt, .images = draft.images },
            &.{},
            draft.skill_display_spans,
        );
    }

    pub fn finalizePendingSubmission(
        self: *App,
        agent: *agents.Agent,
        draft: *const input_submit_runtime.PendingPromptDraft,
    ) !void {
        try AgentAppRuntime.refreshProjectContext(self, agent);
        self.noteModelCatalogActivity();
        agent.session.setConversationLanguageFromUserMessage(draft.prompt);

        const skill_tokens = try promptCardSkillTokensFromDisplaySpans(
            self.alloc,
            draft.skill_display_spans,
        );
        defer if (skill_tokens.len > 0) self.alloc.free(skill_tokens);
        if (!try self.snapshotAndQueuePrompt(
            agent,
            draft.prompt,
            skill_tokens,
            null,
            draft.images,
            draft.turn_id,
            true,
        )) return error.PendingPromptQueueRejected;
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
    }

    pub fn notePendingFrameCommitted(self: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.noteCommittedFrame(self, agent);
    }

    pub fn acceptPresentedPrompt(self: *App, agent: *agents.Agent, turn_id: u64) !void {
        try InputSubmitRuntime.acceptPresentedPrompt(self, agent, turn_id);
    }

    pub fn cancelPendingSubmission(self: *App, agent: *agents.Agent) bool {
        return InputSubmitRuntime.cancelPendingSubmission(self, agent);
    }

    pub fn clearPendingSubmission(self: *App, agent: *agents.Agent, reason: []const u8) void {
        InputSubmitRuntime.clearPendingSubmission(self, agent, reason);
    }

    pub fn clearPendingSubmissionForSessionTransition(self: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.clearPendingSubmissionForSessionTransition(self, agent);
    }

    pub fn writeUserPromptCard(self: *App, agent: *agents.Agent, user: types.UserTurn) !void {
        try self.writeUserPromptCardWithSpacing(user, agent.session.historyLen() > 0);
    }

    pub fn writeUserPromptCardWithSkillBindings(
        self: *App,
        agent: *agents.Agent,
        user: types.UserTurn,
        skill_bindings: []const worker_runtime.SkillBinding,
        skill_display_spans: []const worker_runtime.SkillDisplaySpan,
    ) !void {
        _ = skill_bindings;
        const skill_tokens = try promptCardSkillTokensFromDisplaySpans(self.alloc, skill_display_spans);
        defer if (skill_tokens.len > 0) self.alloc.free(skill_tokens);
        try self.writeUserPromptCardWithSpacingAndSkillTokens(user, agent.session.historyLen() > 0, skill_tokens);
    }

    pub fn writeUserPromptCardWithSpacing(self: *App, user: types.UserTurn, has_prior_turns: bool) !void {
        try self.writeUserPromptCardWithSpacingAndSkillTokens(user, has_prior_turns, &.{});
    }

    fn writeUserPromptCardWithSpacingAndSkillTokens(
        self: *App,
        user: types.UserTurn,
        has_prior_turns: bool,
        skill_tokens: []const registered_entities.SkillTokenSpan,
    ) !void {
        if (try subagent_reports.row(self.alloc, user)) |shown| {
            defer shown.deinit(self.alloc);
            const entry_id = try self.writeCompletedToolStatusReturningEntryId(shown.outcome, shown.status, true);
            try self.shell.attachSubagentReportDetail(self.alloc, entry_id, subagent_reports.Row.call, shown.result(io_mod.milliTimestamp()));
            return;
        }
        _ = try self.shell.writeUserPromptCard(
            self.alloc,
            &self.metrics,
            user,
            has_prior_turns,
            skill_tokens,
        );
    }

    pub fn stopStream(self: *App, agent: *agents.Agent) void {
        agent.stream = .{};
        self.shell.resetCommandOutputDisplay(self.alloc, "stream stopped");
        self.shell.render_requests.request(.footer);
    }

    pub fn clearSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.clearSession(self, agent);
    }

    pub fn newSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.newSession(self, agent);
    }

    pub fn resetSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.resetSession(self, agent);
    }

    pub fn prepareLiveSessionResume(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.prepareLiveSessionResume(self, agent);
    }

    pub fn finishLiveSessionResume(self: *App) !void {
        try SessionAppRuntime.finishLiveSessionResume(self);
    }

    pub fn startResumedSessionWarmup(self: *App) void {
        SessionAppRuntime.startResumedSessionWarmup(self);
    }

    pub fn startPendingResume(self: *App, agent: *agents.Agent) void {
        SessionAppRuntime.startPendingResume(self, agent);
    }

    pub fn queueContinuedTurn(
        self: *App,
        agent: *agents.Agent,
        checkpoint: *const session_codec.RecoveryCheckpoint,
        resumed: types.RecoveryResume,
        kind: continuation.Stop,
    ) !void {
        try AgentAppRuntime.refreshProjectContext(self, agent);
        var queued = try self.snapshotPrompt(agent, checkpoint.user.text, checkpoint.user.author, &.{}, checkpoint, null, 0, false);
        errdefer releaseUnadmittedPrompt(agent, queued);
        queued.resumed.request = resumed;
        queued.resumed.stop = kind;
        try agent.worker.enqueuePrompt(std.heap.c_allocator, queued);
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
    }

    pub fn resumeSelectedSession(self: *App, agent: *agents.Agent) !bool {
        return SessionAppRuntime.resumeSelectedSession(self, agent);
    }

    pub fn takeStartupPickerGroupRestore(self: *App, agent: *agents.Agent) bool {
        const startup_pick = self.instances.restore_on_pick and agent == &self.main_agent and
            SessionAppRuntime.activeSessionId(agent) == null and agent.session_persistence.conversation == 0;
        if (agent == &self.main_agent) self.instances.restore_on_pick = false;
        return startup_pick;
    }

    pub fn restoreStartupPickerGroup(self: *App) void {
        InstancesAppRuntime.restoreGroup(self);
    }

    pub fn submitForkMenu(self: *App, agent: *agents.Agent, bring: ?bool) !?[]u8 {
        return SessionAppRuntime.submitForkMenu(self, agent, bring);
    }

    pub fn loadMoreSessionPicker(self: *App, agent: *agents.Agent) !bool {
        return SessionAppRuntime.loadMoreSessionPicker(self, agent);
    }

    pub fn beginResumeProjection(self: *App, agent: *agents.Agent) !ResumeProjection {
        return ResumeProjection.init(
            self.alloc,
            &self.shell,
            io_mod.milliTimestamp(),
            agent.next_diff_id,
        );
    }

    pub fn installResumeProjection(
        self: *App,
        agent: *agents.Agent,
        projection: *ResumeProjection,
        holds_previous_cycle: bool,
    ) !void {
        return self.installResumeProjectionInto(agent, projection, &self.shell, holds_previous_cycle);
    }

    pub fn installResumeProjectionInto(
        self: *App,
        agent: *agents.Agent,
        projection: *ResumeProjection,
        target: *TranscriptRuntime,
        holds_previous_cycle: bool,
    ) !void {
        const c_alloc = std.heap.c_allocator;
        try agent.diff_entries.ensureUnusedCapacity(
            c_alloc,
            projection.pending_diffs.items.len,
        );
        for (projection.pending_diffs.items) |entry| {
            agent.diff_entries.appendAssumeCapacity(entry);
        }
        projection.pending_diffs.clearRetainingCapacity();
        agent.next_diff_id = projection.next_diff_id;
        projection.install(target);
        try target.transcriptWindowResumed(self.alloc, holds_previous_cycle);
    }

    pub fn historicalToolActivityKind(
        self: *App,
        agent: *agents.Agent,
        call: types.ToolCall,
    ) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
    }

    pub fn commitStartupResumeReplayAnchor(self: *App) !void {
        try self.flushRequestedFrame();
    }

    pub fn flushDirectTerminalShutdownOutcome(self: *App) !void {
        try RenderAppRuntime.flushRequestedFrame(@as(*Self, self), self.screenAgent());
    }

    fn snapshotAndAdmitInteractivePromptWithSkillBindings(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        author: types.MessageAuthor,
    ) !bool {
        const queued = try self.snapshotPrompt(
            agent,
            prompt,
            author,
            skill_tokens,
            null,
            null,
            0,
            false,
        );
        errdefer releaseUnadmittedPrompt(agent, queued);
        try agent.worker.admitInteractivePrompt(std.heap.c_allocator, queued);
        return true;
    }

    fn snapshotAndQueuePrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        recovery_checkpoint: ?*const session_codec.RecoveryCheckpoint,
        prompt_images: ?[]const types.ImageAttachment,
        turn_id: u64,
        user_prompt_already_presented: bool,
    ) !bool {
        const queued = try self.snapshotPrompt(
            agent,
            prompt,
            .user,
            skill_tokens,
            recovery_checkpoint,
            prompt_images,
            turn_id,
            user_prompt_already_presented,
        );
        errdefer releaseUnadmittedPrompt(agent, queued);
        try agent.worker.enqueuePrompt(std.heap.c_allocator, queued);
        return true;
    }

    fn releaseUnadmittedPrompt(agent: *agents.Agent, queued: worker_runtime.QueuedPrompt) void {
        if (queued.stale_shell_handles) agent.session.returnStaleShellHandles(queued.turn_id);
        worker_runtime.freeQueuedPrompt(std.heap.c_allocator, queued);
    }

    fn snapshotPrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        author: types.MessageAuthor,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        recovery_checkpoint: ?*const session_codec.RecoveryCheckpoint,
        prompt_images: ?[]const types.ImageAttachment,
        turn_id: u64,
        user_prompt_already_presented: bool,
    ) !worker_runtime.QueuedPrompt {
        const child_run = agent.child_run;
        const titled_like_main = if (child_run) |current| current.credential == null else true;
        if (recovery_checkpoint == null and titled_like_main) {
            SessionAppRuntime.maybeStartSessionTitleGeneration(self, agent, prompt);
        }
        const source_images = if (recovery_checkpoint) |checkpoint|
            checkpoint.user.images
        else if (prompt_images) |images|
            images
        else
            agent.pending_images.items;

        const prompt_copy = try std.heap.c_allocator.dupe(u8, prompt);
        errdefer std.heap.c_allocator.free(prompt_copy);

        const model_copy = try std.heap.c_allocator.dupe(u8, if (child_run) |active_run|
            active_run.admission.model
        else
            provider_runtime.modelOf(self, agent));
        errdefer std.heap.c_allocator.free(model_copy);

        const gateway_credential: auth_runtime.GatewayCredential = if (child_run) |active_run| routed: {
            const credential = active_run.credential orelse break :routed self.auth.queuedPromptCredential() orelse return error.MissingApiKey;
            break :routed .{
                .api_key = credential.token,
                .gateway_team = credential.gatewayTeam(),
                .source = credential.source,
                .team_slug = credential.team_slug,
            };
        } else self.auth.queuedPromptCredential() orelse return error.MissingApiKey;
        const api_key_copy = if (gateway_credential.api_key) |api_key|
            try std.heap.c_allocator.dupe(u8, api_key)
        else
            @constCast(&[_]u8{});
        errdefer secret.zeroAndFree(std.heap.c_allocator, api_key_copy);

        const gateway_team_copy = if (gateway_credential.gateway_team) |team|
            try std.heap.c_allocator.dupe(u8, team)
        else
            null;
        errdefer if (gateway_team_copy) |team| std.heap.c_allocator.free(team);
        const gateway_team_label_copy = if (gateway_credential.team_slug) |slug|
            try std.heap.c_allocator.dupe(u8, slug)
        else
            null;
        errdefer if (gateway_team_label_copy) |label| std.heap.c_allocator.free(label);
        const account_id_value = if (child_run) |active_run|
            if (active_run.credential) |credential| credential.accountId() else self.auth.accountId()
        else
            self.auth.accountId();
        const account_id_copy = if (account_id_value) |account_id|
            try std.heap.c_allocator.dupe(u8, account_id)
        else
            null;
        errdefer if (account_id_copy) |account_id| std.heap.c_allocator.free(account_id);

        const authorized_image_catalog = if (recovery_checkpoint) |checkpoint| blk: {
            const history_catalog = try agent.session.snapshotImageCatalog(std.heap.c_allocator, &.{});
            defer types.freeImageAttachmentSlice(std.heap.c_allocator, history_catalog);
            break :blk try session_runtime.merge_image_catalog_history_turn(
                std.heap.c_allocator,
                history_catalog,
                checkpoint.interruptedTurn(),
            );
        } else try agent.session.snapshotImageCatalog(std.heap.c_allocator, source_images);
        errdefer types.freeImageAttachmentSlice(std.heap.c_allocator, authorized_image_catalog);

        const history_copy = try agent.session.snapshotHistory(std.heap.c_allocator);
        errdefer types.freeHistoryTurnSlice(std.heap.c_allocator, history_copy);

        const images_copy = try types.dupeImageAttachmentSlice(
            std.heap.c_allocator,
            source_images,
        );
        errdefer types.freeImageAttachmentSlice(std.heap.c_allocator, images_copy);

        var recovery_checkpoint_copy = if (recovery_checkpoint) |checkpoint|
            try checkpoint.dupe(std.heap.c_allocator)
        else
            null;
        errdefer if (recovery_checkpoint_copy) |*checkpoint|
            checkpoint.deinit(std.heap.c_allocator);

        const grants_copy = if (child_run) |active_run|
            try types.dupePermissionGrantSlice(std.heap.c_allocator, active_run.admission.grants)
        else
            try app_permission_runtime.Runtime(App).copyGrants(self, agent, std.heap.c_allocator);
        errdefer types.freePermissionGrantSlice(std.heap.c_allocator, grants_copy);

        var context_snapshot_copy = if (self.context_enabled)
            try agent.context_snapshot.dupe(std.heap.c_allocator)
        else
            context_contract.GatheredContextSnapshot{};
        errdefer context_snapshot_copy.deinit(std.heap.c_allocator);

        const skill_bindings = try dupeUniqueSkillBindingsFromTokens(std.heap.c_allocator, skill_tokens);
        errdefer worker_runtime.freeSkillBindings(std.heap.c_allocator, skill_bindings);

        const skill_display_spans = try dupeSkillDisplaySpansFromTokens(std.heap.c_allocator, skill_tokens);
        errdefer worker_runtime.freeSkillDisplaySpans(std.heap.c_allocator, skill_display_spans);

        const work_id_copy: ?[]u8 = if (agent.prompt_work_id) |id| try std.heap.c_allocator.dupe(u8, id) else null;
        errdefer if (work_id_copy) |id| std.heap.c_allocator.free(id);

        return .{
            .turn_id = if (recovery_checkpoint) |checkpoint| checkpoint.turn_id else turn_id,
            .work_id = work_id_copy,
            .author = author,
            .prompt = prompt_copy,
            .images = images_copy,
            .authorized_image_catalog = authorized_image_catalog,
            .model = model_copy,
            .provider = if (child_run) |active_run| active_run.admission.provider else provider_runtime.providerOf(self, agent),
            .api_key = api_key_copy,
            .gateway_team = gateway_team_copy,
            .gateway_team_label = gateway_team_label_copy,
            .credential_source = gateway_credential.source,
            .account_id = account_id_copy,
            .permission_mode = if (child_run) |active_run| active_run.admission.permission_mode else app_permission_runtime.Runtime(App).viewOf(self, agent).mode,
            .history = history_copy,
            .unversioned_history_count = agent.session.unversionedHistoryEnd(),
            .grants = grants_copy,
            .skill_bindings = skill_bindings,
            .skill_display_spans = skill_display_spans,
            .context_snapshot = context_snapshot_copy,
            .resumed = .{
                .checkpoint = recovery_checkpoint_copy,
                .source_presented = recovery_checkpoint != null,
            },
            .user_prompt_already_presented = user_prompt_already_presented,
            .stale_shell_handles = agent.session.takeStaleShellHandles(),
        };
    }

    pub fn request_context_compaction(self: *App, agent: *agents.Agent) !void {
        try InputSubmitRuntime.request_context_compaction(self, agent);
    }

    pub fn submitUserPrompt(self: *App, text: []const u8) !void {
        try InputSubmitRuntime.submitUserPrompt(self, text);
    }

    pub fn enqueueContextCompaction(self: *App, agent: *agents.Agent, operation_id: @import("core/output/compaction_activity.zig").OperationId) !bool {
        if (agent.worker.isProcessing() or agent.worker.queuedPromptCount() > 0) return false;
        const model = try std.heap.c_allocator.dupe(u8, provider_runtime.modelOf(self, agent));
        errdefer std.heap.c_allocator.free(model);
        const credential = self.auth.gatewayCredential() orelse return error.MissingApiKey;
        const api_key = if (credential.api_key) |value|
            try std.heap.c_allocator.dupe(u8, value)
        else
            @constCast(&[_]u8{});
        errdefer secret.zeroAndFree(std.heap.c_allocator, api_key);
        const gateway_team = if (credential.gateway_team) |team|
            try std.heap.c_allocator.dupe(u8, team)
        else
            null;
        errdefer if (gateway_team) |team| std.heap.c_allocator.free(team);
        const account_id = if (self.auth.accountId()) |id|
            try std.heap.c_allocator.dupe(u8, id)
        else
            null;
        errdefer if (account_id) |id| std.heap.c_allocator.free(id);
        const history = try agent.session.snapshotHistory(std.heap.c_allocator);
        errdefer types.freeHistoryTurnSlice(std.heap.c_allocator, history);

        try agent.worker.enqueueContextCompaction(.{
            .operation_id = operation_id,
            .model = model,
            .provider = provider_runtime.providerOf(self, agent),
            .api_key = api_key,
            .gateway_team = gateway_team,
            .credential_source = credential.source,
            .account_id = account_id,
            .history = history,
            .unversioned_history_count = agent.session.unversionedHistoryEnd(),
        });
        return true;
    }

    pub fn hasContextToCompact(_: *const App, agent: *const agents.Agent) bool {
        return agent.session.hasContextToCompact();
    }

    pub fn loadMcpHost(self: *App, agent: *agents.Agent, load: mcp_host.LoadFn) !void {
        try self.mcp.loadHost(load, self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .{ .form = true, .url = true });
    }

    pub fn runMcpVerbs(self: *App, rest: []const u8) !void {
        _ = self.refreshMcpHostFromFiles(self.screenAgent());
        try self.mcp.runVerbs(io_mod.homeDir() orelse "", self.workspace_root, rest);
    }

    pub fn addMcpHostNotice(self: *App, text: []const u8) void {
        self.mcp.addHostWarning(text);
    }

    pub fn takeMcpHostNotices(self: *App) []app_mcp_runtime.State.HostNotice {
        return self.mcp.takeHostNotices();
    }

    pub fn takeStartupTrustNotice(self: *App) Allocator.Error!?[]const u8 {
        return self.mcp.takeStartupTrustNotice(self.alloc, self.workspace_root);
    }

    pub fn runModVerbs(self: *App, rest: []const u8) !void {
        if (comptime build_options.libfx or !host_profile.mods) return;
        try self.mods.runVerbs(io_mod.homeDir() orelse "", rest);
    }

    pub fn takeModNotices(self: *App) if (build_options.libfx) []struct { text: []u8, warning: bool } else []app_mods_runtime.ModNotice {
        if (comptime build_options.libfx or !host_profile.mods) return &.{};
        return self.mods.takeNotices();
    }

    pub fn takeModSkillsRefresh(self: *App) bool {
        if (comptime build_options.libfx or !host_profile.mods) return false;
        return self.mods.takeSkillsRefresh();
    }

    pub fn takeModMcpReload(self: *App) bool {
        if (comptime build_options.libfx or !host_profile.mods) return false;
        return self.mods.takeMcpReload();
    }

    pub fn requestMcpHostReload(self: *App) void {
        self.mcp.requestHostReload();
    }

    pub fn refreshMcpCompletion(self: *App) void {
        self.mcp.refreshCompletion();
    }

    pub fn openMcpHostMenu(self: *App) void {
        _ = self.refreshMcpHostFromFiles(self.screenAgent());
        self.mcp.openHostMenu();
    }

    pub fn terminalInputWaiting(self: *App) bool {
        return self.terminal.inputWaiting();
    }

    pub fn mcpHostMenuKey(self: *App, key: mcp_host.menu.Key) !void {
        const was = self.mcp.host_menu.screen;
        try self.mcp.hostMenuKey(key, self.input_runtime.edit_state.input.items, io_mod.homeDir() orelse "", self.workspace_root);
        try self.mcp.swapHostMenuFilter(was, self.alloc, &self.input_runtime.edit_state);
        self.shell.render_requests.request(.footer);
    }

    pub fn mcpHostStatuses(self: *App, alloc: Allocator) Allocator.Error!?[]mcp_host.Status {
        return self.mcp.hostStatuses(alloc);
    }

    pub fn mcpHostStatusesNow(self: *App, alloc: Allocator) Allocator.Error!?[]mcp_host.Status {
        return self.mcp.hostStatusesNow(alloc);
    }

    pub fn mcpHostSignInEvents(_: *App, alloc: Allocator) Allocator.Error!mcp_host.sign_in_events.Snapshot {
        return mcp_host.sign_in_events.snapshot(alloc);
    }

    pub fn refreshMcpHostStatus(self: *App) void {
        if (self.mcp.refreshHostStatus(io_mod.milliTimestamp())) RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
    }

    pub fn startMcpHostServers(self: *App) void {
        self.mcp.startHostServers();
    }

    pub fn refreshMcpHostMenu(self: *App) void {
        input_completion_runtime.CompletionRuntime(App).syncMcpHostMenuWindow(self, self.screenAgent());
        const was = self.mcp.host_menu.screen;
        const changed = self.mcp.refreshHostMenu(self.input_runtime.edit_state.input.items);
        self.mcp.swapHostMenuFilter(was, self.alloc, &self.input_runtime.edit_state) catch |err|
            debug_trace.logf("mcp", "MCP menu kept the tool filter in the composer err={s}", .{@errorName(err)});
        if (changed) self.shell.render_requests.request(.footer);
    }

    pub fn applyMcpHostReload(self: *App, agent: *agents.Agent) void {
        _ = self.mcp.refreshHost(self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .requested);
        self.mcp.signInAfterAdd();
    }

    pub fn refreshMcpHostFromFiles(self: *App, agent: *agents.Agent) bool {
        return self.mcp.refreshHost(self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .files);
    }

    pub fn refreshMcpHostForPrompt(self: *App, agent: *agents.Agent) bool {
        if (AgentsAppRuntime.anyWorkGoing(self)) return false;
        return self.refreshMcpHostFromFiles(agent);
    }

    pub fn mcpServerNames(self: *App, alloc: Allocator) ![]const []const u8 {
        return self.mcp.serverNames(alloc);
    }

    fn effectiveToolSet(self: *const App, agent: *const agents.Agent) tool_set_contract.ToolSet {
        if (comptime host_profile.tools) {
            return agent.profile_tools orelse builtin_tools.advertisement_set;
        }
        return browser_workspace_tools.selectToolSet(
            false,
            self.workspaceHostInfo() != null,
        );
    }

    pub fn toolRegistry(self: *const App, agent: *const agents.Agent) tool_dispatch.Registry {
        return self.effectiveToolSet(agent).registry;
    }

    pub fn toolAdvertisementSet(self: *const App, agent: *const agents.Agent) tool_set_contract.ToolSet {
        return self.effectiveToolSet(agent);
    }

    pub fn baseToolSet(self: *const App) tool_set_contract.ToolSet {
        if (comptime host_profile.tools) return builtin_tools.advertisement_set;
        return browser_workspace_tools.selectToolSet(false, self.workspaceHostInfo() != null);
    }

    pub fn wireMcp(self: *App, tc: *tool_runtime.Context) void {
        self.mcp.wire(tc);
    }

    pub fn addMcpSlack(self: *App) !void {
        return app_commands.Handlers(App).addSlack(self);
    }

    pub fn snapshotMcpDefinition(self: *App, agent: *agents.Agent, alloc: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
        return AgentAppRuntime.snapshotMcpDefinition(self, agent, alloc, name, known, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn snapshotMcpToolNames(self: *App, alloc: Allocator) ![][]u8 {
        return self.mcp.snapshotToolNames(alloc);
    }

    pub fn snapshotMcpAccessView(
        self: *App,
        alloc: Allocator,
        owner_id: []const u8,
        parent_id: []const u8,
    ) !?mcp_access_policy.View {
        return self.mcp.snapshotAccessView(alloc, owner_id, parent_id);
    }

    pub fn snapshotModelToolProjection(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
    ) !tool_projection.EffectiveToolProjection {
        self.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.permission_state.authority_mutex.unlock(io_mod.getIo());
        return self.snapshotModelToolProjectionForRules(
            agent,
            alloc,
            permission_mode,
            self.permission_engine.rules,
        );
    }

    pub fn snapshotSubagentModelToolProjection(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
        permission_rules: types.PermissionRuleSet,
    ) !tool_projection.EffectiveToolProjection {
        return self.snapshotModelToolProjectionForRules(
            agent,
            alloc,
            permission_mode,
            permission_rules,
        );
    }

    pub fn runsMonitors(self: *const App, agent: *const agents.Agent) bool {
        return !host_target.is_wasm and self.monitor_enabled and agent == &self.main_agent;
    }

    fn snapshotModelToolProjectionForRules(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
        permission_rules: types.PermissionRuleSet,
    ) !tool_projection.EffectiveToolProjection {
        const subagent_available = agent.session_persistence.subagent_host != null;
        var profile_arena = std.heap.ArenaAllocator.init(alloc);
        defer profile_arena.deinit();
        const subagent_profiles: []const profiles.Entry = if (subagent_available) listed: {
            const workspace_root = io_mod.realpathAlloc(profile_arena.allocator(), ".") catch null;
            const roots = try profiles.Roots.init(profile_arena.allocator(), io_mod.homeDir(), workspace_root);
            break :listed try profiles.list(profile_arena.allocator(), roots);
        } else &.{};
        return shell_projection.buildModelToolProjectionForSet(alloc, self.toolAdvertisementSet(agent), .{
            .permission_mode = permission_mode,
            .permission_rules = permission_rules,
            .subagent_available = subagent_available,
            .monitor_available = self.runsMonitors(agent),
            .subagent_profiles = subagent_profiles,
            .behind_toolbox = self.toolbox_behind.slice(),
        }, .{ .runner = self.sandbox_policy != null });
    }

    pub fn subagentToolContextForAdmission(
        self: *App,
        agent: *agents.Agent,
        admission: subagent_domain.AdmissionSnapshot,
    ) tool_runtime.Context {
        return AgentAppRuntime.toolContextForSubagent(self, agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl(), admission);
    }

    pub fn bindSubagentWorker(
        raw: ?*anyopaque,
        turn: *subagent_execution.TurnContext,
        cancel: *std.atomic.Value(bool),
    ) subagent_execution.ServiceError!void {
        return AgentAppRuntime.bindSubagentWorker(raw, turn, cancel);
    }

    pub fn subagentRestartWaits(raw: ?*anyopaque) bool {
        const self: *App = @ptrCast(@alignCast(raw.?));
        return AgentsAppRuntime.restartWaits(self);
    }

    pub fn runSubagentChild(
        raw: ?*anyopaque,
        turn: *subagent_execution.TurnContext,
        message: subagent_domain.QueuedMessage,
        admission: subagent_domain.AdmissionSnapshot,
        cancel: *std.atomic.Value(bool),
    ) subagent_execution.ServiceError!subagent_execution.RunOutcome {
        return AgentAppRuntime.runSubagentChild(raw, turn, message, admission, cancel);
    }

    pub fn postSubagentReport(
        raw: ?*anyopaque,
        reporting_host: *subagent_tool_host.Runtime,
        delivery: subagent_tool_host.Delivery,
    ) subagent_tool_host.PostReportError!void {
        const self: *App = @ptrCast(@alignCast(raw.?));
        const from_owner = delivery == .message and delivery.message.to == .owners_parent;
        if (delivery == .message) try AgentsAppRuntime.reserveMessagePlace(self, reporting_host, from_owner);
        const started_by = if (delivery == .message) AgentsAppRuntime.messageStartedBy(self, reporting_host, from_owner, delivery.message.child_id) else null;
        app_agents_runtime.postDelivery(&self.child_handoffs, reporting_host, delivery, started_by) catch |err| {
            if (delivery == .message) AgentsAppRuntime.releaseMessagePlace(self, reporting_host, from_owner);
            return err;
        };
    }

    pub fn subagentMailWaiting(raw: ?*anyopaque, waiting_host: *subagent_tool_host.Runtime) bool {
        const self: *App = @ptrCast(@alignCast(raw.?));
        return AgentsAppRuntime.hostMailWaiting(self, waiting_host);
    }

    pub fn noteUserStop(self: *App, agent: *agents.Agent) void {
        AgentsAppRuntime.noteUserStop(self, agent);
    }

    pub fn noteChildTurnBegun(self: *App, agent: *agents.Agent, author: types.MessageAuthor) void {
        AgentsAppRuntime.noteChildTurnBegun(self, agent, author);
    }

    pub fn postAgentMessage(self: *App, agent: *agents.Agent, text: []const u8, author: types.MessageAuthor, mail: agent_frame.MailKind) !void {
        std.debug.assert(author != .user);
        var place_held = mail == .message;
        defer if (place_held) agent.worker.releaseAgentMessage();
        AgentAppRuntime.ensureProjectContextForMail(self, agent);
        var prompt = try self.snapshotPrompt(agent, text, author, &.{}, null, &.{}, debug_trace.nextTurnId(), false);
        var owned = true;
        defer if (owned) worker_runtime.freeQueuedPrompt(std.heap.c_allocator, prompt);
        prompt.mail = mail;
        if (mail == .message) {
            place_held = false;
            try agent.worker.postReservedMail(std.heap.c_allocator, prompt);
        } else {
            try agent.worker.postMail(std.heap.c_allocator, prompt);
        }
        owned = false;
        WorkerAppRuntime.syncState(self, agent, app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent));
    }

    pub fn requestSkillsRefresh(self: *App) !u64 {
        const home = try skill_loading.resolveSkillsHome(std.heap.c_allocator);
        defer if (home) |value| std.heap.c_allocator.free(value);
        return self.skills.requestRefresh(
            std.heap.c_allocator,
            self.workspace_root,
            home,
            builtin_skills.root_policy,
        );
    }

    pub fn collectPendingTokenPass(self: *App, agent: *agents.Agent) token_pass_check.Readiness {
        if (comptime host_target.is_wasm) return .current;
        return TokenPassCheckRuntime.collectPendingPrompt(self, agent);
    }

    pub fn collectPendingSkillRefresh(
        self: *App,
        pending: *input_submit_runtime.PendingSubmission,
    ) !input_submit_runtime.PendingSkillRefresh {
        if (comptime host_target.is_wasm) return .current;
        const generation = pending.skill_refresh_generation orelse blk: {
            const requested = try self.requestSkillsRefresh();
            pending.skill_refresh_generation = requested;
            break :blk requested;
        };
        return switch (self.skills.generationStatus(generation)) {
            .pending => .pending,
            .current => .current,
            .failed => error.SkillCatalogRefreshFailed,
        };
    }

    fn pollSkillsRefresh(self: *App) !skill_runtime.RefreshCompletion {
        const completion = try self.skills.pollRefresh(
            std.heap.c_allocator,
            self.workspace_root,
            builtin_skills.root_policy,
        );
        if (completion == .adopted) {
            skill_runtime.traceDiagnostics(
                "interactive_refresh",
                self.skills.diagnostics,
            );
        }
        return completion;
    }

    pub fn allowToolForSession(self: *App, agent: *agents.Agent, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        try app_permission_runtime.Runtime(App).allowForSession(self, agent, tool_name, target_path, shell_epoch);
    }

    pub fn permissionReviewerProvider(self: *const App, agent: *const agents.Agent) ?permission_auto_classifier.Provider {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .permission_reviewer;
    }

    pub fn providerSet(self: *const App) provider_set.Set {
        if (self.provider_selection.model_requests_blocked) return .{ .gateway = .{}, .codex = .{}, .grok = .{}, .google = .{} };
        if (comptime host_target.is_wasm) {
            return provider_set.gateway_only(.{
                .capabilities = .{
                    .gateway_prompt_caching = true,
                    .vision_fallback = host_profile.tools,
                },
                .presentation = provider_catalog.find(.gateway),
                .auth_strategy = .vercel,
                .fallback_model_capabilities_fn = vercel_model_policy.capabilitiesForModel,
                .agent_stream = js_host_stream_provider.provider(),
                .model_catalog = js_host_model_catalog.provider,
                .permission_reviewer = if (comptime host_profile.tools)
                    builtin_gateway.permission_reviewer.provider
                else
                    null,
            });
        }
        var providers = builtin_providers.native;
        providers.definitions = self.provider_selection.definitions.definitions;
        if (self.provider_selection.gateway_http_pool) |pool| providers.useGatewayHttpPool(pool);
        if (comptime !host_profile.tools) {
            providers.gateway.permission_reviewer = null;
            providers.codex.permission_reviewer = null;
            providers.grok.permission_reviewer = null;
            providers.google.permission_reviewer = null;
        }
        return providers;
    }

    pub fn describeToolAction(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolAction(self, agent, arena, call, display_target, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveToolActionDisplayTarget(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?[]const u8 {
        return AgentAppRuntime.resolveToolActionDisplayTarget(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveCommandPlacement(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
        return AgentAppRuntime.resolveCommandPlacement(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolAction(agent, arena, call, display_target, advertised_dynamic_tool_names);
    }

    pub fn describeToolActionCompleted(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolActionCompleted(self, agent, arena, call, display_target, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionCompletedWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolActionCompleted(agent, arena, call, display_target, advertised_dynamic_tool_names);
    }

    pub fn describeToolActionDenied(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolActionDenied(self, agent, arena, call, display_target, label, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionDeniedWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolActionDenied(agent, arena, call, display_target, label, advertised_dynamic_tool_names);
    }

    pub fn requestToolPermissionSync(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
        return AgentAppRuntime.requestToolPermissionSync(self, agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn requestToolPermissionSyncWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
        return self.requestToolPermissionSync(agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json);
    }

    pub fn requestPreparedFileMutationPermissionSyncWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
        return AgentAppRuntime.requestPreparedFileMutationPermissionSync(self, agent, arena, call, prepared, review_turn, permission_mode, local_grants, live_authority, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn validateToolCallTexts(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
        return AgentAppRuntime.validateToolCallTexts(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveUnselectedMcpTool(self: *App, agent: *agents.Agent, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
        return AgentAppRuntime.resolveUnselectedMcpTool(self, agent, arena, name, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn checkToolAvailability(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?[]const u8 {
        return AgentAppRuntime.checkToolAvailability(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn permissionTargetForCall(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.permissionTargetForCall(self, agent, arena, call, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn permissionTargetForCallWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.permissionTargetForCall(agent, arena, call, advertised_dynamic_tool_names);
    }

    pub fn preparePermissionStateAction(
        self: *App,
        agent: *agents.Agent,
        arena: Allocator,
        call: ToolCall,
    ) !tool_admission.PreparedPermissionStateAction {
        const ctx = AgentAppRuntime.toolContext(
            self,
            agent,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
        return tool_admission.preparePermissionStateAction(
            ctx.admissionInput(),
            arena,
            call,
        );
    }

    pub fn startModelCacheWarmup(self: *App) void {
        self.loadModelCatalog(.activity);
        if (comptime !host_profile.cooperative_agent) {
            if (!AuthAppRuntime.startupCredentialPending(self)) TokenPassCheckRuntime.start(self);
        }
    }

    pub fn noteFirstFrameForModelCache(self: *App) void {
        if (self.model_cache.noteFirstFramePainted()) |trigger| {
            self.loadModelCatalog(trigger);
        }
    }

    pub fn revalidateModelCache(self: *App) void {
        self.loadModelCatalog(.picker_open);
    }

    fn loadModelCatalog(self: *App, trigger: model_cache_runtime.LoadTrigger) void {
        if (comptime host_profile.cooperative_agent) {
            if (self.auth.credentialNeedsRefresh()) {
                debug_trace.logf("auth", "model_cache_warmup_deferred reason=credential_refresh_required", .{});
                return;
            }
            self.model_cache.loadCooperative(
                js_host_model_catalog.provider,
                self.auth.modelCatalogAccess(),
            );
        } else {
            if (AuthAppRuntime.startupCredentialPending(self)) {
                debug_trace.logf("auth", "model_cache_warmup_deferred reason=startup_credential_pending", .{});
                return;
            }
            self.model_cache.startWarmupWithSharedSignIn(
                self.providerSet().select(provider_runtime.provider(self)).model_catalog orelse return,
                self.auth.modelCatalogAccess(),
                trigger,
                self.auth.backgroundSignIn(),
            );
        }
    }

    pub fn ensureModelCache(self: *App) void {
        self.startModelCacheWarmup();
    }

    pub fn holdModelQueryForCatalog(self: *App, query: []const u8) !bool {
        if (!self.isModelCacheLoading()) self.startModelCacheWarmup();
        if (!self.isModelCacheLoading()) return false;
        try self.model_cache.holdModelQuery(query);
        return true;
    }

    pub fn dropHeldModelQuery(self: *App, reason: []const u8) void {
        self.model_cache.dropHeldModelQuery(reason);
    }

    pub fn markHeldModelQueryStale(self: *App) void {
        self.model_cache.markHeldModelQueryStale();
    }

    pub fn dropHeldModelQueryForScreenChange(self: *App) void {
        const query = self.model_cache.takeHeldModelQuery() orelse return;
        defer self.alloc.free(query);
        debug_trace.logf("catalog", "held model query dropped reason=screen_changed bytes={d}", .{query.len});
        const message = self.alloc.print("Model not changed: you left this chat before the model list loaded. Run /model {f} again.", .{text_utils.terminalSafe(query)}) catch |err| {
            debug_trace.logf("catalog", "held model query notice dropped err={s}", .{@errorName(err)});
            return;
        };
        defer self.alloc.free(message);
        self.writeDomainNotice(.{ .topic = "model", .tone = .warning, .body = message }, true) catch |err| {
            debug_trace.logf("catalog", "held model query notice dropped err={s}", .{@errorName(err)});
        };
    }

    pub fn isModelCacheLoading(self: *App) bool {
        return self.model_cache.isLoading() or AuthAppRuntime.startupCredentialPending(self);
    }

    pub fn isModelCacheFailed(self: *App) bool {
        return self.model_cache.isFailed();
    }

    pub fn isModelCacheReady(self: *App) bool {
        return self.model_cache.isReady();
    }

    pub fn modelCacheFailure(self: *App) ?model_catalog.FailureCategory {
        return self.model_cache.downFailure();
    }

    pub fn snapshotCachedModelIds(self: *App, alloc: Allocator) !?std.ArrayList([]u8) {
        return self.model_cache.snapshotCachedModelIds(alloc);
    }

    pub fn resolvedModelCapabilities(self: *App, model: []const u8) model_capabilities.Capabilities {
        return self.resolvedModelCapabilitiesOf(self.screenAgent(), model);
    }

    pub fn resolvedModelCapabilitiesOf(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.Capabilities {
        const provider = provider_runtime.providerOf(self, agent);
        const bundle = self.providerSet().select(provider);
        const loading = self.isModelCacheLoading();
        var capabilities = model_capabilities.withUltrafastRule(
            model_capabilities.mergeCapabilities(bundle.fallbackModelCapabilities(model), self.model_cache.metadataForModel(model)),
            provider,
            model,
        );
        capabilities.catalog_loading = loading;
        return capabilities;
    }

    pub fn resolveModelCapabilitiesForRequest(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
        _ = try self.model_cache.resolveForRequest(model, &agent.worker.worker_cancel_requested);
        return self.resolvedModelCapabilitiesOf(agent, model);
    }

    pub fn resolveModelCapabilitiesForLaunchEffort(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.ResolveError!model_capabilities.CatalogRead {
        const has_catalog = self.providerSet().select(provider_runtime.providerOf(self, agent)).model_catalog != null;
        const catalog_read = has_catalog and try self.model_cache.waitForLaunchEffort(&agent.worker.worker_cancel_requested);
        return .{ .capabilities = self.resolvedModelCapabilitiesOf(agent, model), .catalog_read = catalog_read };
    }

    pub fn startFileIndex(self: *App) void {
        WorkspaceAppRuntime.startFileIndex(self);
    }

    pub fn fileCompletions(
        self: *App,
        query: []const u8,
        out: []file_index_mod.SearchResult,
        match_spans: []file_index_mod.MatchSpan,
        path_storage: []u8,
    ) app_workspace_runtime.FileCompletionError!usize {
        return WorkspaceAppRuntime.fileCompletions(self, query, out, match_spans, path_storage);
    }

    pub fn fileCompletionsAtRevision(
        self: *App,
        revision: file_index_mod.ReadableRevision,
        query: []const u8,
        out: []file_index_mod.SearchResult,
        match_spans: []file_index_mod.MatchSpan,
        path_storage: []u8,
    ) app_workspace_runtime.FileCompletionError!usize {
        return WorkspaceAppRuntime.fileCompletionsAtRevision(self, revision, query, out, match_spans, path_storage);
    }

    pub fn reconcileDirectoryCompletion(self: *App, eligible: bool) void {
        WorkspaceAppRuntime.reconcileDirectoryCompletion(self, eligible);
    }

    pub fn prepareDirectoryCompletion(self: *App) void {
        WorkspaceAppRuntime.prepareDirectoryCompletion(self);
    }

    pub fn harvestDirectoryCompletion(self: *App, eligible: bool) void {
        WorkspaceAppRuntime.harvestDirectoryCompletion(self, eligible);
    }

    pub fn fileCompletionRevision(self: *const App) file_index_mod.ReadableRevision {
        return WorkspaceAppRuntime.fileCompletionRevision(self);
    }

    pub fn fileCompletionScopeEpoch(self: *const App) u64 {
        return WorkspaceAppRuntime.fileCompletionScopeEpoch(self);
    }

    pub fn fileCompletionsDependOnIndex(self: *const App, query: []const u8) bool {
        return WorkspaceAppRuntime.fileCompletionsDependOnIndex(self, query);
    }

    pub fn isFileIndexLoading(self: *App) bool {
        return self.file_index.currentState() == .loading;
    }

    pub fn isFileIndexFailed(self: *App) bool {
        return self.file_index.currentState() == .failed;
    }

    pub fn refreshFileIndex(self: *App) void {
        if (comptime !host_profile.file_index) return;
        WorkspaceAppRuntime.refreshFileIndex(self);
    }

    pub fn workspaceAccess(self: *App) *app_workspace_runtime.Access {
        return WorkspaceAppRuntime.access(self);
    }

    pub fn workspaceAccessScope(self: *const App) app_workspace_runtime.AccessScope {
        return WorkspaceAppRuntime.scope(self);
    }

    pub fn adoptWorkspaceAccess(self: *App, access: app_workspace_runtime.Access) void {
        WorkspaceAppRuntime.adopt(self, access);
    }

    pub fn installWorkspaceAccess(self: *App, access: *app_workspace_runtime.Access) bool {
        return WorkspaceAppRuntime.install(self, access);
    }

    pub fn refreshWorkspaceAccess(self: *App) app_workspace_runtime.Error!bool {
        return WorkspaceAppRuntime.refreshAvailability(self);
    }

    pub fn isCurrentFileCompletion(
        self: *App,
        query: []const u8,
        path: []const u8,
        kind: file_index_mod.CandidateKind,
    ) bool {
        return WorkspaceAppRuntime.isCurrentFileCompletion(self, query, path, kind);
    }

    pub fn modelCompletions(self: *App, query: []const u8, out: [][]const u8) usize {
        self.ensureModelCache();
        return self.model_cache.modelCompletions(query, out);
    }

    pub fn catalogModelCompletion(self: *App, model: []const u8) ?[]const u8 {
        self.ensureModelCache();
        return self.model_cache.catalogModelCompletion(model);
    }

    pub fn pushText(self: *App, agent: *agents.Agent, text: []const u8) !void {
        try agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
            .text = @constCast(text),
        } });
        if (comptime host_profile.cooperative_agent) {
            try WorkerAppRuntime.tick(self, agent, app_callbacks.Bindings(App).workerEventHandlers(agent));
            try self.flushRequestedFrame();
        }
    }

    pub fn processQueuedWork(self: *App, agent: *agents.Agent, work: WorkItem, failure_provenance: *?@import("core/output/compaction_activity.zig").ErrorProvenance) !void {
        const result = switch (work) {
            .prompt => |job| AgentAppRuntime.processQueuedPrompt(
                self,
                agent,
                job,
                builtin_gateway.retry_count,
                builtin_gateway.defaultChatUrl(),
                failure_provenance,
            ),
            .compact_context => |task| AgentAppRuntime.processContextCompaction(
                self,
                agent,
                task,
                builtin_gateway.retry_count,
                failure_provenance,
            ),
        };
        result catch |err| {
            if (err == error.TurnFinalizationDeliveryFailed) return;
            return err;
        };
    }

    pub fn executeToolCall(self: *App, agent: *agents.Agent, request: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
        if (comptime !host_profile.tools) {
            if (comptime !host_profile.js_host_workspace) {
                return agent_runtime.unavailableHostToolResult(request.result_allocator);
            }
            if (self.workspaceHostInfo() == null) {
                return agent_runtime.unavailableHostToolResult(request.result_allocator);
            }
        }
        return AgentAppRuntime.executeToolCall(self, agent, request, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn executeToolCallWithAdvertised(self: *App, agent: *agents.Agent, request: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
        return self.executeToolCall(agent, request);
    }

    pub fn releaseAgentTerminalLease(self: *App, agent: *agents.Agent, session_id: []const u8) !void {
        return AgentAppRuntime.releaseAgentTerminalLease(
            self,
            agent,
            session_id,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
    }

    pub fn stopSteeringDetachedCommands(self: *App, agent: *agents.Agent, turn_id: u64) !void {
        return AgentAppRuntime.stopSteeringDetachedCommands(
            self,
            agent,
            turn_id,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
    }

    pub fn formatToolExecutionErrorForAgent(self: *App, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        _ = self;
        return app_process_runtime.Runtime(App).formatToolExecutionError(arena, tool_name, err);
    }

    pub fn appendRuntimeContextMessage(self: *App, agent: *agents.Agent, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        try AgentAppRuntime.appendTransientRuntimeContextMessage(self, agent, arena, model, messages, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn appendStaticContextMessage(self: *App, agent: *agents.Agent, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
        try AgentAppRuntime.appendStaticContextMessage(self, agent, arena, messages, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
        if (comptime host_target.is_wasm) {
            try messages.append(arena, .{
                .role = .system,
                .content = browser_capabilities.model_context,
            });
        }
    }

    pub fn writeTranscript(self: *App, text: []const u8, record: bool) !void {
        try self.shell.writeTranscript(self.alloc, &self.metrics, text, record);
    }

    pub fn writeTranscriptClassified(self: *App, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, text, record, class);
    }

    pub fn writeCompletedToolStatus(
        self: *App,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !void {
        try self.shell.writeCompletedToolStatus(self.alloc, &self.metrics, kind, text, record);
    }

    pub fn writeCompletedToolStatusReturningEntryId(
        self: *App,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !u32 {
        return self.shell.writeCompletedToolStatusReturningEntryId(
            self.alloc,
            &self.metrics,
            kind,
            text,
            record,
        );
    }

    pub fn attachHistoricalToolDetail(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetail(self.alloc, entry_id, call, activity_kind, result);
    }

    pub fn attachHistoricalToolDetailWithLifecycle(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
        lifecycle_id: types.ToolLifecycleId,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetailWithLifecycle(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
            lifecycle_id,
        );
    }

    pub fn attachHistoricalToolDetailAfterCommandOutput(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetailAfterCommandOutput(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
        );
    }

    pub fn writeHistoricalQuestionResolution(
        self: *App,
        answers: []const types.QuestionAnswer,
    ) !u32 {
        return self.appendQuestionAnswers(answers);
    }

    pub fn attachHistoricalToolCallWithoutResult(
        self: *App,
        entry_id: u32,
        call: types.ToolCall,
    ) !void {
        try self.shell.attachHistoricalToolCallWithoutResult(self.alloc, entry_id, call);
    }

    pub fn attachHistoricalBridgeCall(
        self: *App,
        entry_id: u32,
        tool: []const u8,
        outcome: types.ToolOutcomeKind,
    ) !void {
        try self.shell.attachHistoricalBridgeCall(self.alloc, entry_id, tool, outcome);
    }

    pub fn attachHistoricalMcpToolName(self: *App, entry_id: u32, name: types.McpToolName) !void {
        try self.shell.attachHistoricalMcpToolName(self.alloc, entry_id, name);
    }

    pub fn attachHistoricalCommandOutput(self: *App, entry_id: u32) void {
        self.shell.attachHistoricalCommandOutput(self.alloc, entry_id);
    }

    pub fn attachHistoricalCancelledCommandDetail(
        self: *App,
        entry_id: u32,
        call: types.ToolCall,
        command_artifact_handle: ?[]const u8,
        replayed_output: bool,
    ) !void {
        try self.shell.attachHistoricalCancelledCommandDetail(
            self.alloc,
            entry_id,
            call,
            command_artifact_handle,
            replayed_output,
        );
    }

    pub fn appendReplaceableTranscriptLine(self: *App, text: []const u8) !u32 {
        return self.shell.appendReplaceableTranscriptLine(self.alloc, &self.metrics, text);
    }

    pub fn appendQuestionAnswers(self: *App, answers: []const types.QuestionAnswer) !u32 {
        return self.shell.appendQuestionAnswers(self.alloc, answers);
    }

    pub fn appendReplaceableTranscriptLineClassified(self: *App, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        return self.shell.appendReplaceableTranscriptLineClassified(self.alloc, &self.metrics, text, class);
    }

    pub fn appendReplaceableTranscriptLineSilent(self: *App, text: []const u8) !u32 {
        return self.shell.appendReplaceableTranscriptLineSilent(self.alloc, text);
    }

    pub fn appendReplaceableTranscriptLineSilentClassified(self: *App, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        return self.shell.appendReplaceableTranscriptLineSilentClassified(self.alloc, text, class);
    }

    pub fn replaceTrailingTranscriptLine(self: *App, text: []const u8) !bool {
        return self.shell.replaceTrailingTranscriptLine(self.alloc, &self.metrics, text);
    }

    pub fn replaceTrailingTranscriptLineSilent(self: *App, text: []const u8) !bool {
        return self.shell.replaceTrailingTranscriptLineSilent(self.alloc, text);
    }

    pub fn writeDomainNotice(self: *App, notice: types.SemanticNotice, record: bool) !void {
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }

    pub fn appendDomainNotice(self: *App, notice: types.SemanticNotice) !u32 {
        return self.shell.appendSemanticNotice(self.alloc, notice);
    }

    pub fn appendReplaceableDomainNotice(self: *App, notice: types.SemanticNotice) !u32 {
        return self.shell.appendReplaceableSemanticNotice(self.alloc, notice);
    }

    pub fn replaceDomainNotice(self: *App, entry_id: u32, notice: types.SemanticNotice) !bool {
        return self.shell.replaceSemanticNotice(self.alloc, entry_id, notice);
    }

    pub fn writeCommandOutputChunk(self: *App, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        try self.shell.writeCommandOutputChunk(self.alloc, &self.metrics, RenderAppRuntime.shellStyles(), stream, text, record);
    }

    pub fn writeCommandOutputChunkForLifecycle(
        self: *App,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_output_content.Stream,
        text: []const u8,
        record: bool,
    ) !void {
        try self.shell.writeCommandOutputChunkForLifecycle(
            self.alloc,
            &self.metrics,
            RenderAppRuntime.shellStyles(),
            lifecycle_id,
            stream,
            text,
            record,
        );
    }

    pub fn flushCommandOutputSummary(self: *App, record: bool) !void {
        try self.shell.flushCommandOutputSummary(self.alloc, &self.metrics, RenderAppRuntime.shellStyles(), record);
    }

    pub fn flushCommandOutputSummaryForLifecycle(self: *App, lifecycle_id: ?types.ToolLifecycleId, record: bool) !void {
        try self.shell.flushCommandOutputSummaryForLifecycle(
            self.alloc,
            &self.metrics,
            RenderAppRuntime.shellStyles(),
            lifecycle_id,
            record,
        );
    }

    pub fn preparePersistedFileDiff(
        self: *App,
        presentation: types.CommittedFilePresentation,
    ) !agent_runtime.DiffEntryPayload {
        _ = self;
        const diff_mod = @import("core/output/diff.zig");
        return diff_mod.formatPersistedFileChangePayload(
            std.heap.c_allocator,
            presentation,
            persistedDiffStyles(),
        );
    }

    fn persistedDiffStyles() @import("core/output/diff.zig").FormatStyles {
        return .{
            .added_fg = ui_render.diff_added_style,
            .removed_fg = ui_render.diff_removed_style,
            .context_fg = ui_render.dim_style,
            .added_marker_fg = ui_render.diff_added_marker_style,
            .removed_marker_fg = ui_render.diff_removed_marker_style,
            .added_word = ui_render.diff_added_word_style,
            .removed_word = ui_render.diff_removed_word_style,
            .reset = ui_render.reset_style,
        };
    }

    pub fn registerAndEmitDiffBlock(self: *App, agent: *agents.Agent, payload: agent_runtime.DiffEntryPayload) !void {
        const diff_mod = @import("core/output/diff.zig");
        const c_alloc = std.heap.c_allocator;

        const id = agent.next_diff_id;
        var appended = false;
        errdefer if (!appended) diff_mod.freeDiffEntryPayload(c_alloc, payload);

        try agent.diff_entries.append(c_alloc, .{
            .id = id,
            .full = payload.full,
            .deferred = payload.deferred,
        });
        appended = true;
        agent.next_diff_id += 1;

        defer c_alloc.free(payload.preview);
        const wrapped = try diff_mod.wrapWithMarkers(c_alloc, id, payload.preview);
        defer c_alloc.free(wrapped);
        try self.writeTranscriptClassified(wrapped, true, .diff_block);
    }

    pub fn fullTranscriptDiffResolver(self: *App) @import("ui/full_transcript_screen.zig").FullDiffResolver {
        return .{
            .context = self,
            .full_for_marker = fullDiffForMarker,
            .has_full_for_lifecycle = hasFullDiffForLifecycle,
        };
    }

    fn fullDiffForMarker(ctx: *anyopaque, id: u32) ?[]const u8 {
        const self: *App = @ptrCast(@alignCast(ctx));
        for (self.screenAgent().diff_entries.items) |*entry| {
            if (entry.id != id) continue;
            SessionAppRuntime.materializeDeferredDiff(self, self.screenAgent(), entry, persistedDiffStyles());
            const full = entry.full orelse return null;
            return full.content;
        }
        return null;
    }

    fn hasFullDiffForLifecycle(
        ctx: *anyopaque,
        lifecycle_id: types.ToolLifecycleId,
    ) bool {
        const self: *App = @ptrCast(@alignCast(ctx));
        for (self.screenAgent().diff_entries.items) |*entry| {
            if (entry.deferred) |deferred| {
                if (!deferred.matches(lifecycle_id)) continue;
                SessionAppRuntime.materializeDeferredDiff(self, self.screenAgent(), entry, persistedDiffStyles());
            }
            const full = entry.full orelse continue;
            if (full.lifecycle_id.turn_id != lifecycle_id.turn_id) continue;
            if (std.mem.eql(u8, full.lifecycle_id.call_id, lifecycle_id.call_id)) return true;
        }
        return false;
    }

    pub fn fullTranscriptSidecarCapability(_: *App, agent: *agents.Agent) ?*session_child_store.SessionChildCapability {
        return SessionAppRuntime.childCapability(agent);
    }

    pub fn pacerTailDue(ctx: *anyopaque, tail_id: u64) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.shell.applyStagedAssistantTail(self.alloc, tail_id);
    }

    pub fn pacerEmit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        _ = try self.shell.streamAssistantChunk(self.alloc, &self.metrics, text);
    }

    pub fn appendAssistantTable(self: *App, table: assistant_presentation.TablePayload) !void {
        _ = try self.shell.appendAssistantTableOwned(self.alloc, table);
    }

    pub fn appendAssistantCodeBlock(self: *App, block: assistant_presentation.CodeBlockPayload) !void {
        _ = try self.shell.appendAssistantCodeBlockOwned(self.alloc, block);
    }

    pub fn appendAssistantThematicRule(self: *App) !void {
        _ = try self.shell.appendAssistantThematicRule(self.alloc);
    }

    pub fn appendHistoryTurn(self: *App, agent: *agents.Agent, turn: types.HistoryTurn) !void {
        try SessionAppRuntime.appendHistoryTurn(self, agent, turn);
    }

    pub fn persistRuntimePreferences(
        self: *App,
        agent: *agents.Agent,
        patch: app_session_runtime.SessionPreferencePatch,
    ) app_session_runtime.PreferenceCommitResult {
        return SessionAppRuntime.commitRuntimePreferences(self, agent, patch);
    }

    pub fn fastModeModelBound(self: *const App, agent: *const agents.Agent) bool {
        return SessionAppRuntime.fastModeModelBound(self, agent);
    }

    pub fn finishPromptPresentation(self: *App, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
        return app_callbacks.Bindings(App).finishPromptPresentation(self, presentation);
    }

    pub fn pacerFinish(ctx: *anyopaque, presentation: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
        const self: *App = @ptrCast(@alignCast(ctx));
        const result = app_callbacks.Bindings(App).finishPromptPresentation(self, presentation);
        if (result == .committed) self.releaseHeldNotifications();
        return result;
    }

    pub fn pacerModelCall(ctx: *anyopaque, record: types.ModelCallRecord) anyerror!void {
        try app_worker_runtime.writeModelCallNotice(ctx, App.pacerNotice, record, false);
    }

    fn pacerNotice(ctx: *anyopaque, notice: types.SemanticNotice) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        try self.writeDomainNotice(notice, true);
    }

    pub fn pacerCallbacks(self: *App) assistant_pacer.TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = App.pacerEmit,
            .finish_ctx = self,
            .finish_fn = App.pacerFinish,
            .model_call_fn = App.pacerModelCall,
            .tail_due_fn = App.pacerTailDue,
        };
    }

    fn nativeClearProbeEligible(self: *const App, agent: *const agents.Agent, byte: u8) bool {
        if (byte < 32 or byte == 127) return false;
        if (io_mod.getenv("TMUX") != null) return false;
        if (self.terminal.alternate_screen_owner != .none) return false;
        if (self.terminal_input_runtime.native_clear_probe.disabled() or
            self.terminal_input_runtime.native_clear_probe.active() or
            self.input_runtime.paste.active() or
            self.terminal_input_runtime.hasPendingTerminalAction() or
            agent.question_prompt.isActive() or
            agent.approval_prompt.isActive() or
            self.auth.apiKeyEntryActive() or
            !self.shell.has_committed_frame or
            !self.shell.footer_viewport.has_frame or
            !self.shell.terminalHoldsCommittedFrame() or
            self.shell.footer_viewport.cursor.row == 0 or
            self.shell.layout.cols < cursor_probe.confirmation_tag_column or
            !shell_runtime.resizeLifecycleIdle(&self.shell) or
            resize_interlock.resizePending() or
            !self.terminal_input_runtime.terminal_cursor_probe.canBegin())
        {
            return false;
        }
        return true;
    }

    pub fn prepareApiKeyInputBoundary(self: *App) void {
        if (self.terminal_input_runtime.native_clear_probe.active()) {
            const discarded = self.terminal_input_runtime.native_clear_probe.settle().len;
            self.terminal_input_runtime.native_clear_probe.clearSettledInput();
            debug_trace.logf(
                "auth",
                "api key stage discarded native-clear probe input bytes={d}",
                .{discarded},
            );
        }

        self.terminal_input_runtime.terminal_cursor_probe.cancel();
        var discarded: usize = 0;
        while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |byte| {
            _ = byte;
            std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
            discarded += 1;
        }
        if (discarded > 0) {
            debug_trace.logf(
                "auth",
                "api key stage discarded cursor-probe input bytes={d}",
                .{discarded},
            );
        }
    }

    fn replayNativeClearProbeInput(self: *App) !void {
        const retained = self.terminal_input_runtime.native_clear_probe.settle();
        defer self.terminal_input_runtime.native_clear_probe.clearSettledInput();
        for (retained) |retained_byte| {
            try self.handleTerminalInputByte(retained_byte);
            if (self.should_exit) return;
        }
    }

    fn handleTerminalInputByte(self: *App, byte: u8) !void {
        try InputAppRuntime.handleTerminalByteAcrossSessionTransition(
            self,
            byte,
            input_limits,
            max_prompt_history,
        );
    }

    fn routeTerminalInputIngress(
        self: *App,
        initial_ingress: input_action.TerminalInputIngress,
    ) !void {
        var ingress = initial_ingress;
        while (true) {
            const replay_byte = try InputAppRuntime.handleTerminalInputIngressWithLimits(
                self,
                ingress,
                input_limits,
                max_prompt_history,
            );
            const replay = replay_byte orelse return;
            const context = try InputAppRuntime.prepareTerminalDecode(self, self.screenAgent()) orelse return;
            ingress = self.terminal_input_runtime.decodeReplayedTerminalByte(replay, context);
        }
    }

    fn finishNativeClearProbe(self: *App, reset_visual_epoch: bool) !void {
        if (reset_visual_epoch) {
            _ = try RenderAppRuntime.resetVisualEpoch(self, .native_clear_probe);
        }
        try self.replayNativeClearProbeInput();
    }

    fn retainDeferredNativeClearProbeInput(self: *App) !bool {
        while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |deferred| {
            if (!self.terminal_input_runtime.native_clear_probe.canRetainBytes(1)) {
                std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
                try self.finishNativeClearProbe(false);
                try self.handleTerminalInputByte(deferred);
                while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |remaining| {
                    std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
                    try self.handleTerminalInputByte(remaining);
                    if (self.should_exit) break;
                }
                return false;
            }
            try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, &.{deferred});
            std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
        }
        return true;
    }

    fn beginNativeClearProbe(self: *App, byte: u8) !bool {
        if (!self.nativeClearProbeEligible(self.screenAgent(), byte)) return false;

        const expected_row = self.shell.footer_viewport.cursor.row;
        try self.terminal_input_runtime.native_clear_probe.begin(self.alloc, expected_row, byte);
        self.terminal_input_runtime.terminal_cursor_probe.begin(
            .ansi_tagged,
            io_mod.milliTimestamp() + cursor_probe.response_idle_timeout_ms,
        ) catch {
            try self.replayNativeClearProbeInput();
            return true;
        };
        self.terminal.requestResizeCursorPosition(.ansi_tagged) catch |err| {
            self.terminal_input_runtime.terminal_cursor_probe.cancel();
            self.terminal_input_runtime.native_clear_probe.disable(false);
            debug_trace.logf("native_clear", "native_clear_probe_write_failed err={s}", .{@errorName(err)});
            try self.replayNativeClearProbeInput();
            return true;
        };
        debug_trace.logf(
            "native_clear",
            "native_clear_probe requested expected_row={d}",
            .{expected_row},
        );
        return true;
    }

    fn handleNativeClearProbeInput(self: *App, byte: u8) !void {
        self.terminal_input_runtime.terminal_cursor_probe.noteInputActivity(io_mod.milliTimestamp());
        switch (self.terminal_input_runtime.terminal_cursor_probe.feed(byte)) {
            .pending => {},
            .position => |position| {
                const expected_row = self.terminal_input_runtime.native_clear_probe.expectedRow();
                const holds_frame = self.shell.terminalHoldsCommittedFrame();
                const reset_visual_epoch = position.row != expected_row and holds_frame;
                debug_trace.logf(
                    "native_clear",
                    "native_clear_probe {s} expected_row={d} observed_row={d}",
                    .{ if (reset_visual_epoch) "mismatch" else if (position.row != expected_row) "ignored_after_cut" else "match", expected_row, position.row },
                );
                try self.finishNativeClearProbe(reset_visual_epoch);
            },
            .late_response => {
                debug_trace.logf("native_clear", "native_clear_probe_late_response_discarded", .{});
            },
            .forward => |forwarded| {
                if (self.terminal_input_runtime.native_clear_probe.canRetainBytes(forwarded.slice().len)) {
                    try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, forwarded.slice());
                    return;
                }

                _ = self.terminal_input_runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp());
                self.terminal_input_runtime.native_clear_probe.disable(true);
                debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
                if (try self.retainDeferredNativeClearProbeInput()) {
                    try self.finishNativeClearProbe(false);
                }
                for (forwarded.slice()) |forwarded_byte| {
                    try self.handleTerminalInputByte(forwarded_byte);
                    if (self.should_exit) return;
                }
            },
        }
    }

    fn collectNativeClearProbeFacts(self: *App) !void {
        switch (InputAppRuntime.pollCursorProbe(self, io_mod.milliTimestamp())) {
            .none => {},
            .probe_timed_out => {
                self.terminal_input_runtime.native_clear_probe.disable(true);
                debug_trace.logf("native_clear", "native_clear_probe_timeout", .{});
                if (!try self.retainDeferredNativeClearProbeInput()) {
                    debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
                    return;
                }
                try self.finishNativeClearProbe(false);
            },
            .late_window_expired => {
                self.terminal_input_runtime.native_clear_probe.finishLateResponse();
                debug_trace.logf("native_clear", "native_clear_probe_late_window_expired", .{});
            },
        }
    }

    fn collectThemeFacts(self: *App) !void {
        const now_ms = io_mod.milliTimestamp();
        InputAppRuntime.pollThemeMonitor(self, now_ms);
        if (!self.sessionPickerOpenHoldsTheme()) app_theme_runtime.Runtime(App).collect(self, now_ms);

        if (ui_render.themeInputLocked()) {
            _ = self.terminal_input_runtime.terminal_theme_monitor.takeSettledUpdate();
            return;
        }

        if (self.sessionPickerOpenHoldsTheme()) {
            self.terminal_input_runtime.terminal_theme_monitor.holdSettledUpdate("session_picker_open");
        } else if (self.terminal_input_runtime.terminal_theme_monitor.takeSettledUpdate()) |update| {
            debug_trace.logf("theme", "theme_update_settled light={s} rgb={s}", .{
                if (update.light) "true" else "false",
                if (update.rgb == null) "fallback" else "terminal",
            });
            try RenderAppRuntime.applyThemeUpdate(self, update.light, update.rgb);
        }
        if (InputAppRuntime.terminalPasteActive(self) or
            self.terminal_input_runtime.native_clear_probe.active() or
            self.terminal_input_runtime.native_clear_probe.awaitingLateResponse())
        {
            return;
        }
        if (self.terminal_input_runtime.terminal_theme_monitor.takeQueryRequest(now_ms)) |request| {
            debug_trace.logf("theme", "theme_query_requested kind={s}", .{@tagName(request)});
            const query_result = switch (request) {
                .response_fence => self.terminal.requestThemeResponseFence(),
                .background => self.terminal.requestThemeBackground(),
            };
            query_result catch |err| {
                self.terminal_input_runtime.terminal_theme_monitor.failQuery(now_ms);
                debug_trace.logf("theme", "theme_query_failed kind={s} err={s}", .{
                    @tagName(request),
                    @errorName(err),
                });
            };
        }
        if (self.terminal_input_runtime.terminal_theme_monitor.takeRearmRequest(now_ms)) {
            debug_trace.logf("theme", "theme_notifications_rearmed", .{});
            self.terminal.enableThemeNotifications() catch |err| {
                debug_trace.logf("theme", "theme_notification_enable_failed err={s}", .{@errorName(err)});
            };
            self.terminal.requestThemeColorScheme() catch |err| {
                debug_trace.logf("theme", "theme_color_scheme_query_failed err={s}", .{@errorName(err)});
            };
        }
    }

    fn collectBracketedPasteFacts(self: *App) void {
        if (!self.terminal_input_runtime.bracketed_paste_rearm.take(io_mod.milliTimestamp())) return;
        self.terminal.enableBracketedPaste(self.terminal_input_runtime.paste_events_enabled) catch |err| {
            debug_trace.logf("input", "bracketed_paste_rearm_failed err={s}", .{@errorName(err)});
        };
    }

    pub fn loopCollectFacts(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;

        if (comptime !host_target.is_wasm) {
            if (self.file_index.joinThreadIfDone(std.heap.c_allocator)) {
                self.shell.render_requests.request(.footer);
            }
            switch (try self.pollSkillsRefresh()) {
                .none, .unchanged => {},
                .adopted, .failed => self.shell.render_requests.request(.footer),
            }
            try app_commands.Handlers(App).collectSkillsRefreshFacts(self, self.screenAgent());
        }
        if (comptime host_profile.native_auth) {
            try AuthAppRuntime.collectStartupCredentialFacts(self);
            AuthAppRuntime.collectDeferredStartupInventory(self);
        }
        if (comptime host_profile.durable_sessions) {
            SessionAppRuntime.collectInterruptedTurnHint(self);
            SessionAppRuntime.renameRexSessionAfterFirstFrame(self);
            try SessionAppRuntime.pollPendingInputRestore(self, self.screenAgent());
        }
        try app_commands.Handlers(App).collectHookGateFacts(self);
        InputSubmitRuntime.collectPendingSubmissionFacts(self, self.screenAgent());
        try InputSubmitRuntime.collectLaunchPromptFacts(self, max_prompt_history);
        InputAppRuntime.collectFilePickerFacts(self, self.screenAgent());
        if (comptime !host_target.is_wasm) try InputAppRuntime.collectClipboardImageFacts(self);

        try self.collectThemeFacts();
        self.collectBracketedPasteFacts();
        if (comptime !host_target.is_wasm) try TerminalClipboardAppRuntime.collectFacts(self);

        if (comptime !host_target.is_wasm) {
            UpgradeAppRuntime.collectUpgradeFacts(self);
        }
        app_permission_runtime.Runtime(App).tick(
            self,
            app_permission_runtime.monotonicMillis(),
        );
        InstancesAppRuntime.syncRecord(self);

        if (try self.model_cache.pollLoadTransition()) {
            TokenPassCheckRuntime.observeCatalog(self);
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (try app_commands.Handlers(App).collectHeldModelQueryFacts(self, self.screenAgent())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (try app_commands.Handlers(App).collectUsageDashboardFacts(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (try app_commands.Handlers(App).collectInfoPanelFacts(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (comptime !build_options.libfx) try app_commands.Handlers(App).collectModFacts(self);
        try app_commands.Handlers(App).collectMcpHostFacts(self, self.screenAgent());
        try app_commands.Handlers(App).collectHookVerbFacts(self);
        try app_commands.Handlers(App).collectFolderTrustFacts(self);
        if (self.launch_completion.refresh(self.alloc, self.input_runtime.edit_state.input.items, io_mod.homeDir(), self.workspace_root, self.instances.seed.launchDefaults())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (self.theme_catalog.collect(self.alloc, self.input_runtime.edit_state.input.items, @import("core/themes/themes.zig").markedValue())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        try app_commands.Handlers(App).collectShellSnapshotFacts(self);
        try app_commands.Handlers(App).collectCreditsFacts(self);
        if (try TokenPassCheckRuntime.collect(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (comptime host_profile.native_auth or host_profile.js_host_auth) {
            try AuthAppRuntime.collectProviderPreparationFacts(self, self.screenAgent());
            try AuthAppRuntime.collectSourceInventoryFacts(self, self.screenAgent());
            try AuthAppRuntime.collectSignInFacts(self, self.screenAgent());
        }
        if (comptime host_profile.native_auth) {
            try AuthAppRuntime.collectApiKeySaveFacts(self, self.screenAgent());
            try AuthAppRuntime.collectRemoteRevocationFacts(self);
            try AuthAppRuntime.collectTeamListFacts(self);
        }
        try self.processNextCooperativePrompt(self.screenAgent());

        const cols_before_resize = self.shell.layout.cols;
        if (self.terminal_input_runtime.native_clear_probe.active() or
            self.terminal_input_runtime.native_clear_probe.awaitingLateResponse())
        {
            try self.collectNativeClearProbeFacts();
        } else {
            shell_runtime.collectResizeFacts(
                self.terminal,
                &self.shell,
                &self.metrics,
                &self.terminal_input_runtime.terminal_cursor_probe,
                &resize_interlock,
                footer_rows,
                resize_debounce_ms,
                !InputAppRuntime.terminalPasteActive(self) and !self.auth.apiKeyEntryActive(),
            ) catch |err| {
                if (err != error.TerminalTooSmall and err != error.UnableToReadTerminalSize) {
                    return err;
                }
            };
        }
        if (self.screenAgent().question_prompt.isActive() and cols_before_resize != self.shell.layout.cols) {
            self.shell.render_requests.request(.modal);
        }
        if (cols_before_resize != self.shell.layout.cols) {
            self.input_runtime.vertical_navigation.reset();
        }

        if (comptime !host_target.is_wasm) {
            try SessionAppRuntime.pollSessionPicker(self, self.screenAgent());
            if (try AgentsAppRuntime.pollSessionTitles(self)) {
                RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
            }
            const dropped = AgentsAppRuntime.dropClosedSubagents(self) catch |err| blk: {
                debug_trace.logf("host", "closed subagents not dropped err={s}", .{@errorName(err)});
                break :blk false;
            };
            if (dropped) RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (self.shell.transcript_archive_request) |back| {
            SessionAppRuntime.loadTranscriptArchive(self, self.screenAgent(), back) catch |err| {
                debug_trace.logf("full_transcript_cache", "archive_load_failed back={d} err={s}", .{ back, @errorName(err) });
                if (err == error.TranscriptArchiveDamaged) self.shell.damageTranscriptArchive() else self.shell.failTranscriptArchive();
                RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
            };
        }
        const archive_installed = SessionAppRuntime.pollTranscriptArchive(self, self.screenAgent()) catch |err| blk: {
            debug_trace.logf("full_transcript_cache", "archive_load_failed err={s}", .{@errorName(err)});
            if (err == error.TranscriptArchiveDamaged) self.shell.damageTranscriptArchive() else self.shell.failTranscriptArchive();
            break :blk true;
        };
        if (archive_installed and self.shell.fullTranscriptActive()) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        try self.shell.prewarmFullTranscriptPage(
            self.fullTranscriptSidecarCapability(self.screenAgent()),
            self.fullTranscriptDiffResolver(),
        );
        if (try self.shell.pollFullTranscriptPageLoad()) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        if (!self.shell.fullTranscriptActive() and
            self.shell.takeReadyFullTranscriptOpen() and
            self.terminal.alternate_screen_owner == .none and
            !self.screenAgent().approval_prompt.isActive())
        {
            try app_lifecycle.openFullTranscript(
                self.alloc,
                &self.terminal,
                &self.shell,
                &self.metrics,
            );
            debug_trace.logf(
                "full_transcript",
                "depth_transition from=inline to=full route=root trigger=ctrl_o",
                .{},
            );
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        if (self.shell.takeFullTranscriptPreparationFailure()) {
            if (self.shell.fullTranscriptActive()) {
                try app_lifecycle.closeFullTranscript(
                    self.alloc,
                    &self.terminal,
                    &self.shell,
                    &self.metrics,
                );
            }
            try self.writeDomainNotice(.{
                .topic = "transcript",
                .tone = .@"error",
                .body = "Full transcript preparation failed. The reader was closed instead of showing stale content.",
            }, true);
        }
        const input_now_ms = io_mod.milliTimestamp();
        try InputAppRuntime.expireTerminalInputGestures(self, self.screenAgent(), input_now_ms);
        try InputAppRuntime.endStalledContinuation(self, self.screenAgent(), input_now_ms);
        const terminal_input = InputAppRuntime.flushQuietTerminalAction(self, input_now_ms, input_escape_timeout_ms);
        try self.routeTerminalInputIngress(terminal_input);
        AgentsAppRuntime.takePosts(self);
        if (comptime !host_target.is_wasm) {
            if (self.monitor_enabled) MonitorAppRuntime.tick(self);
        }
        try tickAgentInContext({}, self, self.screenAgent());
        try AgentsAppRuntime.tickChildren(self, {}, tickAgentInContext);
        AgentsAppRuntime.noteFinishedTurns(self);
        self.releaseHeldNotifications();
        AgentsAppRuntime.settleChildRuns(self);
        AgentsAppRuntime.settleLentQuestion(self);
        AgentsAppRuntime.settleModelChoiceTarget(self);
        AgentsAppRuntime.settleLentWaitCard(self);
        AgentsAppRuntime.lendPrompt(self);
        AgentsAppRuntime.reportSubagentStatus(self);
        HerdrAppRuntime.reconcile(self);
        SessionAppRuntime.reportProgramResume(self);
        SessionAppRuntime.noticeRexRule(self);
    }

    pub fn returnLentQuestion(self: *App) void {
        _ = AgentsAppRuntime.returnQuestion(self);
    }

    pub fn returnLentWaitCard(self: *App) void {
        _ = AgentsAppRuntime.returnWaitCard(self);
    }

    pub fn waitCardShows(self: *const App) bool {
        return self.wait_card_lender != null;
    }

    pub fn openAgentAt(self: *App, key: usize) ?*agents.Agent {
        return AgentsAppRuntime.openAgentAt(self, key);
    }

    pub fn requestWaitsForUser(self: *App, agent: *agents.Agent) bool {
        return AgentsAppRuntime.agentRequestWaitsForUser(self, agent);
    }

    pub fn answerWaitCard(self: *App, choice: wait_card.Choice) !bool {
        return AgentsAppRuntime.answerWaitCard(self, choice);
    }

    pub fn openModelPickerFor(self: *App, agent: *agents.Agent) !void {
        try input_completion_runtime.CompletionRuntime(App).openModelPickerForAgent(self, agent, "card_model_picker");
    }

    pub fn noteChildQuestionPrompt(self: *App, agent: *agents.Agent, source: worker_runtime.QuestionPromptSource) void {
        AgentsAppRuntime.noteChildQuestionPrompt(self, agent, source);
    }

    pub fn agentWaitsForSignIn(self: *App, agent: *agents.Agent) bool {
        return AgentsAppRuntime.agentWaitsForSignIn(self, agent);
    }

    pub fn fastModeOf(self: *App, agent: *const agents.Agent) bool {
        return AgentsAppRuntime.fastModeOf(self, agent);
    }

    pub fn setFastModeFor(self: *App, agent: *agents.Agent, enabled: bool) void {
        AgentsAppRuntime.setFastModeFor(self, agent, enabled);
    }

    pub fn questionLentToMain(self: *const App) bool {
        return self.question_lender != null;
    }

    pub fn answerLentQuestion(self: *App, comptime body: fn (*App, *agents.Agent) anyerror!void) !bool {
        return AgentsAppRuntime.answerLentQuestion(self, body);
    }

    pub fn prepareSubagentOnScreen(self: *App, agent: *agents.Agent) !bool {
        return AgentsAppRuntime.prepareOwnTurn(self, agent);
    }

    pub fn openSubagentTurnWork(self: *App) void {
        AgentsAppRuntime.openOwnTurnWork(self);
    }

    pub fn launchInstance(self: *App, profile_name: ?[]const u8) !void {
        try InstancesAppRuntime.launchAndShow(self, profile_name);
    }

    pub fn launchStartupInstances(self: *App) void {
        InstancesAppRuntime.launchStartupInstances(self);
    }

    pub fn closeInstanceOnScreen(self: *App) !void {
        try InstancesAppRuntime.closeOnScreen(self);
    }

    pub fn openAgentsMenu(self: *App) !void {
        app_commands.Handlers(App).closeFooterMenus(self);
        try AgentsAppRuntime.openMenu(self);
    }

    pub fn closeQueryMenus(self: *App, agent: *agents.Agent, reason: []const u8) void {
        _ = app_commands.Handlers(App).closeQueryMenus(self, agent, reason);
    }

    fn closeQueryMenusForAuthPicker(context: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context));
        self.closeQueryMenus(if (self.agent_on_screen) |child| &child.agent else &self.main_agent, "auth_picker_opened");
    }

    pub fn closeAgentsMenu(self: *App) void {
        _ = AgentsAppRuntime.closeMenu(self);
    }

    pub fn agentsMenuProjection(self: *App) render_input.AgentsMenuProjection {
        return AgentsAppRuntime.menuProjection(self);
    }

    pub fn applyInstanceProfile(self: *App, agent: *agents.Agent, name: []const u8) !void {
        if (comptime host_profile.tools) {
            try ProfileAppRuntime.applyProfile(self, agent, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            try ProfileAppRuntime.reportProfile(self, agent, "instance");
        }
    }

    pub fn applyFirstInstanceProfile(self: *App, name: []const u8) !void {
        if (comptime host_profile.tools) {
            try ProfileAppRuntime.applyLaunchProfile(self, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            try ProfileAppRuntime.applyLaunchMode(self);
        }
    }

    pub fn instanceProfileMode(_: *App, agent: *agents.Agent, parent: PermissionMode) PermissionMode {
        return ProfileAppRuntime.profileMode(agent, "instance", parent);
    }

    pub fn footerAgentLabel(self: *App) []const u8 {
        return AgentsAppRuntime.footerIndicator(self);
    }

    pub fn subagentOnScreen(self: *const App) bool {
        const on_screen = self.agent_on_screen orelse return false;
        return on_screen.agent.role == .subagent;
    }

    pub fn subagentHome(self: *App, name_buf: []u8) ?AgentsAppRuntime.Home {
        return AgentsAppRuntime.homeOfScreen(self, name_buf);
    }

    pub fn screenAgentId(self: *const App) []const u8 {
        return if (self.agent_on_screen) |child| child.id else "main";
    }

    pub fn subagentIdOf(self: *App, agent: *const agents.Agent) ?[]const u8 {
        if (agent.role != .subagent) return null;
        for (self.child_agents.items) |child| {
            if (&child.agent == agent) return child.id;
        }
        return null;
    }

    pub fn notePromptAsked(self: *App, agent: *const agents.Agent, kind: AgentsAppRuntime.PromptKind) void {
        AgentsAppRuntime.notePromptAsked(self, agent, kind);
    }

    pub fn withdrawAnsweredApproval(self: *App, agent: *agents.Agent) void {
        AgentsAppRuntime.withdrawAnsweredApproval(self, agent);
    }

    pub fn keepLentApproval(self: *App, agent: *agents.Agent, pending: ?permission_request.PermissionRequest) bool {
        return AgentsAppRuntime.keepLentApproval(self, agent, pending);
    }

    pub fn lentApproval(self: *App) ?[]const u8 {
        const child = AgentsAppRuntime.lentApproval(self, self.screenAgent()) orelse return null;
        return child.id;
    }

    pub fn approvalWorker(self: *App, agent: *agents.Agent) *WorkerRuntime {
        return AgentsAppRuntime.approvalWorker(self, agent);
    }

    pub fn answerLentApproval(self: *App, agent: *agents.Agent, comptime body: fn (*App, *agents.Agent) anyerror!void) !bool {
        return AgentsAppRuntime.answerLentApproval(self, agent, body);
    }

    pub fn subagentDisplayName(self: *App, id: []const u8) []const u8 {
        const child = AgentsAppRuntime.findChild(self, id) orelse return id;
        return child.displayName();
    }

    pub fn agentNameOf(self: *App, agent: *const agents.Agent) []const u8 {
        return AgentsAppRuntime.agentNameOf(self, agent);
    }

    pub fn hiddenAgentWaitingNote(self: *App, buf: []u8) []const u8 {
        return AgentsAppRuntime.waitingNote(self, buf);
    }

    pub fn hiddenAgentWorkingNote(self: *App, buf: []u8) []const u8 {
        return AgentsAppRuntime.workingNote(self, buf);
    }

    pub fn subagentWaitStatus(self: *App) app_agents_runtime.SubagentWait {
        return AgentsAppRuntime.subagentWaitStatus(self);
    }

    pub fn subagentWaitCount(self: *App) usize {
        return AgentsAppRuntime.subagentWaitCount(self);
    }

    fn tickAgentWorkerOnce(
        self: *App,
        agent: *agents.Agent,
        handlers: app_worker_runtime.WorkerEventHandlers,
    ) anyerror!void {
        if (comptime host_target.is_wasm) {
            try WorkerAppRuntime.tick(self, agent, handlers);
        } else {
            try WorkerAppRuntime.tickWithinBudget(self, agent, handlers, app_worker_runtime.interactive_drain_budget_ns);
        }
    }

    fn tickAgentInContext(_: void, self: *App, agent: *agents.Agent) anyerror!void {
        SessionAppRuntime.ensureTranscriptWindow(self, agent);
        const was_paused_by_prompt = app_callbacks.Bindings(App).pacerPausedByPrompt(self, agent);
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(agent);
        AgentAppRuntime.serviceMcpCallBuilds(self, agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
        try tickAgentWorkerOnce(self, agent, handlers);
        const now_paused_by_prompt = app_callbacks.Bindings(App).pacerPausedByPrompt(self, agent);
        if (!was_paused_by_prompt and now_paused_by_prompt and agent.worker.hasPendingEvents()) {
            try tickAgentWorkerOnce(self, agent, handlers);
        }
        const now_ns = io_mod.nanoTimestamp();
        if (!now_paused_by_prompt) {
            try self.pacer.tick(self.alloc, now_ns, self.pacerCallbacks());
        } else {
            self.pacer.pause(now_ns);
        }
    }

    pub fn loopCommitFrame(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        defer SessionAppRuntime.finishDeferredSessionInputReplay(self, self.screenAgent());
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;
        if (self.terminal_input_runtime.native_clear_probe.active()) return;
        _ = self.admitPendingResizeSignal("post_input");
        InputAppRuntime.prepareFilePicker(self, self.screenAgent());
        if (comptime !host_target.is_wasm) {
            if (self.shell.sessionScrollbackHandoffPending()) {
                try SessionAppRuntime.settlePendingLiveSessionTransition(self, self.screenAgent());
                if (self.shell.sessionScrollbackHandoffPending()) return;
            }
        }
        _ = try InputAppRuntime.flushDeferredSessionInput(self, input_limits, max_prompt_history);
        if (self.should_exit) return;
        if (!InputAppRuntime.holdFrameForFileListing(self, self.screenAgent(), app_permission_runtime.monotonicMillis())) try self.flushRequestedFrame();
        if (comptime !host_target.is_wasm) {
            try SessionAppRuntime.settlePendingLiveSessionTransition(self, self.screenAgent());
            if (try InputAppRuntime.flushDeferredSessionInput(self, input_limits, max_prompt_history)) try self.flushRequestedFrame();
        }
    }

    pub fn admitPendingApprovalResize(self: *App) bool {
        return self.admitPendingResizeSignal("approval_input");
    }

    pub fn claimApprovalAffirmative(_: *App) bool {
        return resize_interlock.claimAffirmative();
    }

    pub fn releaseApprovalAffirmative(_: *App) void {
        resize_interlock.releaseAffirmative();
    }

    pub fn admitPendingResizeSignal(self: *App, source: []const u8) bool {
        return shell_runtime.admitResizeSignal(
            &self.shell,
            &resize_interlock,
            io_mod.milliTimestamp(),
            resize_debounce_ms,
            source,
        );
    }

    fn handleCursorDeferredInputByte(self: *App, byte: u8) !void {
        if (self.terminal_input_runtime.native_clear_probe.active()) {
            if (self.terminal_input_runtime.native_clear_probe.canRetainBytes(1)) {
                try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, &.{byte});
                return;
            }

            _ = self.terminal_input_runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp());
            self.terminal_input_runtime.native_clear_probe.disable(true);
            debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
            try self.finishNativeClearProbe(false);
        }
        try self.handleTerminalInputByte(byte);
    }

    fn routeActivePasteTransportByte(self: *App, byte: u8) !bool {
        return InputAppRuntime.routeActivePasteIngressByteWithLimits(
            self,
            byte,
            input_limits,
            max_prompt_history,
        );
    }

    fn handleAfterThemeMonitorByte(self: *App, byte: u8) !void {
        if (try self.routeActivePasteTransportByte(byte)) return;
        if (!self.terminal_input_runtime.terminal_cursor_probe.interceptsInput()) {
            if (try self.beginNativeClearProbe(byte)) return;
            try self.handleTerminalInputByte(byte);
            return;
        }

        if (self.terminal_input_runtime.native_clear_probe.active()) {
            try self.handleNativeClearProbeInput(byte);
            return;
        }

        self.terminal_input_runtime.terminal_cursor_probe.noteInputActivity(io_mod.milliTimestamp());
        switch (self.terminal_input_runtime.terminal_cursor_probe.feed(byte)) {
            .pending => {},
            .position => |position| {
                shell_runtime.completeResizeCursorProbe(&self.shell, position);
            },
            .late_response => {
                if (self.terminal_input_runtime.native_clear_probe.awaitingLateResponse()) {
                    self.terminal_input_runtime.native_clear_probe.finishLateResponse();
                    debug_trace.logf("native_clear", "native_clear_probe_late_response_discarded", .{});
                } else {
                    debug_trace.logf("resize", "cursor_measure_late_response_discarded", .{});
                }
            },
            .forward => |forwarded| {
                for (forwarded.slice()) |forwarded_byte| {
                    try self.handleTerminalInputByte(forwarded_byte);
                    if (self.should_exit) return;
                }
            },
        }
    }

    fn handleThemeMonitorByte(self: *App, byte: u8) !void {
        const now_ms = io_mod.milliTimestamp();
        const monitor = &self.terminal_input_runtime.terminal_theme_monitor;
        if (comptime !host_target.is_wasm) {
            monitor.expectClipboardReply(self.terminal_input_runtime.terminal_clipboard_reader.pending());
        }
        switch (monitor.feed(byte, now_ms)) {
            .pending, .consumed => {},
            .clipboard_packet => if (comptime !host_target.is_wasm) {
                self.terminal_input_runtime.terminal_clipboard_reader.beginPacket(self.alloc, now_ms);
            },
            .clipboard_mode => |support| if (comptime !host_target.is_wasm) {
                self.terminal_input_runtime.terminal_clipboard_reader.noteModeReport(self.alloc, support, now_ms);
            },
            .forward => |forwarded| {
                for (forwarded.slice()) |forwarded_byte| {
                    try self.handleAfterThemeMonitorByte(forwarded_byte);
                    if (self.should_exit) return;
                }
            },
        }
    }

    pub fn loopHandleByte(ctx: *anyopaque, byte: u8) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;
        const deferred_source = self.terminal_input_runtime.consumeDeferredTerminalInputDispatch();

        if (deferred_source) |source| {
            switch (source) {
                .cursor_probe => {
                    if (try self.routeActivePasteTransportByte(byte)) return;
                    try self.handleCursorDeferredInputByte(byte);
                },
                .theme_monitor => try self.handleAfterThemeMonitorByte(byte),
            }
            return;
        }

        const clipboard_reader = &self.terminal_input_runtime.terminal_clipboard_reader;
        if (comptime !host_target.is_wasm) {
            if (clipboard_reader.ownsInput() and clipboard_reader.feedOwnedByte(
                self.alloc,
                byte,
                io_mod.milliTimestamp(),
            )) return;
        }

        switch (ui_input.terminalInputOwner(
            &self.terminal_input_runtime.terminal_theme_monitor,
            InputAppRuntime.terminalPasteActive(self),
        )) {
            .theme_monitor => {
                try self.handleThemeMonitorByte(byte);
                return;
            },
            .paste => {
                const routed = try self.routeActivePasteTransportByte(byte);
                std.debug.assert(routed);
                return;
            },
            .fx_input => {},
        }

        if (self.terminal_input_runtime.terminal_theme_monitor.enabled) {
            try self.handleThemeMonitorByte(byte);
            return;
        }
        try self.handleAfterThemeMonitorByte(byte);
    }

    pub fn loopSettleInputDeliveryEpoch(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        try self.terminal_input_runtime.markDeferredSessionDeliveryEpoch(self.alloc);
        if (!InputAppRuntime.terminalPasteActive(self)) return;
        try InputAppRuntime.settleTerminalPasteDeliveryEpochWithLimits(
            self,
            self.screenAgent(),
            input_limits,
        );
    }

    pub fn loopNextCollectedByte(ctx: *anyopaque) ?u8 {
        const self: *App = @ptrCast(@alignCast(ctx));
        return self.terminal_input_runtime.takeDeferredTerminalInputByte();
    }
};

comptime {
    if (!builtin.is_test and !host_target.is_wasm) {
        @export(&main, .{ .name = "main" });
    }
}

pub fn runWasmTerminal(init: std.process.Init) !void {
    if (comptime !host_target.is_wasm or build_options.wasm_surface != .term) {
        @compileError("runWasmTerminal requires -Dwasm-surface=term");
    }
    io_mod.setIo(init.io);
    io_mod.setEnvironMap(init.environ_map);
    const alloc = std.heap.c_allocator;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args.deinit();
    _ = args.skip();
    var cli_args: std.ArrayList([:0]const u8) = .empty;
    defer cli_args.deinit(alloc);
    while (args.next()) |arg| try cli_args.append(alloc, arg);

    const parsed = try cli_surface.parseInteractiveLaunch(
        alloc,
        cli_args.items,
        builtin_commands.topLevelRegistry(),
    );
    var launch = switch (parsed) {
        .interactive => |value| value,
        .noninteractive => |value| {
            var noninteractive = value;
            defer noninteractive.deinit(alloc);
            return error.WasmTerminalInteractiveLaunchRequired;
        },
    };
    defer launch.deinit(alloc);
    if (launch.requested_resume) |*target| {
        if (try cli_surface.resolveResumeFolder(alloc, target)) |_| return error.WasmTerminalResumeFolderRefused;
    }
    const outcome = try app_entry_runtime.runInteractiveCooperative(App, alloc, &launch, .local);
    switch (outcome) {
        .returned => {},
        .exit => |code| if (code != 0) return error.WasmTerminalExited,
    }
}

pub fn main(c_argc: c_int, c_argv: [*][*:0]c_char, c_envp: [*:null]?[*:0]c_char) callconv(.c) c_int {
    std.Thread.maybeAttachSignalStack();
    std.debug.maybeEnableSegfaultHandler();
    io_mod.reserveClosedStandardStreams();
    mainC(c_argc, c_argv, c_envp) catch return 1;
    return 0;
}

fn mainC(c_argc: c_int, c_argv: [*][*:0]c_char, c_envp: [*:null]?[*:0]c_char) !void {
    ui_program_resume.takeToken(c_envp);
    if (c_argc > 0) ui_program_resume.rememberProgramName(c_argv[0]);
    const raw_args = rawArgs(c_argc, c_argv);
    const raw_env: RawEnviron = @ptrCast(c_envp);
    if (isBuiltinRunnerInvocation(raw_args)) runBuiltinRunner(raw_args, raw_env);
    try useFxHomeFromEnv(raw_env);

    if (mcp_owner.isModeRaw(raw_args)) {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        debug_trace.configureFromEnv(processAllocator(), ".");
        try mcp_owner.run(processAllocator(), std.mem.sliceTo(raw_args[2], 0), build_options.app_version);
        return;
    }

    if (isRushInternalModeRaw(raw_args)) {
        io_mod.setRawEnviron(raw_env);
        var rush_args: [64][*:0]const u8 = undefined;
        const rush_arg_slice = rushArgsFromRaw(raw_args, &rush_args);
        var threaded = std.Io.Threaded.init(processAllocator(), .{
            .argv0 = .init(argsFromRaw(rush_arg_slice)),
            .environ = .{ .block = environBlockFromRaw(raw_env) },
        });
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        const status = try runRushEmbed(processAllocator(), rush_arg_slice, environBlockFromRaw(raw_env));
        exitFast(status);
    }

    if (comptime terminal_native_session.isSupported()) {
        if (terminal_native_session.isControlModeRaw(raw_args)) {
            io_mod.setRawEnviron(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_native_session.runControlMarker(raw_args);
            return;
        }
        if (terminal_native_session.isLauncherModeRaw(raw_args)) {
            io_mod.setRawEnviron(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_native_session.runLauncher(processAllocator());
            return;
        }
    }

    if (shouldRunBenchmarkNoArgRaw(raw_args, raw_env)) {
        switch (cli_surface.parse(builtin_commands.top_level_registry, &.{})) {
            .interactive => exitFast(0),
            else => exitFast(1),
        }
    }

    var cli_arg_buf: [64][:0]const u8 = undefined;
    const cli_args = if (raw_args.len <= 1) &.{} else try cliArgsFromRaw(raw_args, &cli_arg_buf);
    if (command_runner.isForegroundSessionInvocation(cli_args)) {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        try command_runner.runForegroundSessionBootstrap(cli_args);
        return;
    }
    if (cli_args.len > 0 and isTopLevelHelp(cli_args)) {
        try writeTopLevelHelpFast(raw_env);
        exitFast(0);
    }
    try runNonBenchmark(raw_args, raw_env, cli_args);
}

fn useFxHomeFromEnv(raw_env: RawEnviron) !void {
    const value = rawEnvValue(raw_env, "FX_HOME") orelse return;
    profile_paths.useFxHome(value, rawEnvValue(raw_env, "HOME")) catch |err| {
        try writeStderrFast(switch (err) {
            error.FxHomeNotAbsolute => "fx: FX_HOME must be an absolute path\n",
            error.FxHomeIsRoot => "fx: FX_HOME can't be the root folder\n",
            error.FxHomeIsHome => "fx: FX_HOME can't be your home folder; fx keeps its folder private\n",
        });
        exitFast(1);
    };
    if (namesNonFolderRaw(value)) {
        try writeStderrFast("fx: FX_HOME must name a folder, but it or a folder above it is a file\n");
        exitFast(1);
    }
    if (profile_paths.fxHomeParent()) |parent| createFolderPathRaw(parent);
}

fn namesNonFolderRaw(path: []const u8) bool {
    var buffer: [std.Io.Dir.max_path_bytes + 2]u8 = undefined;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0 or trimmed.len + 2 > buffer.len) return false;
    @memcpy(buffer[0..trimmed.len], trimmed);
    buffer[trimmed.len] = '/';
    buffer[trimmed.len + 1] = 0;
    const rc = std.c.access(@ptrCast(&buffer), std.c.F_OK);
    return rc != 0 and std.posix.errno(rc) == .NOTDIR;
}

fn createFolderPathRaw(path: []const u8) void {
    var buffer: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    if (path.len == 0 or path.len >= buffer.len) return;
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end != path.len and path[end] != '/') continue;
        @memcpy(buffer[0..end], path[0..end]);
        buffer[end] = 0;
        _ = std.c.mkdir(@ptrCast(&buffer), 0o755);
    }
}

fn writeTopLevelHelpFast(raw_env: RawEnviron) !void {
    const columns = topLevelHelpColumns(raw_env);
    const style = topLevelHelpStyle(raw_env);
    var buffer: [builtin_commands.top_level_help_fast_buffer_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    io_mod.setRawEnviron(raw_env);
    const text = try command_specs.renderTopLevelHelpWithStyle(
        fixed.allocator(),
        builtin_commands.topLevelRegistry(),
        columns,
        version,
        style,
    );
    try writeStdoutFast(text);
}

fn isBuiltinRunnerInvocation(raw_args: []const [*:0]const u8) bool {
    return raw_args.len >= 2 and std.mem.eql(u8, std.mem.span(raw_args[1]), sandbox_policy.subcommand);
}

fn runBuiltinRunner(raw_args: []const [*:0]const u8, raw_env: RawEnviron) noreturn {
    io_mod.setRawEnviron(raw_env);
    const alloc = processAllocator();
    var arena = std.heap.ArenaAllocator.init(alloc);
    const words = arena.allocator().alloc([]const u8, raw_args.len) catch exitFast(sandbox_policy.exit_did_not_run);
    for (raw_args, words) |raw, *word| word.* = std.mem.span(raw);
    var threaded = std.Io.Threaded.init(alloc, processIoOptions(argsFromRaw(raw_args), environBlockFromRaw(raw_env)));
    io_mod.setIo(threaded.io());
    const code = sandbox_policy.runBuiltin(arena.allocator(), words);
    threaded.deinit();
    arena.deinit();
    exitFast(code);
}

fn runNonBenchmark(raw_args: []const [*:0]const u8, raw_env: RawEnviron, cli_args: []const [:0]const u8) !void {
    io_mod.setRawEnviron(raw_env);

    const alloc = processAllocator();
    const auth_mode = credentials.parseAuthMode(rawEnvValue(raw_env, "FX_AUTH_MODE")) catch {
        try writeStderrFast("fx: FX_AUTH_MODE must be local or host-managed\n");
        exitFast(1);
    };
    const cfg = if (cli_args.len == 0)
        emptyEntryConfig(auth_mode)
    else if (needsFullEntryConfig(cli_args))
        fullEntryConfig(auth_mode)
    else
        localEntryConfig(auth_mode);

    var early_threaded: ?std.Io.Threaded = null;
    defer if (early_threaded) |*threaded| threaded.deinit();
    if (needsEarlyThreadedIo(cli_args)) {
        const env_block = environBlockFromRaw(raw_env);
        const process_args = argsFromRaw(raw_args);
        early_threaded = std.Io.Threaded.init(alloc, processIoOptions(process_args, env_block));
        if (early_threaded) |*threaded| io_mod.setIo(threaded.io());
    }

    app_entry_runtime.armCrashRecord(cfg, cli_args);
    const before = try app_entry_runtime.runBeforeInteractive(alloc, cli_args, cfg);
    switch (before) {
        .interactive => |launch| {
            const env_block = environBlockFromRaw(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(alloc, processIoOptions(process_args, env_block));
            io_mod.setIo(threaded.io());

            var owned_launch = launch;
            var app: App = undefined;
            const outcome = app_entry_runtime.runInteractive(App, &app, alloc, &owned_launch, auth_mode) catch exitFast(1);
            exitFast(switch (outcome) {
                .returned => 0,
                .exit => |code| code,
            });
        },
        .returned => {
            if (comptime !build_options.libfx) command_auth.shutdown();
            exitFast(0);
        },
        .exit => |code| {
            if (comptime !build_options.libfx) command_auth.shutdown();
            exitFast(code);
        },
    }
}

fn rawArgs(c_argc: c_int, c_argv: [*][*:0]c_char) []const [*:0]const u8 {
    const argc: usize = @intCast(c_argc);
    const argv: [*][*:0]const u8 = @ptrCast(c_argv);
    return argv[0..argc];
}

fn argsFromRaw(raw_args: []const [*:0]const u8) std.process.Args {
    return .{ .vector = raw_args };
}

fn isRushInternalModeRaw(raw_args: []const [*:0]const u8) bool {
    return raw_args.len >= 2 and
        std.mem.eql(u8, std.mem.sliceTo(raw_args[1], 0), shell_resolver.rush_internal_mode);
}

fn rushArgsFromRaw(
    raw_args: []const [*:0]const u8,
    out: *[64][*:0]const u8,
) []const [*:0]const u8 {
    var count: usize = 0;
    for (raw_args, 0..) |arg, index| {
        if (index == 1) continue;
        out[count] = arg;
        count += 1;
    }
    return out[0..count];
}

fn processIoOptions(process_args: std.process.Args, env_block: std.process.Environ.Block) std.Io.Threaded.InitOptions {
    return .{
        .argv0 = .init(process_args),
        .environ = .{ .block = env_block },
        .async_limit = .unlimited,
    };
}

fn environBlockFromRaw(raw_env: RawEnviron) std.process.Environ.Block {
    var count: usize = 0;
    while (raw_env[count] != null) : (count += 1) {}
    return .{ .slice = raw_env[0..count :null] };
}

fn shouldRunBenchmarkNoArgRaw(raw_args: []const [*:0]const u8, raw_env: RawEnviron) bool {
    return raw_args.len <= 1 and benchmarkEnvPresent(raw_env);
}

fn benchmarkEnvPresent(raw_env: RawEnviron) bool {
    if (comptime builtin.link_libc) {
        if (std.c.getenv("FX_BENCH") != null) return true;
    }
    return rawEnvHas(raw_env, "FX_BENCH");
}

fn rawEnvHas(raw_env: RawEnviron, comptime key: []const u8) bool {
    return rawEnvValue(raw_env, key) != null;
}

fn rawEnvValue(raw_env: RawEnviron, comptime key: []const u8) ?[]const u8 {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (raw_env[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn topLevelHelpColumns(raw_env: RawEnviron) usize {
    if (terminal_env.stdoutColumns()) |columns| return columns;
    if (rawEnvValue(raw_env, "COLUMNS")) |value| {
        if (parseColumnCount(value)) |columns| return columns;
    }
    if (comptime builtin.link_libc) {
        if (std.c.getenv("COLUMNS")) |value_z| {
            if (parseColumnCount(std.mem.sliceTo(value_z, 0))) |columns| return columns;
        }
    }
    return command_specs.top_level_help_default_width;
}

fn topLevelHelpStyle(raw_env: RawEnviron) command_specs.HelpStyle {
    const no_color = terminal_env.noColorValue(rawEnvValue(raw_env, "NO_COLOR"));
    const dumb_terminal = terminal_env.dumbTerminalValue(rawEnvValue(raw_env, "TERM"));
    return topLevelHelpStyleForValues(terminal_env.stdoutIsTerminal(), no_color, dumb_terminal);
}

fn topLevelHelpStyleForValues(is_terminal: bool, no_color: bool, dumb_terminal: bool) command_specs.HelpStyle {
    return if (is_terminal and !no_color and !dumb_terminal) .ansi else .plain;
}

fn parseColumnCount(value: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    const columns = std.fmt.parseUnsigned(usize, trimmed, 10) catch return null;
    return if (columns == 0) null else columns;
}

fn cliArgsFromRaw(raw_args: []const [*:0]const u8, stack_buf: [][:0]const u8) ![]const [:0]const u8 {
    @setRuntimeSafety(false);
    if (comptime hasPosixArgVector()) {
        if (raw_args.len <= 1) return &.{};
        const cli_len = raw_args.len - 1;
        if (cli_len <= stack_buf.len) {
            for (raw_args[1..], 0..) |arg, i| {
                stack_buf[i] = std.mem.sliceTo(arg, 0);
            }
            return stack_buf[0..cli_len];
        }
    }

    const args = try argsFromRaw(raw_args).toSlice(processAllocator());
    return if (args.len > 0) args[1..] else args[0..0];
}

fn isTopLevelHelp(args: []const [:0]const u8) bool {
    if (args.len == 0) return false;
    return command_specs.matchesTopLevel(builtin_commands.top_level_registry, args[0], .help);
}

fn processAllocator() Allocator {
    if (comptime builtin.link_libc) return std.heap.c_allocator;
    return std.heap.page_allocator;
}

fn writeStdoutFast(text: []const u8) !void {
    @setRuntimeSafety(false);
    if (comptime builtin.target.os.tag != .windows) {
        var remaining = text;
        while (remaining.len > 0) {
            const written = std.c.write(std.posix.STDOUT_FILENO, remaining.ptr, remaining.len);
            if (written <= 0) return error.WriteFailed;
            remaining = remaining[@intCast(written)..];
        }
        return;
    }
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

fn writeStderrFast(text: []const u8) !void {
    @setRuntimeSafety(false);
    if (comptime builtin.target.os.tag != .windows) {
        var remaining = text;
        while (remaining.len > 0) {
            const written = std.c.write(std.posix.STDERR_FILENO, remaining.ptr, remaining.len);
            if (written <= 0) return error.WriteFailed;
            remaining = remaining[@intCast(written)..];
        }
        return;
    }
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn exitFast(code: u8) noreturn {
    if (comptime builtin.link_libc and builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        std.c._exit(@intCast(code));
    }
    std.process.exit(code);
}

fn hasPosixArgVector() bool {
    return switch (builtin.target.os.tag) {
        .windows, .freestanding, .other => false,
        .wasi => builtin.link_libc,
        else => true,
    };
}

fn needsFullEntryConfig(args: []const [:0]const u8) bool {
    const command = cli_surface.commandAfterGlobalLaunchArgs(args) orelse return false;
    return std.mem.eql(u8, command, "ask") or
        std.mem.eql(u8, command, "acp") or
        std.mem.eql(u8, command, "pr") or
        std.mem.eql(u8, command, "issue");
}

fn needsEarlyThreadedIo(args: []const [:0]const u8) bool {
    if (needsFullEntryConfig(args)) return true;
    const effective_args = cli_surface.argsAfterGlobalLaunchArgs(args);
    if (effective_args.len == 0) return false;
    const command = effective_args[0];
    if (std.mem.eql(u8, command, "mcp")) {
        if (effective_args.len < 2) return false;
        return (effective_args.len >= 3 and std.mem.eql(u8, effective_args[1], "add")) or
            std.mem.eql(u8, effective_args[1], "auth") or
            std.mem.eql(u8, effective_args[1], "list") or
            std.mem.eql(u8, effective_args[1], "logout") or
            std.mem.eql(u8, effective_args[1], "show") or
            std.mem.eql(u8, effective_args[1], "login") or
            std.mem.eql(u8, effective_args[1], "remove") or
            std.mem.eql(u8, effective_args[1], "approve") or
            std.mem.eql(u8, effective_args[1], "reject");
    }
    if (std.mem.eql(u8, command, "hook") or std.mem.eql(u8, command, "hooks")) {
        return effective_args.len >= 2 and std.mem.eql(u8, effective_args[1], "test");
    }
    return std.mem.eql(u8, command, "slack") or
        std.mem.eql(u8, command, "login") or
        std.mem.eql(u8, command, "logout") or
        std.mem.eql(u8, command, "teams") or
        std.mem.eql(u8, command, "provider") or
        std.mem.eql(u8, command, "upgrade") or
        std.mem.eql(u8, command, "update") or
        std.mem.eql(u8, command, "status") or
        std.mem.eql(u8, command, "doctor") or
        std.mem.eql(u8, command, "models") or
        std.mem.eql(u8, command, "credits") or
        std.mem.eql(u8, command, "balance") or
        std.mem.eql(u8, command, "usage") or
        std.mem.eql(u8, command, "mod") or
        std.mem.eql(u8, command, "mods");
}

fn fullEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = builtin_gateway.default_model,
        .default_agent_step_limit = default_max_agent_steps,
        .models_path = builtin_gateway.models_path,
        .gateway_retry_count = builtin_gateway.retry_count,
        .gateway_chat_url = builtin_gateway.default_chat_url,
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = builtin_context.prompt_policy,
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &ignored_list_entries,
        .max_list_entries = max_list_entries,
        .max_read_file_bytes = max_read_file_bytes,
        .max_read_file_lines = max_read_file_lines,
        .max_read_file_line_len = max_read_file_line_len,
        .max_command_output_bytes = max_command_output_bytes,
        .max_tool_result_bytes = @import("core/tooling/tool_result_limits.zig").default_max_tool_result_bytes,
        .max_history_turns = max_history_turns,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
        .acp_runner = .{ .run_fn = runAcpServer },
    };
}

fn localEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = builtin_gateway.default_model,
        .default_agent_step_limit = default_max_agent_steps,
        .models_path = builtin_gateway.models_path,
        .gateway_retry_count = builtin_gateway.retry_count,
        .gateway_chat_url = builtin_gateway.default_chat_url,
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = .{ .system_prompt = "" },
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 0,
        .max_history_turns = 0,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
        .acp_runner = .{ .run_fn = runAcpServer },
    };
}

fn emptyEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = "",
        .default_agent_step_limit = 0,
        .models_path = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = .{ .system_prompt = "" },
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 0,
        .max_history_turns = 0,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
        .acp_runner = .{ .run_fn = runAcpServer },
    };
}

fn runAcpServer(_: ?*anyopaque, alloc: Allocator, cfg: acp_runner.Config) anyerror!void {
    var close_signals = closer.installAll(hooks_host.exitBySignal);
    defer close_signals.restore();
    defer closer.claimExit();
    const pool = try alloc.create(http_pool.HttpPool);
    pool.* = http_pool.HttpPool.init(alloc);
    defer if (pool.deinit() == .destroyed) alloc.destroy(pool);
    var pooled = cfg;
    pooled.provider_set.useGatewayHttpPool(pool);
    return acp_server.run(alloc, pooled);
}

fn handleSigWinchNative(_: std.posix.SIG) callconv(.c) void {
    resize_interlock.noteResizeSignal();
    shell_runtime.notifyResizeWakePipe();
}

fn handleSigWinchWeb() callconv(.c) void {
    resize_interlock.noteResizeSignal();
}

const handle_sigwinch: app_lifecycle.ResizeHandler = if (host_target.is_wasm)
    handleSigWinchWeb
else
    handleSigWinchNative;

fn runRushEmbed(
    allocator: std.mem.Allocator,
    args: []const [*:0]const u8,
    env_block: std.process.Environ.Block,
) !u8 {
    var env_count: usize = 0;
    for (env_block.slice) |entry| {
        if (entry != null) env_count += 1;
    }
    const env_list = try allocator.alloc([*:0]const u8, env_count);
    defer allocator.free(env_list);
    var filled: usize = 0;
    for (env_block.slice) |entry| {
        if (entry) |value| {
            env_list[filled] = value;
            filled += 1;
        }
    }
    var session = try rush_embed.Session.init(allocator, env_list);
    defer session.deinit();

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = std.mem.sliceTo(args[index], 0);
        if (std.mem.eql(u8, arg, "-c")) {
            if (index + 1 >= args.len) {
                std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), "omfx: -c requires an argument\n") catch {};
                return 2;
            }
            const script = std.mem.sliceTo(args[index + 1], 0);
            return session.evalScript(script);
        }
        if (!std.mem.eql(u8, arg, "--login") and !std.mem.eql(u8, arg, "-i")) {
            const message = try allocator.print(
                "omfx: unrecognized embed argument: {s}\n",
                .{arg},
            );
            defer allocator.free(message);
            std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), message) catch {};
            return 2;
        }
    }

    var read_buffer: [64 * 1024]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().reader(io_mod.getIo(), &read_buffer);
    while (true) {
        const line_opt = (stdin_reader.interface.takeDelimiter('\n') catch break) orelse break;
        _ = session.evalScript(line_opt);
    }
    return session.finish();
}

fn addTestChildAgent(app: *App, id: []const u8) !*app_agents_runtime.ChildAgent {
    const child = try app.alloc.create(app_agents_runtime.ChildAgent);
    errdefer app.alloc.destroy(child);
    child.* = .{ .id = try app.alloc.dupe(u8, id), .agent = .{ .app = @ptrCast(app), .role = .subagent } };
    errdefer app.alloc.free(child.id);
    App.AgentsAppRuntime.shareRestartPhase(app, &child.agent);
    try app.child_agents.append(app.alloc, child);
    return child;
}

const HiddenWorkVisits = struct {
    seen: std.ArrayList(*agents.Agent) = .empty,
    texts: std.ArrayList([]u8) = .empty,

    fn record(self: *HiddenWorkVisits, a: *App, agent: *agents.Agent) anyerror!void {
        try self.seen.append(a.alloc, agent);
        var events = agent.worker.takeEvents();
        defer {
            for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
            events.deinit(std.heap.c_allocator);
        }
        for (events.items) |event| switch (event) {
            .assistant_presentation => |presentation| {
                const text = try a.alloc.dupe(u8, presentation.text);
                errdefer a.alloc.free(text);
                try self.texts.append(a.alloc, text);
            },
            else => {},
        };
    }

    fn deinit(self: *HiddenWorkVisits, alloc: Allocator) void {
        for (self.texts.items) |text| alloc.free(text);
        self.texts.deinit(alloc);
        self.seen.deinit(alloc);
    }
};

const EndsFixture = struct {
    sink: std.Io.File,
    app: App,

    fn init(self: *EndsFixture) !void {
        self.sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        self.app = .{ .alloc = std.testing.allocator, .shell = .{ .stdout_file = self.sink } };
    }

    fn deinit(self: *EndsFixture) void {
        const alloc = std.testing.allocator;
        self.app.instances.agents_menu.deinit(alloc);
        App.AgentsAppRuntime.deinitChildren(&self.app);
        self.app.input_runtime.deinit(alloc);
        self.app.pacer.deinit(alloc);
        self.app.shell.deinit(alloc);
        self.sink.close(std.testing.io);
    }
};

const BusySubagentCrash = struct {
    app: *App,
    child: *app_agents_runtime.ChildAgent,
    host: *subagent_tool_host.Runtime,
    held: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    finished: std.Io.Event = .unset,
    saved: ?trace_report.SavedCrashReport = null,
    failure: ?anyerror = null,

    fn hold(self: *BusySubagentCrash) void {
        const io = io_mod.getIo();
        self.child.agent.worker.worker_mutex.lockUncancelable(io);
        defer self.child.agent.worker.worker_mutex.unlock(io);
        self.host.admission_mutex.lockUncancelable(io);
        defer self.host.admission_mutex.unlock(io);
        self.held.set(io);
        self.release.waitUncancelable(io);
    }

    fn save(self: *BusySubagentCrash) void {
        defer self.finished.set(io_mod.getIo());
        self.saved = self.app.writeCrashReport(error.Unexpected) catch |err| {
            self.failure = err;
            return;
        };
    }
};

const CrashSave = struct {
    const testing_event = @import("core/shared/testing_event.zig");

    app: *App,
    thread: std.Thread = undefined,
    finished: std.Io.Event = .unset,
    saved: ?trace_report.SavedCrashReport = null,
    failure: ?anyerror = null,

    fn start(self: *CrashSave) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *CrashSave) void {
        defer self.finished.set(io_mod.getIo());
        self.saved = self.app.writeCrashReport(error.Unexpected) catch |err| {
            self.failure = err;
            return;
        };
    }

    fn finishedInTime(self: *CrashSave) bool {
        return testing_event.setInTime(&self.finished);
    }

    fn report(self: *CrashSave, alloc: Allocator) ![]u8 {
        self.thread.join();
        if (self.failure) |err| return err;
        const saved = self.saved.?;
        defer alloc.free(saved.path);
        return readSavedCrashReport(alloc, saved.path);
    }
};

fn readSavedCrashReport(alloc: Allocator, path: []const u8) ![]u8 {
    const report_max_bytes: usize = 16 * 1024 * 1024;
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, report_max_bytes);
}

const ApprovalsFixture = struct {
    app: App,

    fn deinit(self: *ApprovalsFixture) void {
        App.AgentsAppRuntime.shutdownChildren(&self.app);
        app_permission_runtime.Runtime(App).deinitSessionGrants(&self.app, &self.app.main_agent);
        App.AgentsAppRuntime.deinitChildren(&self.app);
        self.app.pacer.deinit(self.app.alloc);
        self.app.shell.deinit(self.app.alloc);
    }
};

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .map = std.process.Environ.Map.init(alloc) };
        errdefer self.map.deinit();
        try self.map.put("HOME", home);
        try self.map.put("FX_SOUND", "0");
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn giveTestPreferences(alloc: Allocator, child: *app_agents_runtime.ChildAgent, model: []const u8) !void {
    child.agent.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, model),
        .effort = .auto,
        .fast_mode = false,
    };
}

const HookHeldOutcome = enum { allow, deny, abort };

const HookHeldFixture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    test_home: *TestHome,
    sink: std.Io.File,
    app: App,
    payer: *app_agents_runtime.ChildAgent,
    other: *app_agents_runtime.ChildAgent,
    main_model_before: []u8,

    fn init(self: *HookHeldFixture, alloc: Allocator, hooks_text: []const u8) !void {
        self.alloc = alloc;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.test_home = try TestHome.install(alloc, self.home);
        errdefer self.test_home.deinit();
        try self.test_home.map.put("PATH", "/usr/bin:/bin");
        try self.writeTrustedHooks(hooks_text);

        self.sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        errdefer self.sink.close(io_mod.getIo());
        self.app = App{ .alloc = alloc, .shell = .{ .stdout_file = self.sink } };
        errdefer self.deinitApp();
        const app = &self.app;
        app.rebindAfterInit(&app.main_agent);
        app.workspace_root = try alloc.dupe(u8, self.home);
        var hook_runtime = try hooks_host.Runtime.init(alloc, .{
            .enabled = true,
            .home = self.home,
            .workspace_root = self.home,
        });
        hook_runtime.native.base_env = &self.test_home.map;
        hook_runtime.refresh();
        app.user_hooks = hook_runtime;
        try addTestCatalogModel(app, "openai/gpt-5-mini");

        self.payer = try addTestChildAgent(app, "payer-id");
        self.payer.name = try alloc.dupe(u8, "payer");
        try giveTestPreferences(alloc, self.payer, "openai/gpt-5");
        self.other = try addTestChildAgent(app, "other-id");
        self.other.name = try alloc.dupe(u8, "other");
        self.main_model_before = try alloc.dupe(u8, provider_runtime.modelOf(app, &app.main_agent));
    }

    fn deinit(self: *HookHeldFixture) void {
        self.alloc.free(self.main_model_before);
        self.deinitApp();
        self.sink.close(io_mod.getIo());
        self.test_home.deinit();
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }

    fn deinitApp(self: *HookHeldFixture) void {
        const alloc = self.alloc;
        const app = &self.app;
        for (app.child_agents.items) |child| deinitTestAgentParts(alloc, &child.agent);
        deinitTestAgentParts(alloc, &app.main_agent);
        if (app.workspace_root.len != 0) {
            alloc.free(app.workspace_root);
            app.workspace_root = &.{};
        }
        app.hook_gate.deinit();
        if (app.user_hooks) |*rt| rt.deinit();
        app.instances.agents_menu.deinit(alloc);
        App.AgentsAppRuntime.deinitChildren(app);
        app.auth.deinit(alloc);
        app.provider_selection.deinit();
        app.model_cache.deinit();
        app.input_runtime.deinit(alloc);
        app.pacer.deinit(alloc);
        app.shell.deinit(alloc);
    }

    fn writeTrustedHooks(self: *HookHeldFixture, hooks_text: []const u8) !void {
        const alloc = self.alloc;
        try self.tmp.dir.createDirPath(io_mod.getIo(), ".fx");
        const hooks_path = try profile_paths.rootPath(alloc, self.home, &.{"hooks.json"});
        defer alloc.free(hooks_path);
        try io_mod.writeFileAtomic(alloc, hooks_path, hooks_text);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), hooks_path, std.Io.File.Permissions.fromMode(0o600), .{});
        var listed = try hooks_host.folder_trust.review(alloc, .{ .home = self.home, .workspace_root = self.home });
        defer listed.deinit();
        _ = try hooks_host.folder_trust.apply(alloc, self.home, &listed);
    }

    fn submitPickFor(self: *HookHeldFixture, agent: *agents.Agent) !void {
        const app = &self.app;
        try app.input_runtime.textReplacementState().replace(self.alloc, "keep my draft");
        try app.openModelPickerFor(agent);
        app.input_runtime.inputResetState().clearCurrent(self.alloc);
        try self.submitPick();
    }

    fn submitPick(self: *HookHeldFixture) !void {
        try @import("core/session/session_commands.zig").Commands(App).selectModelFromPicker(
            &self.app,
            &self.app.main_agent,
            "openai/gpt-5-mini",
            types.ReasoningEffort.literal("high"),
            false,
            false,
        );
    }

    fn answer(self: *HookHeldFixture, outcome: HookHeldOutcome) !void {
        if (outcome == .abort) _ = self.app.hook_gate.cancel();
        const job = self.app.hook_gate.gate.current orelse return error.HookGateNotStarted;
        try std.testing.expect(@import("core/shared/testing_listener.zig").waitFor(&job.done, 10_000));
        try app_commands.Handlers(App).collectHookGateFacts(&self.app);
    }

    fn closePayer(self: *HookHeldFixture) void {
        App.AgentsAppRuntime.dropHosted(&self.app, self.payer);
        self.payer = undefined;
    }

    fn payerModel(self: *const HookHeldFixture) []const u8 {
        return self.payer.agent.session_persistence.session_preferences.?.model;
    }
};

fn deinitTestAgentParts(alloc: Allocator, agent: *agents.Agent) void {
    agent.approval_prompt.deinit(alloc);
    agent.question_prompt.deinit(alloc);
    if (agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    agent.session_persistence.session_preferences = null;
}

fn addTestCatalogModel(app: *App, id_text: []const u8) !void {
    const cache_alloc = std.heap.c_allocator;
    const id = try cache_alloc.dupe(u8, id_text);
    errdefer cache_alloc.free(id);
    const model_type = try cache_alloc.dupe(u8, "language");
    errdefer cache_alloc.free(model_type);
    var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
    errdefer efforts.deinit(cache_alloc);
    try efforts.append(cache_alloc, types.ReasoningEffort.literal("low"));
    try efforts.append(cache_alloc, types.ReasoningEffort.literal("high"));
    try app.model_cache.catalog.append(cache_alloc, .{
        .id = id,
        .model_type = model_type,
        .has_reasoning = true,
        .reasoning_efforts = efforts,
    });
    app.model_cache.state = .ready;
}
