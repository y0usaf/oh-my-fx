const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const startup_state = @import("../config/startup_state.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const chatgpt_oauth = @import("../auth/chatgpt_oauth.zig");
const google_oauth = @import("../auth/google_oauth.zig");
const grok_oauth = @import("../auth/grok_oauth.zig");
const acp_runner = @import("acp_runner.zig");
const cli_ask = @import("cli_ask.zig");
const cli_replay = @import("cli_replay.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const cli_flags = @import("cli_flags.zig");
const completion = @import("completion.zig");
const agent_run_flags = @import("agent_run_flags.zig");
const flag_placement = @import("flag_placement.zig");
const cli_config = @import("cli_config.zig");
const settings_messages = @import("settings_messages.zig");
const settings_entries = @import("../config/settings_entries.zig");
const settings_keys = @import("../config/settings_keys.zig");
const settings_schema = @import("../config/settings_schema.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const collections = @import("../shared/collections.zig");
const config_runtime = @import("../config/config_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const model_provider = @import("../config/model_provider.zig");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const configured_provider = @import("../config/configured_provider.zig");
const profiles = @import("../profiles/profiles.zig");
const app_profile_runtime = @import("../app/app_profile_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const doctor_runtime = @import("doctor_runtime.zig");
const doctor_probes = @import("doctor_probes.zig");
const mcp_runtime = @import("../mcp_host/runtime.zig");
const self_exe = @import("../shared/self_exe.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const catalog_failure_text = @import("../gateway/catalog_failure_text.zig");
const model_catalog_metadata = @import("../gateway/model_catalog_metadata.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_memory = @import("../gateway/token_pass_memory.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const provider_set = @import("../gateway/provider_set.zig");
const execution_process_provider = @import("../execution/process_provider.zig");
const github_publish = @import("../github/github_publish.zig");
const github_workflows = @import("../github/github_workflows.zig");
const host = @import("../hosts/host.zig");
const login_flow = @import("../auth/login_flow.zig");
const pending_revocation = @import("../auth/pending_revocation.zig");
const oauth = @import("../auth/oauth.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const provider_picker_catalog = @import("../auth/provider_picker_catalog.zig");
const gemini_api_key = @import("../auth/gemini_api_key.zig");
const secret = @import("../auth/secret.zig");
const output_contracts = @import("../output/output_contracts.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const session_codec = @import("../session/session_codec.zig");
const session_store = @import("../session/session_store.zig");
const session_adapter = @import("../session/session_adapter.zig");
const child_env = @import("../child_env/child_env.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const types = @import("../shared/types.zig");
const update_target = @import("../upgrade/update_target.zig");
const context_contract = @import("../workspace/context_contract.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const mcp_host = @import("../mcp_host/host.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const mod_verbs = if (build_options.libfx) struct {} else @import("../mods/verbs.zig");
const text_utils = @import("../shared/text_utils.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const hook_verbs = @import("hook_verbs.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const usage = @import("../../usage/usage.zig");
const usage_host = @import("../app/usage_host.zig");

const slack_install = @import("../slack/install.zig");
const Allocator = std.mem.Allocator;
const CommandCatalog = command_specs.TopLevelRegistry;
const TopLevelKind = command_specs.TopLevelKind;

pub const Command = union(enum) {
    interactive,
    help,
    ask: []const [:0]const u8,
    acp: []const [:0]const u8,
    pr: []const [:0]const u8,
    issue: []const [:0]const u8,
    login: []const [:0]const u8,
    logout: []const [:0]const u8,
    status: []const [:0]const u8,
    permissions: []const [:0]const u8,
    mcp: []const [:0]const u8,
    hook: []const [:0]const u8,
    tool: []const [:0]const u8,
    mod: []const [:0]const u8,
    slack: []const [:0]const u8,
    models: []const [:0]const u8,
    provider: []const [:0]const u8,
    doctor: []const [:0]const u8,
    teams: []const [:0]const u8,
    session: []const [:0]const u8,
    sessions: []const [:0]const u8,
    resume_session: ResumeInvocation,
    credits: []const [:0]const u8,
    usage: []const [:0]const u8,
    upgrade: []const [:0]const u8,
    replay: []const [:0]const u8,
    workspace: []const [:0]const u8,
    config: []const [:0]const u8,
    completion: []const [:0]const u8,
    unknown: []const u8,
};

const ResumeInvocation = struct {
    args: []const [:0]const u8,
    top_level_alias: bool = false,
    legacy_command: bool = false,
};

const resume_id_alias_prefix = "--resume-";
pub const upgrade_relaunch_arg = "--upgrade-relaunch";

pub const UpgradeRelaunch = struct {
    previous_revision: ?[]u8 = null,

    pub fn deinit(self: *UpgradeRelaunch, alloc: Allocator) void {
        if (self.previous_revision) |revision| alloc.free(revision);
        self.* = undefined;
    }
};

const resume_short_flag = "-r";
const resume_inline_prefix = "--resume=";

pub const ResumeTarget = union(enum) {
    remembered,
    pick,
    last,
    id: []u8,
    folder: []u8,

    pub fn deinit(self: *ResumeTarget, alloc: Allocator) void {
        switch (self.*) {
            .remembered, .pick, .last => {},
            .id, .folder => |value| alloc.free(value),
        }
        self.* = undefined;
    }
};

pub const LaunchModifiers = struct {
    context_limit_overrides: []config_runtime.context_limits.Override = &.{},
    tool_placement_overrides: []config_runtime.tool_placement.Override = &.{},
    additional_directories: [][]u8 = &.{},
    saved_directories_suppressed: bool = false,
    provider_override: ?model_provider.ProviderId = null,
    model_override: ?[]u8 = null,
    effort_override: ?types.ReasoningEffort = null,
    fast_override: ?bool = null,
    ultrafast_override: ?bool = null,
    provider_order_override: ?[][]const u8 = null,
    provider_strict_override: ?bool = null,
    permission_override: ?types.PermissionMode = null,

    profile_name: ?[]u8 = null,
    instances: ?usize = null,

    pub fn deinit(self: *LaunchModifiers, alloc: Allocator) void {
        if (self.context_limit_overrides.len > 0) alloc.free(self.context_limit_overrides);
        if (self.tool_placement_overrides.len > 0) alloc.free(self.tool_placement_overrides);
        for (self.additional_directories) |path| alloc.free(path);
        if (self.additional_directories.len > 0) alloc.free(self.additional_directories);
        if (self.model_override) |model| alloc.free(model);
        if (self.provider_order_override) |order| freeProviderOrderOverride(alloc, order);
        if (self.profile_name) |name| alloc.free(name);
        self.* = .{};
    }

    pub fn hasWorkspaceModifiers(self: LaunchModifiers) bool {
        return self.additional_directories.len > 0 or self.saved_directories_suppressed;
    }

    pub fn hasModelOverrides(self: LaunchModifiers) bool {
        return self.provider_override != null or self.model_override != null or
            self.effort_override != null or self.fast_override != null or
            self.ultrafast_override != null or self.provider_order_override != null or
            self.provider_strict_override != null or self.permission_override != null;
    }

    pub fn hasOnlyUltrafastOverride(self: LaunchModifiers) bool {
        return self.ultrafast_override != null and self.provider_override == null and
            self.model_override == null and self.effort_override == null and
            self.fast_override != true and self.provider_order_override == null and
            self.provider_strict_override == null;
    }
};

fn freeProviderOrderOverride(alloc: Allocator, order: []const []const u8) void {
    for (order) |slug| alloc.free(@constCast(slug));
    if (order.len > 0) alloc.free(order);
}

fn parseProviderOrderFlag(alloc: Allocator, raw: []const u8, previous: ?[][]const u8) ![][]const u8 {
    const parsed: [][]const u8 = switch (config_runtime.parseProviderOrderList(alloc, raw)) {
        .ok => |maybe| maybe orelse return error.InvalidProviderOrderValue,
        .invalid => return error.InvalidProviderOrderValue,
    };
    if (previous) |old| freeProviderOrderOverride(alloc, old);
    return parsed;
}

pub const InteractiveLaunch = struct {
    requested_resume: ?ResumeTarget = null,
    upgrade_relaunch: ?UpgradeRelaunch = null,
    modifiers: LaunchModifiers = .{},
    resume_refusal: ?[]u8 = null,
    initial_prompt: ?[]u8 = null,

    pub fn deinit(self: *InteractiveLaunch, alloc: Allocator) void {
        if (self.resume_refusal) |reason| alloc.free(reason);
        if (self.requested_resume) |*target| target.deinit(alloc);
        if (self.upgrade_relaunch) |*relaunch| relaunch.deinit(alloc);
        self.modifiers.deinit(alloc);
        if (self.initial_prompt) |prompt| alloc.free(prompt);
        self.* = undefined;
    }
};

pub const RunResult = union(enum) {
    interactive: InteractiveLaunch,
    handled_success,
    handled_failure,
    handled_exit: u8,
};

const usage_failure: RunResult = .{ .handled_exit = output_contracts.usage_exit_code };

const version_usage = "usage: fx --version\n";

pub const Config = struct {
    version: []const u8 = "",
    revision: []const u8 = "",
    build_number: u32 = 0,
    build_channel: update_target.Channel = .stable,
    auth_mode: credentials.AuthMode = .local,
    command_catalog: CommandCatalog,
    default_model: []const u8,
    default_agent_step_limit: usize,
    models_path: []const u8,
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_provider: gateway_provider.Provider,
    provider_set: provider_set.Set,
    process_provider: execution_process_provider.Provider = execution_process_provider.unavailable_provider,
    url_opener: host.UrlOpener,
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
    context_registry: context_contract.Registry,
    mode_registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    inspect_mcp_profile_config: mcp_contract.InspectProfileConfigFn,
    inspect_mcp_local_config: mcp_health.InspectLocalConfigFn =
        mcp_health.inspectLocalConfigUnavailable,
    load_mcp_host: ?mcp_host.LoadFn = null,
    acp_runner: acp_runner.Runner,
};

const LocalSurfaceOptions = struct {
    format: output_contracts.OutputFormat = .text,
};

const LoginArgs = struct {
    provider: ?model_provider.ProviderId = null,
    api_key: bool = false,
};

const LoginFlag = enum { api_key };
const login_flag_ids = cli_flags.idTable(LoginFlag, builtin_commands.login_options);

fn parseLoginArgs(rest: []const [:0]const u8) error{ InvalidLoginProviderArgs, ApiKeyNeedsVercelOrGoogle }!LoginArgs {
    var parsed: LoginArgs = .{};
    var provider_arg: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.login_options, rest);
    while (parser.next() catch return error.InvalidLoginProviderArgs) |item| switch (item) {
        .positional => |arg| {
            if (provider_arg != null) return error.InvalidLoginProviderArgs;
            provider_arg = arg;
        },
        .option => |match| switch (login_flag_ids[match.index].?) {
            .api_key => parsed.api_key = true,
        },
    };
    if (provider_arg) |name| {
        parsed.provider = provider_catalog.parse(name) orelse return error.InvalidLoginProviderArgs;
    }
    const provider = parsed.provider orelse .gateway;
    if (parsed.api_key and provider != .gateway and provider != .google) return error.ApiKeyNeedsVercelOrGoogle;
    return parsed;
}

fn loginProvider(alloc: Allocator, deps: RunDeps, args: LoginArgs) !?model_provider.ProviderId {
    if (args.provider) |provider| return provider;
    if (args.api_key) return .gateway;
    return switch (try deps.pick_login_provider(deps.setup_ctx, alloc)) {
        .no_terminal => .gateway,
        .cancelled => null,
        .chosen => |provider| provider,
    };
}

fn pickLoginProviderDefault(_: ?*anyopaque, alloc: Allocator) !LoginProviderChoice {
    if (builtin.is_test) return .no_terminal;
    var slugs: [provider_picker_catalog.max_provider_options][]const u8 = undefined;
    const count = provider_picker_catalog.providerOptions(&slugs);
    const picked = login_flow.pickRow(alloc, "Select a provider to sign in to:\n", slugs[0..count], 0) catch |err| switch (err) {
        error.NotATerminal => return .no_terminal,
        else => return err,
    };
    const index = picked orelse return .cancelled;
    return .{ .chosen = provider_catalog.parse(slugs[index]).? };
}

const LogoutArgs = struct {
    provider: ?model_provider.ProviderId = null,
    disconnect: bool = false,
};

const LogoutFlag = enum { disconnect };
const logout_flag_ids = cli_flags.idTable(LogoutFlag, builtin_commands.google_logout_options);

fn parseLogoutArgs(rest: []const [:0]const u8) error{ InvalidLogoutArgs, DisconnectNeedsGoogle }!LogoutArgs {
    var parsed: LogoutArgs = .{};
    var provider_arg: ?[]const u8 = null;
    var parser: cli_flags.Parser = .init(builtin_commands.google_logout_options, rest);
    while (parser.next() catch return error.InvalidLogoutArgs) |item| switch (item) {
        .positional => |arg| {
            if (provider_arg != null) return error.InvalidLogoutArgs;
            provider_arg = arg;
        },
        .option => |match| switch (logout_flag_ids[match.index].?) {
            .disconnect => parsed.disconnect = true,
        },
    };
    if (provider_arg) |name| {
        parsed.provider = provider_catalog.parse(name) orelse return error.InvalidLogoutArgs;
    }
    const provider = parsed.provider orelse .gateway;
    if (parsed.disconnect and provider != .google) return error.DisconnectNeedsGoogle;
    return parsed;
}

fn selectCatalogModel(
    entries: []const model_catalog.ModelCatalogEntry,
    saved: ?[]const u8,
) ?[]const u8 {
    if (saved) |candidate| {
        for (entries) |entry| {
            if (std.mem.eql(u8, entry.id, candidate)) return entry.id;
        }
    }
    return if (entries.len > 0) entries[0].id else null;
}

const UpgradeOptions = struct {
    format: output_contracts.OutputFormat = .text,
    channel: ?update_target.Channel = null,
};

const SessionListOptions = struct {
    format: output_contracts.OutputFormat = .text,
    scope: session_store.SessionListScope = .current_workspace,
    limit: usize = session_store.session_list_default_limit,
    continuation: ?session_store.ResumableSessionContinuation = null,
    live: bool = false,
    paging_flag: ?[]const u8 = null,
};

const UsageOptions = struct {
    format: output_contracts.OutputFormat = .text,
    period: usage.Period = .month,
};

const WorkspaceOptions = struct {
    format: output_contracts.OutputFormat = .text,
    action: ?workspace_commands.Action = null,
};

const SessionDetailTarget = union(enum) {
    last,
    current,
    id: []u8,

    fn deinit(self: *SessionDetailTarget, alloc: Allocator) void {
        switch (self.*) {
            .last, .current => {},
            .id => |value| alloc.free(value),
        }
        self.* = undefined;
    }
};

const SessionDetailOptions = struct {
    format: output_contracts.OutputFormat = .text,
    target: ?SessionDetailTarget = null,
    tail: ?usize = null,

    fn deinit(self: *SessionDetailOptions, alloc: Allocator) void {
        if (self.target) |*target| target.deinit(alloc);
        self.* = undefined;
    }
};

const SessionRecoveryOptions = struct {
    format: output_contracts.OutputFormat = .text,
    session_id: []u8,

    fn deinit(self: *SessionRecoveryOptions, alloc: Allocator) void {
        alloc.free(self.session_id);
        self.* = undefined;
    }
};

const SessionForkTarget = union(enum) {
    last,
    id: []u8,

    fn deinit(self: *SessionForkTarget, alloc: Allocator) void {
        switch (self.*) {
            .last => {},
            .id => |value| alloc.free(value),
        }
        self.* = undefined;
    }
};

const SessionForkOptions = struct {
    format: output_contracts.OutputFormat = .text,
    target: SessionForkTarget,

    fn deinit(self: *SessionForkOptions, alloc: Allocator) void {
        self.target.deinit(alloc);
        self.* = undefined;
    }
};

const AcpOptions = struct {
    agent: agent_run_flags.Overrides = .{},
    log_file: ?[]const u8 = null,

    fn deinit(self: *AcpOptions, alloc: Allocator) void {
        self.agent.deinit(alloc);
    }
};

const WorkflowOptions = struct {
    agent: agent_run_flags.Overrides = .{},
    create: bool = false,
    context: []u8 = &.{},

    fn deinit(self: *WorkflowOptions, alloc: Allocator) void {
        self.agent.deinit(alloc);
        alloc.free(self.context);
    }
};

const BadAgentValue = struct { flag: []const u8, value: []const u8 };

fn applyAgentFlag(
    alloc: Allocator,
    agent: *agent_run_flags.Overrides,
    flag: agent_run_flags.Flag,
    docs: command_specs.PackedOptionList,
    match: cli_flags.Match,
    bad: *?BadAgentValue,
) !void {
    const value = match.value orelse "";
    agent.apply(alloc, flag, value) catch |err| switch (err) {
        error.InvalidAgentRunValue => {
            bad.* = .{ .flag = cli_flags.flagName(docs.flag(match.index)), .value = value };
            return err;
        },
        else => |other| return other,
    };
}

fn writeBadAgentValue(alloc: Allocator, deps: RunDeps, command: []const u8, bad: BadAgentValue) !void {
    const message = try alloc.print("fx {s}: invalid value for {s}: {f}\n", .{ command, bad.flag, text_utils.terminalSafe(bad.value) });
    defer alloc.free(message);
    try writeStderr(deps, message);
}

const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const LoadStartupStateFn = *const fn (Allocator, oauth_transport.Provider, host.SecretStore, []const u8, usize) anyerror!startup_state.StartupState;
const LoadStartupStateWithoutCredentialsFn = *const fn (Allocator, []const u8, usize) anyerror!startup_state.StartupState;
const LoadStartupStatusFn = *const fn (Allocator, host.SecretStore, []const u8, usize) anyerror!startup_state.StartupStatus;
const LoadHookSettingsFn = *const fn (Allocator, []const u8) anyerror!config_runtime.DetailedSettings;
const StatusHooksFn = *const fn (Allocator, bool, ?[]const u8, []const u8) output_contracts.HooksStatus;
const LoadStartupStateWithAuthModeFn = *const fn (Allocator, oauth_transport.Provider, host.SecretStore, []const u8, usize, credentials.AuthMode) anyerror!startup_state.StartupState;
const LoadCatalogStartupStateWithAuthModeFn = *const fn (Allocator, host.SecretStore, []const u8, usize, credentials.AuthMode, ?model_provider.ProviderId, ?[]const u8) anyerror!startup_state.StartupState;
const LoadStartupStatusWithAuthModeFn = *const fn (Allocator, host.SecretStore, []const u8, usize, credentials.AuthMode) anyerror!startup_state.StartupStatus;
const EnvironMapFn = *const fn (?*anyopaque) ?*const std.process.Environ.Map;
const ReadMaskedKeyFn = *const fn (?*anyopaque, Allocator, WriteFn, ?*anyopaque) anyerror![]u8;
const SetupTerminalAvailableFn = *const fn (?*anyopaque) error{TerminalHungUp}!bool;
const LoginProviderChoice = union(enum) {
    no_terminal,
    cancelled,
    chosen: model_provider.ProviderId,
};
const PickLoginProviderFn = *const fn (?*anyopaque, Allocator) anyerror!LoginProviderChoice;
const StoreGeminiInteractiveFn = *const fn (?*anyopaque) host.SecretStoreWriteError!bool;
const RunDeps = struct {
    stdout_ctx: ?*anyopaque = null,
    stderr_ctx: ?*anyopaque = null,
    setup_ctx: ?*anyopaque = null,
    write_stdout: WriteFn = writeRealStdout,
    write_stderr: WriteFn = writeRealStderr,
    load_startup_state: LoadStartupStateFn = startup_state.loadStartupState,
    load_startup_state_without_credentials: LoadStartupStateWithoutCredentialsFn = startup_state.loadStartupStateWithoutCredentials,
    load_startup_status: LoadStartupStatusFn = startup_state.loadStartupStatus,
    load_startup_state_with_auth_mode: LoadStartupStateWithAuthModeFn = startup_state.loadStartupStateWithAuthMode,
    load_catalog_startup_state_with_auth_mode: LoadCatalogStartupStateWithAuthModeFn = startup_state.loadCatalogStartupStateWithAuthMode,
    load_startup_status_with_auth_mode: LoadStartupStatusWithAuthModeFn = startup_state.loadStartupStatusWithAuthMode,
    load_hook_settings: LoadHookSettingsFn = config_runtime.loadMergedSettingsDetailed,
    status_hooks: StatusHooksFn = hook_verbs.statusHooks,
    summarize_hooks: doctor_runtime.HookSummaryFn = hook_verbs.loadSummary,
    environ_map: EnvironMapFn = environMapDefault,
    read_masked_key: ReadMaskedKeyFn = readMaskedKeyDefault,
    setup_terminal_available: SetupTerminalAvailableFn = setupTerminalAvailableDefault,
    pick_login_provider: PickLoginProviderFn = pickLoginProviderDefault,
    store_gemini_interactive: StoreGeminiInteractiveFn = storeGeminiInteractiveDefault,
    stdout_is_tty: ?bool = null,
};

fn stdoutIsTerminal(deps: RunDeps) bool {
    return deps.stdout_is_tty orelse (!builtin.is_test and terminal_env.stdoutIsTerminal());
}

const GlobalLaunchArgs = struct {
    remaining: []const [:0]const u8,
    modifiers: LaunchModifiers = .{},
    prompt: ?[]const u8 = null,

    fn deinit(self: *GlobalLaunchArgs, alloc: Allocator) void {
        self.modifiers.deinit(alloc);
        self.* = undefined;
    }

    fn takeModifiers(self: *GlobalLaunchArgs) LaunchModifiers {
        const result = self.modifiers;
        self.modifiers = .{};
        return result;
    }
};

const LaunchFlag = enum {
    context_limit,
    add_dir,
    no_additional_dirs,
    tool_placement,
    provider,
    provider_order,
    provider_strict,
    no_provider_strict,
    model,
    effort,
    fast,
    no_fast,
    ultrafast,
    no_ultrafast,
    permission_mode,
    ask,
    auto,
    full_access,
    yolo,
    profile,
    instances,
};

const launch_flag_ids = cli_flags.idTable(LaunchFlag, builtin_commands.launch_options);

fn parseGlobalLaunchArgs(alloc: Allocator, args: []const [:0]const u8) !GlobalLaunchArgs {
    return parseLaunchFlags(alloc, args, .before_command);
}

const LaunchFlagMode = enum {
    before_command,
    around_prompt,
};

fn parseLaunchFlags(alloc: Allocator, args: []const [:0]const u8, comptime mode: LaunchFlagMode) !GlobalLaunchArgs {
    var overrides: std.ArrayList(config_runtime.context_limits.Override) = .empty;
    errdefer overrides.deinit(alloc);
    var placements: std.ArrayList(config_runtime.tool_placement.Override) = .empty;
    errdefer placements.deinit(alloc);
    var directories: std.ArrayList([]u8) = .empty;
    errdefer {
        for (directories.items) |path| alloc.free(path);
        directories.deinit(alloc);
    }
    var modifiers: LaunchModifiers = .{};
    errdefer {
        if (modifiers.model_override) |model| alloc.free(model);
        if (modifiers.provider_order_override) |order| freeProviderOrderOverride(alloc, order);
        if (modifiers.profile_name) |name| alloc.free(name);
    }

    var prompt: ?[]const u8 = null;
    var parser: cli_flags.Parser = switch (mode) {
        .before_command => .initPrefix(builtin_commands.launch_options, args),
        .around_prompt => .init(builtin_commands.launch_options, args),
    };
    while (try parser.next()) |item| {
        const match = switch (item) {
            .option => |option| option,
            .positional => |positional| {
                if (prompt != null) return error.UnquotedPrompt;
                prompt = positional;
                continue;
            },
        };
        const value = match.value orelse "";
        switch (launch_flag_ids[match.index].?) {
            .context_limit => try overrides.append(alloc, try config_runtime.context_limits.parseOverride(value)),
            .tool_placement => try placements.append(alloc, try config_runtime.tool_placement.parseOverride(value)),
            .add_dir => {
                if (value.len == 0) return error.MissingAddDirectoryValue;
                try directories.append(alloc, try alloc.dupe(u8, value));
            },
            .no_additional_dirs => modifiers.saved_directories_suppressed = true,
            .provider => modifiers.provider_override = model_provider.parse(value) orelse
                return error.InvalidProviderValue,
            .model => {
                const model = std.mem.trim(u8, value, " \t\r\n");
                if (model.len == 0) return error.MissingModelValue;
                const owned_model = try alloc.dupe(u8, model);
                if (modifiers.model_override) |old| alloc.free(old);
                modifiers.model_override = owned_model;
            },
            .effort => modifiers.effort_override = types.ReasoningEffort.parse(value) orelse
                return error.InvalidEffortValue,
            .fast => {
                modifiers.fast_override = true;
                modifiers.ultrafast_override = false;
            },
            .no_fast => modifiers.fast_override = false,
            .ultrafast => {
                modifiers.ultrafast_override = true;
                modifiers.fast_override = false;
            },
            .no_ultrafast => modifiers.ultrafast_override = false,
            .provider_order => modifiers.provider_order_override = try parseProviderOrderFlag(alloc, value, modifiers.provider_order_override),
            .provider_strict => modifiers.provider_strict_override = true,
            .no_provider_strict => modifiers.provider_strict_override = false,
            .permission_mode => modifiers.permission_override = types.PermissionMode.parse(value) orelse
                return error.InvalidPermissionModeValue,
            .ask => modifiers.permission_override = .ask,
            .auto => modifiers.permission_override = .auto,
            .full_access, .yolo => modifiers.permission_override = .yolo,
            .profile => {
                if (value.len == 0) return error.MissingProfileValue;
                if (!profiles.validName(value)) return error.InvalidProfileName;
                const owned = try alloc.dupe(u8, value);
                if (modifiers.profile_name) |old| alloc.free(old);
                modifiers.profile_name = owned;
            },
            .instances => {
                const count = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidInstancesValue;
                if (count == 0) return error.InvalidInstancesValue;
                modifiers.instances = count;
            },
        }
    }

    const override_slice = try overrides.toOwnedSlice(alloc);
    errdefer if (override_slice.len > 0) alloc.free(override_slice);
    modifiers.context_limit_overrides = override_slice;
    const placement_slice = try placements.toOwnedSlice(alloc);
    errdefer if (placement_slice.len > 0) alloc.free(placement_slice);
    modifiers.tool_placement_overrides = placement_slice;
    modifiers.additional_directories = try directories.toOwnedSlice(alloc);
    return .{ .remaining = args[parser.index..], .modifiers = modifiers, .prompt = prompt };
}

pub fn commandAfterGlobalLaunchArgs(args: []const [:0]const u8) ?[]const u8 {
    const remaining = argsAfterGlobalLaunchArgs(args);
    return if (remaining.len > 0) remaining[0] else null;
}

fn launchFlagFailure(args: []const [:0]const u8) ?cli_flags.Failure {
    var parser: cli_flags.Parser = .initPrefix(builtin_commands.launch_options, args);
    while (parser.next() catch return parser.failure) |_| {}
    const rest = args[parser.index..];
    if (rest.len > 0 and isResumeWord(rest[0])) {
        return cli_flags.firstFailure(builtin_commands.launch_options, rest[resumeHeadLen(rest, true)..]);
    }
    return cli_flags.firstFailure(builtin_commands.launch_options, args);
}

const launch_suggestion_options = command_specs.packOptions(&(builtin_commands.launch_option_docs ++ [_]command_specs.OptionDoc{
    .{ .flag = "--help", .description = "" },
    .{ .flag = "--version", .description = "" },
    .{ .flag = "--continue", .description = "" },
    .{ .flag = "--resume", .description = "" },
}));

fn unknownLaunchFlagFailure(args: []const [:0]const u8) ?cli_flags.Failure {
    const remaining = argsAfterGlobalLaunchArgs(args);
    if (remaining.len == 0) return null;
    return cli_flags.firstFailure(launch_suggestion_options, remaining[0..1]) orelse
        .{ .unknown = .{ .flag = remaining[0], .suggestion = null } };
}

fn writeLaunchWordProblem(
    writer: *std.Io.Writer,
    command_catalog: CommandCatalog,
    args: []const [:0]const u8,
    err: anyerror,
) std.Io.Writer.Error!void {
    const remaining = argsAfterGlobalLaunchArgs(args);
    const word: []const u8 = if (remaining.len > 0) remaining[0] else "";
    switch (err) {
        error.PrintFlagUseAsk => {
            const flag = if (std.mem.findScalar(u8, word, '=')) |at| word[0..at] else word;
            try writer.print("fx: {s} isn't an fx flag; to run one request and exit, use fx ask ", .{flag});
            if (printFlagPrompt(remaining)) |prompt| {
                try writer.print("\"{f}\"\n", .{text_utils.terminalSafe(prompt)});
            } else {
                try writer.writeAll("\"<prompt>\"\n");
            }
        },
        error.UnknownCommandTypo => {
            try writer.print("fx: unknown command {f}", .{text_utils.terminalSafe(word)});
            if (launchWordSuggestion(command_catalog, word)) |suggestion| {
                try writer.print(" (did you mean {s}?)", .{suggestion});
            }
            try writer.writeAll("\n");
        },
        error.EmptyLaunchPrompt => try writer.writeAll("fx: the prompt is empty\n"),
        error.UnquotedPrompt => {
            try writer.writeAll("fx: put the prompt in quotes: fx \"");
            var parser: cli_flags.Parser = .init(builtin_commands.launch_options, args);
            var first = true;
            while (parser.next() catch null) |item| switch (item) {
                .option => {},
                .positional => |positional| {
                    if (!first) try writer.writeByte(' ');
                    try writer.writeAll(positional);
                    first = false;
                },
            };
            try writer.writeAll("\"\n");
        },
        else => {},
    }
}

fn printFlagPrompt(remaining: []const [:0]const u8) ?[]const u8 {
    if (remaining.len == 0) return null;
    if (std.mem.startsWith(u8, remaining[0], "--print=")) {
        const value = remaining[0]["--print=".len..];
        return if (value.len > 0) value else null;
    }
    if (remaining.len < 2 or remaining[1].len == 0 or remaining[1][0] == '-') return null;
    return remaining[1];
}

pub fn argsAfterGlobalLaunchArgs(args: []const [:0]const u8) []const [:0]const u8 {
    var parser: cli_flags.Parser = .initPrefix(builtin_commands.launch_options, args);
    while (parser.next() catch return &.{}) |_| {}
    return args[parser.index..];
}

pub fn isInteractiveInvocation(command_catalog: CommandCatalog, args: []const [:0]const u8) bool {
    const effective_args = argsAfterGlobalLaunchArgs(args);
    if (effective_args.len == 0) return true;
    if (topLevelHelpRequest(command_catalog, effective_args) != null) return false;
    return switch (parse(command_catalog, effective_args)) {
        .interactive, .resume_session => true,
        else => false,
    };
}

pub fn parse(command_catalog: CommandCatalog, args: []const [:0]const u8) Command {
    @setRuntimeSafety(false);
    if (args.len == 0) return .interactive;

    const command = args[0];
    if (command.len == 0) return .{ .unknown = command };
    switch (command[0]) {
        '-', 'h' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .help)) return .help;
            if (command_specs.matchesTopLevel(command_catalog, command, .hook)) return .{ .hook = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .@"resume") or
                std.mem.startsWith(u8, command, resume_inline_prefix) or
                std.mem.startsWith(u8, command, resume_id_alias_prefix))
            {
                return .{ .resume_session = .{
                    .args = args,
                    .top_level_alias = true,
                } };
            }
        },
        'a' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .ask)) return .{ .ask = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .acp)) return .{ .acp = args[1..] };
        },
        'b' => if (command_specs.matchesTopLevel(command_catalog, command, .credits)) return .{ .credits = args[1..] },
        'c' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .credits)) return .{ .credits = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .config)) return .{ .config = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .completion)) return .{ .completion = args[1..] };
        },
        'd' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .doctor)) return .{ .doctor = args[1..] };
        },
        'i' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .issue)) return .{ .issue = args[1..] };
        },
        'l' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .login)) return .{ .login = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .logout)) return .{ .logout = args[1..] };
        },
        'm' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .mcp)) return .{ .mcp = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .mod)) return .{ .mod = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .models)) return .{ .models = args[1..] };
        },
        'p' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .pr)) return .{ .pr = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .permissions)) return .{ .permissions = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .provider)) return .{ .provider = args[1..] };
        },
        'r' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .@"resume")) return .{ .resume_session = .{ .args = args[1..], .legacy_command = true } };
            if (command_specs.matchesTopLevel(command_catalog, command, .replay)) return .{ .replay = args[1..] };
        },
        's' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .status)) return .{ .status = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .sessions)) return .{ .sessions = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .session)) {
                if (args.len > 1 and std.mem.eql(u8, args[1], "resume")) {
                    return .{ .resume_session = .{ .args = args[2..] } };
                }
                return .{ .session = args[1..] };
            }
            if (command_specs.matchesTopLevel(command_catalog, command, .slack)) return .{ .slack = args[1..] };
        },
        't' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .teams)) return .{ .teams = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .tool)) return .{ .tool = args[1..] };
        },
        'u' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .usage)) return .{ .usage = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .upgrade)) return .{ .upgrade = args[1..] };
        },
        'w' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .workspace)) return .{ .workspace = args[1..] };
        },
        else => {},
    }
    return .{ .unknown = command };
}

pub const NonInteractiveLaunch = struct {
    global_args: GlobalLaunchArgs,
    effective_args: []const [:0]const u8,
    command: Command,

    pub fn deinit(self: *NonInteractiveLaunch, alloc: Allocator) void {
        self.global_args.deinit(alloc);
        self.* = undefined;
    }
};

pub const InteractiveLaunchParseResult = union(enum) {
    interactive: InteractiveLaunch,
    noninteractive: NonInteractiveLaunch,
};

pub fn parseInteractiveLaunch(
    alloc: Allocator,
    args: []const [:0]const u8,
    command_catalog: CommandCatalog,
) !InteractiveLaunchParseResult {
    var global_args = try parseGlobalLaunchArgs(alloc, args);
    errdefer global_args.deinit(alloc);
    const effective_args = global_args.remaining;

    if (effective_args.len == 0) {
        return .{ .interactive = .{ .modifiers = global_args.takeModifiers() } };
    }

    const command = parse(command_catalog, effective_args);
    if (topLevelHelpRequest(command_catalog, effective_args) != null) {
        return .{ .noninteractive = .{
            .global_args = global_args,
            .effective_args = effective_args,
            .command = command,
        } };
    }
    switch (command) {
        .interactive => return .{ .interactive = .{
            .modifiers = global_args.takeModifiers(),
        } },
        .resume_session => |invocation| {
            const resume_args = invocation.args;
            const has_upgrade_relaunch = !invocation.top_level_alias and
                resume_args.len >= 2 and
                std.mem.eql(u8, resume_args[1], upgrade_relaunch_arg);
            if (has_upgrade_relaunch and resume_args.len > 3) return error.InvalidResumeArgs;
            if (invocation.legacy_command and !has_upgrade_relaunch) return error.RemovedResumeCommand;
            var upgrade_relaunch: ?UpgradeRelaunch = null;
            errdefer if (upgrade_relaunch) |*relaunch| relaunch.deinit(alloc);
            if (has_upgrade_relaunch) {
                const previous_revision = if (resume_args.len == 3) revision: {
                    if (!update_target.isValidRevision(resume_args[2])) return error.InvalidResumeArgs;
                    break :revision try alloc.dupe(u8, resume_args[2]);
                } else null;
                upgrade_relaunch = .{ .previous_revision = previous_revision };
            }
            const resume_line = if (has_upgrade_relaunch) resume_args[0..1] else resume_args;
            const head_len = if (has_upgrade_relaunch) resume_line.len else resumeHeadLen(resume_line, invocation.top_level_alias);
            var prompt: ?[]const u8 = null;
            if (resume_line.len > head_len) {
                const before = args[0 .. args.len - effective_args.len];
                const after = resume_line[head_len..];
                const line = try alloc.alloc([:0]const u8, before.len + after.len);
                defer alloc.free(line);
                @memcpy(line[0..before.len], before);
                @memcpy(line[before.len..], after);
                var launch = parseLaunchFlags(alloc, line, .around_prompt) catch |err| {
                    if (err == error.UnquotedPrompt) return error.InvalidResumeArgs;
                    if (err == error.InvalidFlag) {
                        if (parseResumeArgs(alloc, resume_line, invocation.top_level_alias)) |parsed_target| {
                            var unused = parsed_target;
                            unused.deinit(alloc);
                        } else |resume_err| if (removedSpellingHint(resume_err) != null) return resume_err;
                    }
                    return err;
                };
                if (launch.prompt != null and !invocation.top_level_alias) {
                    launch.deinit(alloc);
                    return error.InvalidResumeArgs;
                }
                prompt = launch.prompt;
                launch.remaining = &.{};
                global_args.deinit(alloc);
                global_args = launch;
            }
            if (prompt) |text| {
                if (std.mem.trim(u8, text, " \t\r\n").len == 0) return error.EmptyLaunchPrompt;
            }
            var target = try parseResumeArgs(
                alloc,
                resume_line[0..head_len],
                invocation.top_level_alias,
            );
            errdefer target.deinit(alloc);
            const initial_prompt: ?[]u8 = if (prompt) |text| try alloc.dupe(u8, text) else null;
            const relaunch = upgrade_relaunch;
            upgrade_relaunch = null;
            return .{ .interactive = .{
                .requested_resume = target,
                .upgrade_relaunch = relaunch,
                .modifiers = global_args.takeModifiers(),
                .initial_prompt = initial_prompt,
            } };
        },
        .unknown => |word| switch (classifyLaunchWord(command_catalog, word)) {
            .command_line => {},
            .print_flag => return error.PrintFlagUseAsk,
            .unknown_flag => return error.UnknownLaunchFlag,
            .command_typo => return error.UnknownCommandTypo,
            .removed_setup => return error.RemovedSetupCommand,
            .prompt => {
                var with_prompt = try parseLaunchFlags(alloc, args, .around_prompt);
                errdefer with_prompt.deinit(alloc);
                var initial_prompt: ?[]u8 = null;
                if (with_prompt.prompt) |prompt| {
                    if (std.mem.trim(u8, prompt, " \t\r\n").len == 0) return error.EmptyLaunchPrompt;
                    initial_prompt = try alloc.dupe(u8, prompt);
                }
                global_args.deinit(alloc);
                return .{ .interactive = .{
                    .modifiers = with_prompt.takeModifiers(),
                    .initial_prompt = initial_prompt,
                } };
            },
        },
        else => {},
    }
    return .{ .noninteractive = .{
        .global_args = global_args,
        .effective_args = effective_args,
        .command = command,
    } };
}

fn resumeHeadLen(line: []const [:0]const u8, has_resume_word: bool) usize {
    var len: usize = 0;
    if (has_resume_word) {
        if (line.len == 0) return 0;
        const word = line[0];
        len = 1;
        if (!std.mem.eql(u8, word, "--resume") and !std.mem.eql(u8, word, resume_short_flag)) return len;
    }
    if (line.len > len and !std.mem.startsWith(u8, line[len], "--")) len += 1;
    return len;
}

fn isResumeWord(word: []const u8) bool {
    return std.mem.eql(u8, word, "-c") or std.mem.eql(u8, word, "--continue") or
        std.mem.eql(u8, word, "--resume") or std.mem.eql(u8, word, resume_short_flag) or
        std.mem.startsWith(u8, word, resume_inline_prefix);
}

const LaunchWord = enum {
    command_line,
    print_flag,
    unknown_flag,
    command_typo,
    removed_setup,
    prompt,
};

const removed_setup_word = "setup";

fn classifyLaunchWord(command_catalog: CommandCatalog, word: []const u8) LaunchWord {
    if (std.mem.eql(u8, word, "--")) return .prompt;
    if (std.mem.eql(u8, word, removed_setup_word)) return .removed_setup;
    if (word.len > 0 and word[0] == '-') {
        if (isVersionFlag(word)) return .command_line;
        if (isPrintFlag(word)) return .print_flag;
        return .unknown_flag;
    }
    if (launchWordSuggestion(command_catalog, word) != null) return .command_typo;
    return .prompt;
}

fn isPrintFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--print") or
        std.mem.startsWith(u8, arg, "--print=");
}

fn launchWordSuggestion(command_catalog: CommandCatalog, word: []const u8) ?[]const u8 {
    const bare_flags = [_]struct { word: []const u8, flag: []const u8 }{
        .{ .word = "version", .flag = "--version" },
        .{ .word = "continue", .flag = "--continue" },
    };
    for (bare_flags) |entry| {
        if (std.mem.eql(u8, word, entry.word)) return entry.flag;
    }
    var nearest: cli_flags.Nearest = .{ .word = word, .max_edits = if (word.len <= 4) 1 else 2 };
    for (command_catalog.specs) |spec| {
        if (command_catalog.skipsKind(spec.kind)) continue;
        if (spec.kind == .@"resume") continue;
        const token = spec.token.slice(command_catalog.blob);
        if (token.len > 0 and token[0] != '-') nearest.offer(token);
        var aliases: command_specs.PackedWordIter = .{ .bytes = spec.aliases.slice(command_catalog.blob) };
        while (aliases.next()) |name| {
            if (name.len == 0 or name[0] == '-') continue;
            nearest.offer(name);
        }
    }
    return nearest.best;
}

fn topLevelHelpRequest(command_catalog: CommandCatalog, args: []const [:0]const u8) ?TopLevelKind {
    if (args.len < 2) return null;
    const kind = command_specs.topLevelKindFromToken(command_catalog, args[0]) orelse return null;
    if (kind == .help) return null;
    if (kind == .@"resume" and std.mem.eql(u8, args[0], "resume")) return null;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return kind;
    }
    return null;
}

pub fn runIfRequested(alloc: Allocator, args: []const [:0]const u8, cfg: Config) !RunResult {
    var output: OwnOutput = .{};
    return runIfRequestedWithDeps(alloc, args, cfg, .{ .stdout_ctx = &output, .stderr_ctx = &output }) catch |err| {
        return output.commandError(err);
    };
}

const OwnOutput = struct {
    failed: std.atomic.Value(bool) = .init(false),
    reader_gone: std.atomic.Value(bool) = .init(false),

    fn noteFailure(ctx: ?*anyopaque, err: anyerror) void {
        const self: *OwnOutput = @ptrCast(@alignCast(ctx orelse return));
        if (err == error.BrokenPipe) {
            self.reader_gone.store(true, .release);
        } else {
            self.failed.store(true, .release);
        }
    }

    fn commandError(self: *const OwnOutput, err: anyerror) anyerror {
        if (err != error.WriteFailed and err != error.BrokenPipe) return err;
        if (self.reader_gone.load(.acquire)) {
            debug_trace.logf("core", "command output reader went away err={t}", .{err});
            return error.OutputReaderGone;
        }
        if (err != error.WriteFailed or !self.failed.load(.acquire)) return err;
        debug_trace.logf("core", "command output write failed err={t}", .{err});
        return error.OutputWriteFailed;
    }
};

const ProviderActivationCaller = enum {
    provider_command,
    provider_login,
};

const CliTeamValidationContext = struct {
    alloc: Allocator,
    cfg: *const Config,
    gateway_ready: bool = false,
    unanswered: ?struct { status: u16, slug: []u8 } = null,
    hangup_watch: *StdoutHangupWatch,

    fn deinit(self: *CliTeamValidationContext) void {
        if (self.unanswered) |value| self.alloc.free(value.slug);
        self.unanswered = null;
    }
};

fn gatewayReadyForTeams(alloc: Allocator, cfg: Config) bool {
    const workspace_root = io_mod.realpathAlloc(alloc, ".") catch return false;
    defer alloc.free(workspace_root);
    var settings = config_runtime.loadMergedSettings(alloc, workspace_root) catch return false;
    defer settings.deinit(alloc);
    const provider: model_provider.ProviderId = settings.provider orelse .gateway;
    if (!provider.eql(.gateway)) return false;
    return if (config_runtime.selectProviderModel(cfg.default_model, &settings, .gateway, null)) |_| true else |_| false;
}

fn validateCliTeamCredential(
    raw: ?*anyopaque,
    candidate: credentials.Credential,
) std.mem.Allocator.Error!login_flow.TeamValidationResult {
    const context: *CliTeamValidationContext = @ptrCast(@alignCast(raw.?));
    const access = credentials.catalogAccessAt(candidate, io_mod.milliTimestamp());
    if (access.authorizationCredential() == null) return .rejected;
    const provider = context.cfg.provider_set.gateway.model_catalog orelse return .rejected;
    const fetched = try provider.fetch(context.alloc, .{
        .access = access,
        .endpoint = context.cfg.models_path,
        .cancel_flag = &context.hangup_watch.cancel,
        .view = .picker,
    });
    return switch (fetched) {
        .failure => |failure| failed: {
            debug_trace.logf("auth", "team catalog failed category={t} http_status={d}", .{ failure.category, if (failure.http_status) |code| @backingInt(code) else 0 });
            if (context.hangup_watch.hung_up.load(.seq_cst)) break :failed .rejected;
            break :failed switch (team_readiness.afterAnswer(team_readiness.max_tries_per_team - 1, auth_runtime.answerOfCatalogFailure(failure))) {
                .settled => |state| switch (state) {
                    .busy => |busy| result: {
                        const slug = try context.alloc.dupe(u8, candidate.team_slug orelse candidate.team_id orelse "");
                        if (context.unanswered) |old| context.alloc.free(old.slug);
                        context.unanswered = .{ .status = busy.http_status, .slug = slug };
                        break :result if (context.gateway_ready) .accepted else .unanswered;
                    },
                    .usable, .unchecked, .refused, .needs_team_sign_in => .rejected,
                },
                .retry_after_ms => .rejected,
            };
        },
        .catalog => |catalog_value| result: {
            var catalog = catalog_value;
            defer model_catalog.freeModelCatalog(context.alloc, &catalog);
            break :result if (catalog.items.len > 0) .accepted else .rejected;
        },
    };
}

fn writeProviderActivationError(
    alloc: Allocator,
    deps: RunDeps,
    caller: ProviderActivationCaller,
    detail: []const u8,
) !void {
    const message = try alloc.print(
        "{s}: {s}\n",
        .{ if (caller == .provider_login) "fx login" else "fx provider", detail },
    );
    defer alloc.free(message);
    try writeStderr(deps, message);
}

fn writeHostManagedAuthResult(deps: RunDeps) !void {
    try writeStdout(deps, credentials.host_managed_auth_message);
    try writeStdout(deps, "\n");
}

const team_credits_poll_ms: u64 = 10;

const TokenPassLoginNotice = struct {
    active: bool = false,
    line: ?[]u8 = null,

    fn deinit(self: *TokenPassLoginNotice, alloc: Allocator) void {
        if (self.line) |line| alloc.free(line);
        self.* = .{};
    }
};

const ProviderSwitchLoginNotice = struct {
    line: ?[]u8 = null,

    fn deinit(self: *ProviderSwitchLoginNotice, alloc: Allocator) void {
        if (self.line) |line| alloc.free(line);
        self.* = .{};
    }

    fn write(self: ProviderSwitchLoginNotice, deps: RunDeps) !void {
        const line = self.line orelse return;
        try writeStdout(deps, line);
        try writeStdout(deps, "\n");
    }
};

fn formatLoginProviderSwitchNotice(
    alloc: Allocator,
    previous_provider: model_provider.ProviderId,
    target: model_provider.ProviderId,
    selected_model: []const u8,
) !?[]u8 {
    if (previous_provider.eql(target)) return null;
    const display_name = switch (target) {
        .gateway, .codex, .grok, .google => provider_catalog.find(target).name,
        .configured => target.label(),
    };
    return try alloc.print(
        "New chats now use {f} with {f}. To go back, run fx provider {f}.",
        .{ text_utils.terminalSafe(display_name), text_utils.terminalSafe(selected_model), text_utils.terminalSafe(previous_provider.label()) },
    );
}

const CliTeamCreditsTask = struct {
    alloc: Allocator,
    provider: gateway_provider.CreditsProvider,
    credential: ?[]const u8,
    credential_source: credentials.Source,
    tenant: ?[]const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    snapshot: output_contracts.CreditsSnapshot = .{},

    fn run(self: *CliTeamCreditsTask) void {
        self.snapshot = self.provider.fetch(self.alloc, .{
            .credential = self.credential,
            .credential_source = self.credential_source,
            .tenant = self.tenant,
            .cancel_flag = &self.cancel,
        });
        self.done.store(true, .release);
    }
};

fn waitForTeamCredits(task: *CliTeamCreditsTask, hung_up: *const std.atomic.Value(bool), wait_ms: i64) void {
    const deadline = io_mod.awakeMilliTimestamp() + wait_ms;
    while (!task.done.load(.acquire)) {
        if (hung_up.load(.seq_cst) or io_mod.awakeMilliTimestamp() >= deadline) {
            task.cancel.store(true, .seq_cst);
            return;
        }
        io_mod.sleep(team_credits_poll_ms * std.time.ns_per_ms);
    }
}

fn catalogHasTokenPassMarks(entries: []const model_catalog.ModelCatalogEntry) bool {
    for (entries) |entry| {
        if (entry.token_pass) return true;
    }
    return false;
}

fn saveCliTokenPassAnswer(
    alloc: Allocator,
    credential: credentials.Credential,
    answer: token_pass.Answer,
) void {
    const home = io_mod.homeDir() orelse return;
    const named = token_pass_check.name(
        alloc,
        credential.source,
        credential.token,
        credential.accountId(),
        credential.gatewayTeam(),
    ) orelse return;
    const id = named.saved_as orelse return;
    token_pass_memory.save(alloc, home, &id, answer) catch |err| {
        debug_trace.logf("token_pass", "saved answer not written err={s}", .{@errorName(err)});
    };
}

fn activateProviderSelection(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    target: model_provider.ProviderId,
    caller: ProviderActivationCaller,
    exact_source: ?credentials.Source,
    out_token_pass: ?*TokenPassLoginNotice,
    out_switch_notice: ?*ProviderSwitchLoginNotice,
) !bool {
    return activateProviderSelectionFallible(alloc, cfg, deps, target, caller, exact_source, out_token_pass, out_switch_notice) catch |err| {
        switch (err) {
            error.CredentialStorageUnavailable,
            error.CredentialTemporarilyUnavailable,
            error.CredentialRefreshPersistenceUncertain,
            error.CredentialAuthorityChanged,
            error.GoogleSignInRequired,
            error.GoogleSessionDamaged,
            => {},
            else => return err,
        }
        const detail = try auth_runtime.preparationFailureText(alloc, target, err);
        defer alloc.free(detail);
        try writeProviderActivationError(alloc, deps, caller, detail);
        return false;
    };
}

fn configureCommandTrace(alloc: Allocator) void {
    const workspace_root = io_mod.realpathAlloc(alloc, ".") catch return;
    defer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);
}

fn runProviderLogin(alloc: Allocator, cfg: Config, provider: model_provider.ProviderId) !void {
    switch (provider) {
        .gateway => try login_flow.runLogin(alloc, cfg.gateway_provider.oauth_transport, cfg.url_opener),
        .codex => try chatgpt_oauth.runLogin(alloc, cfg.gateway_provider.oauth_transport, cfg.url_opener),
        .grok => try grok_oauth.runLogin(alloc, cfg.gateway_provider.oauth_transport, cfg.url_opener),
        .google => return error.GoogleLoginUsesDedicatedRunner,
        .configured => return error.ConfiguredProviderUsesEnvironmentAuth,
    }
}

fn writeProviderLoginFailure(alloc: Allocator, deps: RunDeps, provider: model_provider.ProviderId, caller: ProviderActivationCaller, err: anyerror) !void {
    debug_trace.logf("auth", "provider sign-in failed provider={t} err={s}", .{ provider, @errorName(err) });
    const failure = auth_runtime.classifyCredentialFailure(provider_catalog.find(provider).login_source, err);
    if (failure.reason == .invalid_storage or failure.reason == .persistence_uncertain) {
        const detail = try auth_runtime.preparationFailureText(alloc, provider, err);
        defer alloc.free(detail);
        try writeProviderActivationError(alloc, deps, caller, detail);
        return;
    }
    try writeProviderActivationError(alloc, deps, caller, switch (err) {
        error.ClientIdMissing => "missing FX_OAUTH_CLIENT_ID; configure the fx Vercel App client id first",
        error.AccessDenied, error.ChatGptAuthorizationFailed, error.GrokAuthorizationFailed => "authorization denied",
        error.ExpiredToken, error.LoginTimedOut, error.ChatGptLoginTimedOut, error.GrokLoginTimedOut => "authorization expired; run fx login again",
        error.TeamRequestFailed => "Vercel teams could not be loaded; the current credential is unchanged",
        else => "failed to sign in",
    });
}

const StdoutHangupWatch = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    hung_up: std.atomic.Value(bool) = .init(false),
    done: std.Io.Event = .unset,
    task: ?std.Io.Future(void) = null,

    const check_interval_ms = 50;

    fn start(self: *StdoutHangupWatch) void {
        if (comptime builtin.single_threaded) return;
        self.task = io_mod.getIo().concurrent(watchStdout, .{self}) catch |err| {
            debug_trace.logf("core", "stdout hang-up watch not started err={s}", .{@errorName(err)});
            return;
        };
    }

    fn signInTransport(self: *StdoutHangupWatch, inner: oauth_transport.Provider) oauth_transport.Cancellable {
        return .{ .inner = inner, .cancel_flag = &self.cancel, .cancel_until_sent = true };
    }

    fn stop(self: *StdoutHangupWatch) void {
        if (self.task) |*task| {
            self.done.set(io_mod.getIo());
            task.await(io_mod.getIo());
            self.task = null;
        }
    }

    fn watchStdout(self: *StdoutHangupWatch) void {
        const io = io_mod.getIo();
        while (true) {
            login_flow.failIfTerminalHungUp(null, std.posix.STDOUT_FILENO) catch {
                self.hung_up.store(true, .seq_cst);
                self.cancel.store(true, .seq_cst);
                return;
            };
            self.done.waitTimeout(io, .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(check_interval_ms),
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return,
            };
            return;
        }
    }
};

fn prepareCredentialUnlessHungUp(
    alloc: Allocator,
    cfg: Config,
    sign_in_transport: *oauth_transport.Cancellable,
    hangup_watch: *const StdoutHangupWatch,
    target: model_provider.ProviderId,
    preferred_source: ?credentials.Source,
) !?credentials.Credential {
    var prepared = auth_runtime.prepareCredential(alloc, sign_in_transport.provider(), cfg.secret_store, target, preferred_source) catch |err| {
        if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
        return err;
    };
    if (hangup_watch.hung_up.load(.seq_cst)) {
        if (prepared) |*credential| credential.deinit(alloc);
        return error.TerminalHungUp;
    }
    return prepared;
}

fn activateProviderSelectionFallible(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
    target: model_provider.ProviderId,
    caller: ProviderActivationCaller,
    exact_source: ?credentials.Source,
    out_token_pass: ?*TokenPassLoginNotice,
    out_switch_notice: ?*ProviderSwitchLoginNotice,
) !bool {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    var settings = config_runtime.loadMergedSettings(alloc, workspace_root) catch |err| {
        const message = try config_runtime.configuredProviderMessage(alloc, err);
        defer if (message) |text| alloc.free(text);
        try writeProviderActivationError(alloc, deps, caller, message orelse "could not load settings");
        debug_trace.logf("config", "provider selection settings load failed err={s}", .{@errorName(err)});
        return false;
    };
    defer settings.deinit(alloc);

    if (target == .configured) {
        const bound = target.bind(settings.providers orelse .{}) catch |err| switch (err) {
            error.UnknownConfiguredProvider => {
                const detail = try config_runtime.unknownProviderMessage(alloc, target.label());
                defer alloc.free(detail);
                try writeProviderActivationError(alloc, deps, caller, detail);
                return error.UnknownConfiguredProvider;
            },
            error.ConfiguredProviderChanged, error.ConfiguredProviderRemoved => return err,
        };
        const definition = if (settings.providers) |*registry| registry.get(bound.label()) else null;
        const selected_model = settings.models.get(bound) orelse
            (if (definition) |found| configured_provider.firstDeclaredModel(found) else null) orelse
            return error.ConfiguredModelNotSelected;
        var attempt = config_runtime.attemptUserPreferences(alloc, .{
            .provider = bound,
            .model_preference = .{ .provider = bound, .model = selected_model },
        });
        defer attempt.deinit(alloc);
        switch (attempt) {
            .failure => {
                try writeProviderActivationError(alloc, deps, caller, "failed to save provider selection");
                return false;
            },
            .outcome => {},
        }
        const message = try alloc.print("Provider set to {s}.\n", .{bound.label()});
        defer alloc.free(message);
        if (caller == .provider_command) try writeStdout(deps, message);
        return true;
    }
    var hangup_watch: StdoutHangupWatch = .{};
    hangup_watch.start();
    defer hangup_watch.stop();
    var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
    const preferred_source = exact_source orelse settings.credential_source;
    var prepared_credential = if (cfg.auth_mode == .host_managed)
        null
    else
        try prepareCredentialUnlessHungUp(alloc, cfg, &sign_in_transport, &hangup_watch, target, preferred_source);
    defer if (prepared_credential) |*credential| credential.deinit(alloc);

    const previous_provider: model_provider.ProviderId = settings.provider orelse .gateway;
    const already_selected = previous_provider.eql(target);
    const has_persisted_model = if (config_runtime.selectProviderModel(cfg.default_model, &settings, target, null)) |_| true else |_| false;
    if (caller == .provider_command and already_selected and has_persisted_model and
        (cfg.auth_mode == .host_managed or prepared_credential != null))
    {
        try writeStdout(deps, switch (target) {
            .gateway => "Gateway is already selected.\n",
            .codex => "Codex is already selected.\n",
            .grok => "Grok is already selected.\n",
            .google => "Google is already selected.\n",
            .configured => "Configured provider is already selected.\n",
        });
        return true;
    }

    var performed_login: ?model_provider.ProviderId = null;
    if (cfg.auth_mode == .local and prepared_credential == null and provider_catalog.find(target).subscription and caller == .provider_command) {
        try failIfLoginTerminalHungUp();
        retryKeptSignOuts(alloc, cfg, deps, target);
        runProviderLogin(alloc, cfg, target) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            try writeProviderLoginFailure(alloc, deps, target, caller, err);
            return false;
        };
        performed_login = target;
        prepared_credential = try prepareCredentialUnlessHungUp(alloc, cfg, &sign_in_transport, &hangup_watch, target, preferred_source);
    }

    const credential = if (cfg.auth_mode == .host_managed)
        null
    else if (prepared_credential) |*value|
        value
    else {
        try writeProviderActivationError(
            alloc,
            deps,
            caller,
            switch (target) {
                .codex => "Codex credential is unavailable",
                .grok => "Grok credential is unavailable",
                .google => "configure a Google credential first: run fx login google to use your Google AI Ultra plan, or, for a Gemini API key, run fx login google --api-key or set GEMINI_API_KEY",
                .gateway => "configure a Gateway credential first",
                .configured => "configure the connection's auth in ~/.fx/settings.json first",
            },
        );
        return false;
    };
    const catalog_provider = cfg.provider_set.select(target).model_catalog orelse {
        try writeProviderActivationError(alloc, deps, caller, switch (target) {
            .codex => "Codex model catalog is unavailable",
            .grok => "Grok model catalog is unavailable",
            .google => "Google model catalog is unavailable",
            .gateway => "Gateway model catalog is unavailable",
            .configured => "Configured model catalog is unavailable",
        });
        return false;
    };
    var credits_task: CliTeamCreditsTask = undefined;
    var credits_future: ?std.Io.Future(void) = null;
    if (comptime !builtin.single_threaded) {
        if (out_token_pass != null and target == .gateway and credential != null) {
            if (cfg.provider_set.select(.gateway).credits) |credits_provider| {
                credits_task = .{
                    .alloc = alloc,
                    .provider = credits_provider,
                    .credential = credential.?.token,
                    .credential_source = credential.?.source,
                    .tenant = credential.?.gatewayTeam(),
                };
                credits_future = io_mod.getIo().concurrent(CliTeamCreditsTask.run, .{&credits_task}) catch null;
            }
        }
    }
    defer if (credits_future) |*future| {
        credits_task.cancel.store(true, .seq_cst);
        future.await(io_mod.getIo());
        credits_task.snapshot.deinit(alloc);
    };

    const fetch_result = model_catalog.fetchWithPublicFallback(catalog_provider, alloc, .{
        .access = if (cfg.auth_mode == .host_managed)
            .host_managed
        else
            credentials.catalogAccessAt(
                credential.?.*,
                io_mod.milliTimestamp(),
            ).withExplicitAuthority(),
        .endpoint = cfg.models_path,
        .cancel_flag = &hangup_watch.cancel,
        .view = .picker,
    });
    var loaded = switch (fetch_result) {
        .loaded => |loaded| blk: {
            if (loaded.provenance.access.level != .authenticated or
                loaded.provenance.anonymous_fallback_used)
            {
                var rejected = loaded.catalog;
                model_catalog.freeModelCatalog(alloc, &rejected);
                try writeProviderActivationError(
                    alloc,
                    deps,
                    caller,
                    "target credential did not produce an authenticated model catalog",
                );
                return false;
            }
            break :blk loaded;
        },
        .failed => |failure| {
            const http_status: u16 = if (failure.failure.http_status) |code| @backingInt(code) else 0;
            debug_trace.logf("catalog", "provider selection catalog failed provider={s} category={s} http_status={d}", .{ @tagName(target), @tagName(failure.failure.category), http_status });
            if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
            const detail = if (failure.failure.category == .transport)
                try alloc.print(
                    "couldn't connect to {s} to load the target model catalog; check your network connection or firewall",
                    .{model_catalog.serviceName(target)},
                )
            else
                try catalog_failure_text.reason(alloc, target, failure.failure, .{
                    .surface = .cli,
                    .source = if (cfg.auth_mode == .host_managed) .host_managed else credential.?.source,
                });
            defer alloc.free(detail);
            try writeProviderActivationError(alloc, deps, caller, detail);
            return false;
        },
    };
    defer model_catalog.freeModelCatalog(alloc, &loaded.catalog);
    const saved_model = settings.models.get(target);
    const selected_model = selectCatalogModel(loaded.catalog.items, saved_model) orelse {
        try writeProviderActivationError(alloc, deps, caller, "target model catalog is empty");
        return false;
    };
    var attempt = config_runtime.attemptUserPreferences(alloc, .{
        .provider = target,
        .model_preference = .{ .provider = target, .model = selected_model },
        .credential_source = if (exact_source == .google_subscription) null else exact_source,
        .clear_credential_source = exact_source == .google_subscription and
            (settings.credential_source == .gemini_api_key or settings.credential_source == .google_subscription),
    });
    defer attempt.deinit(alloc);
    switch (attempt) {
        .failure => |failure| {
            debug_trace.logf("config", "provider selection persistence failed err={s}", .{@errorName(failure.err)});
            try writeProviderActivationError(alloc, deps, caller, "failed to save provider selection");
            return false;
        },
        .outcome => {},
    }
    if (out_switch_notice) |dest| {
        dest.line = try formatLoginProviderSwitchNotice(alloc, previous_provider, target, selected_model);
    }
    if (out_token_pass) |dest| {
        if (target == .gateway and credential != null) {
            var credits_snapshot: ?output_contracts.CreditsSnapshot = null;
            defer if (credits_snapshot) |*snapshot| snapshot.deinit(alloc);
            if (credits_future) |*future| {
                waitForTeamCredits(&credits_task, &hangup_watch.hung_up, auth_runtime.default_team_credits_wait_ms);
                const finished_in_time = credits_task.done.load(.acquire);
                future.await(io_mod.getIo());
                credits_future = null;
                if (finished_in_time) {
                    credits_snapshot = credits_task.snapshot;
                } else {
                    credits_task.snapshot.deinit(alloc);
                }
            }
            if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
            const catalog_has_marks = catalogHasTokenPassMarks(loaded.catalog.items);
            const credits_answer = if (credits_snapshot) |snapshot| token_pass_check.answerOf(snapshot) else null;
            const remaining = if (credits_snapshot) |snapshot|
                if (snapshot.token_pass) |credit| credit.remaining else null
            else
                null;
            if (credits_answer orelse (if (catalog_has_marks) token_pass.Answer.has_pass else null)) |answer| {
                saveCliTokenPassAnswer(alloc, credential.?.*, answer);
            }
            const notice = token_pass.resolveTeamNotice(credits_answer, remaining, catalog_has_marks);
            dest.* = .{
                .active = notice == .active,
                .line = try token_pass.formatTeamNotice(alloc, notice, .plain),
            };
        }
    }
    if (performed_login) |provider| retryKeptSignOuts(alloc, cfg, deps, provider);
    if (performed_login) |provider| switch (provider) {
        .codex => try writeStdout(deps, "Signed in with Codex.\n"),
        .grok => try writeStdout(deps, "Signed in with Grok.\n"),
        .gateway, .google, .configured => {},
    };
    if (caller == .provider_command) {
        try writeStdout(deps, switch (target) {
            .gateway => "Provider set to Gateway.\n",
            .codex => "Provider set to Codex.\n",
            .grok => "Provider set to Grok.\n",
            .google => "Provider set to Google.\n",
            .configured => "Provider set to configured connection.\n",
        });
    }
    return true;
}

fn runIfRequestedWithDeps(alloc: Allocator, args: []const [:0]const u8, cfg: Config, deps: RunDeps) !RunResult {
    var parsed_launch = parseInteractiveLaunch(alloc, args, cfg.command_catalog) catch |err| {
        if (err == error.InvalidResumeArgs) {
            try writeTopLevelUsage(cfg.command_catalog, deps, .@"resume");
            return usage_failure;
        }
        if (removedSpellingHint(err)) |hint| {
            try writeStderr(deps, hint);
            return usage_failure;
        }
        var writer: std.Io.Writer.Allocating = .init(alloc);
        defer writer.deinit();
        switch (err) {
            error.PrintFlagUseAsk, error.UnknownCommandTypo, error.EmptyLaunchPrompt, error.UnquotedPrompt => {
                try writeLaunchWordProblem(&writer.writer, cfg.command_catalog, args, err);
                try writeStderr(deps, writer.written());
                return usage_failure;
            },
            else => {},
        }
        if (err == error.InvalidFlag or err == error.UnknownLaunchFlag) {
            try writer.writer.writeAll("fx: ");
            const failure = if (err == error.InvalidFlag) launchFlagFailure(args) else unknownLaunchFlagFailure(args);
            if (failure) |found| try found.write(&writer.writer);
            try writer.writer.writeAll("\n");
        } else if (globalLaunchErrorMessage(err)) |message| {
            try writer.writer.print("fx: {s}\n", .{message});
        } else {
            try writer.writer.print("fx: invalid global launch option: {s}\n", .{@errorName(err)});
        }
        try writer.writer.writeAll(builtin_commands.launch_usage);
        try writeStderr(deps, writer.written());
        return usage_failure;
    };
    switch (parsed_launch) {
        .interactive => |*launch| {
            if (launch.requested_resume) |*target| {
                if (try resolveResumeFolder(alloc, target)) |folder| {
                    var message: std.Io.Writer.Allocating = .init(alloc);
                    defer message.deinit();
                    try message.writer.print("fx: {f} is not a session folder in this profile\n", .{text_utils.terminalSafe(folder)});
                    try writeStderr(deps, message.written());
                    launch.deinit(alloc);
                    return usage_failure;
                }
            }
            if (launch.modifiers.profile_name) |name| {
                if (try app_profile_runtime.launchFailure(alloc, name)) |message| {
                    defer alloc.free(message);
                    try writeStderr(deps, message);
                    var rejected = launch.*;
                    rejected.deinit(alloc);
                    return .handled_failure;
                }
            }
            try writeMcpProfileWarningIfPresent(alloc, cfg, deps);
            return .{ .interactive = launch.* };
        },
        .noninteractive => |value| {
            var noninteractive = value;
            defer noninteractive.deinit(alloc);
            return runNonInteractiveWithDeps(alloc, &noninteractive, cfg, deps);
        },
    }
}

fn runNonInteractiveWithDeps(
    alloc: Allocator,
    parsed_launch: *NonInteractiveLaunch,
    cfg: Config,
    deps: RunDeps,
) !RunResult {
    const global_args = &parsed_launch.global_args;
    const effective_args = parsed_launch.effective_args;
    const parsed_command = parsed_launch.command;

    if (global_args.modifiers.hasWorkspaceModifiers() and
        !commandSupportsWorkspaceModifiers(parsed_command))
    {
        try writeWorkspaceModifierUsage(deps);
        return usage_failure;
    }

    const acp_ultrafast_override = switch (parsed_command) {
        .acp => global_args.modifiers.hasOnlyUltrafastOverride(),
        else => false,
    };
    if (global_args.modifiers.profile_name != null) {
        try writeStderr(deps, "fx: --profile applies to interactive sessions\n");
        return usage_failure;
    }
    if (global_args.modifiers.hasModelOverrides() and !acp_ultrafast_override) {
        try writeModelModifierUsage(alloc, deps, parsed_command, global_args.modifiers);
        return usage_failure;
    }
    if (global_args.modifiers.instances != null) {
        try writeStderr(deps, "fx: --instances applies to interactive sessions\n");
        return usage_failure;
    }

    if (isVersionFlag(effective_args[0])) {
        if (effective_args.len != 1) {
            try writeStderr(deps, version_usage);
            return usage_failure;
        }
        var line_buf: [update_target.max_version_label_bytes + 1]u8 = undefined;
        const build: update_target.CurrentBuild = .{
            .channel = cfg.build_channel,
            .version = cfg.version,
            .revision = cfg.revision,
        };
        const label = try build.writeVersionLabel(line_buf[0..update_target.max_version_label_bytes]);
        line_buf[label.len] = '\n';
        try writeStdout(deps, line_buf[0 .. label.len + 1]);
        return .handled_success;
    }

    if (topLevelHelpRequest(cfg.command_catalog, effective_args)) |kind| if (kind != .mcp) {
        const text = try command_specs.renderTopLevelCommandHelp(alloc, cfg.command_catalog, kind);
        defer alloc.free(text);
        try writeStdout(deps, text);
        return .handled_success;
    };

    switch (parsed_command) {
        .interactive, .resume_session => unreachable,
        .help => {
            try writeTopLevelHelp(alloc, cfg.command_catalog, deps, cfg.version, .stdout);
            return .handled_success;
        },
        .ask => |rest| {
            try writeMcpProfileWarningIfPresent(alloc, cfg, deps);
            const exit_code = try cli_ask.run(alloc, rest, workflowConfigWithLaunchModifiers(cfg, global_args.modifiers), cfg.context_registry, cfg.tool_set);
            return if (exit_code == 0) .handled_success else .{ .handled_exit = exit_code };
        },
        .acp => |rest| {
            var bad: ?BadAgentValue = null;
            var acp_opts = parseAcpArgs(alloc, rest, &bad) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    if (bad) |value| {
                        try writeBadAgentValue(alloc, deps, "acp", value);
                    } else {
                        try writeFlagFailure(alloc, deps, .acp, rest);
                    }
                    try writeStderr(deps, "usage: fx " ++ builtin_commands.acp_usage ++ "\n");
                    return usage_failure;
                },
            };
            defer acp_opts.deinit(alloc);
            if (acp_opts.log_file == null) configureCommandTrace(alloc);
            try cfg.acp_runner.run(alloc, .{
                .auth_mode = cfg.auth_mode,
                .default_model = cfg.default_model,
                .default_agent_step_limit = cfg.default_agent_step_limit,
                .gateway_retry_count = cfg.gateway_retry_count,
                .gateway_chat_url = cfg.gateway_provider.chat_url.resolve(cfg.gateway_chat_url),
                .gateway_models_path = cfg.models_path,
                .gateway_provider = cfg.gateway_provider,
                .provider_set = cfg.provider_set,
                .process_provider = cfg.process_provider,
                .secret_store = cfg.secret_store,
                .prompt_policy = cfg.prompt_policy,
                .ignored_list_entries = cfg.ignored_list_entries,
                .max_list_entries = cfg.max_list_entries,
                .max_read_file_bytes = cfg.max_read_file_bytes,
                .max_read_file_lines = cfg.max_read_file_lines,
                .max_read_file_line_len = cfg.max_read_file_line_len,
                .max_command_output_bytes = cfg.max_command_output_bytes,
                .max_tool_result_bytes = cfg.max_tool_result_bytes,
                .max_history_turns = cfg.max_history_turns,
                .context_registry = cfg.context_registry,
                .mode_registry = cfg.mode_registry,
                .context_limit_overrides = global_args.modifiers.context_limit_overrides,
                .tool_placement_overrides = global_args.modifiers.tool_placement_overrides,
                .additional_directories = global_args.modifiers.additional_directories,
                .saved_directories_suppressed = global_args.modifiers.saved_directories_suppressed,
                .model_override = acp_opts.agent.model,
                .effort_override = if (acp_opts.agent.effort) |*effort| effort.label() else null,
                .fast_override = acp_opts.agent.fast,
                .ultrafast_override = acp_opts.agent.ultrafast orelse global_args.modifiers.ultrafast_override,
                .provider_override = acp_opts.agent.provider,
                .permission_override = acp_opts.agent.permission,
                .log_file = acp_opts.log_file,
            });
            return .handled_success;
        },
        .pr => |rest| return runGithubWorkflow(alloc, rest, cfg, global_args.modifiers, deps, .pull_request),
        .issue => |rest| return runGithubWorkflow(alloc, rest, cfg, global_args.modifiers, deps, .issue),
        .login => |rest| {
            const login_args = parseLoginArgs(rest) catch |err| {
                switch (err) {
                    error.ApiKeyNeedsVercelOrGoogle => try writeStderr(deps, "fx login: --api-key works only with vercel or google\n"),
                    error.InvalidLoginProviderArgs => {
                        try writeFlagFailure(alloc, deps, .login, rest);
                        try writeStderr(deps, "usage: fx " ++ builtin_commands.login_usage ++ "\n");
                    },
                }
                return usage_failure;
            };
            if (cfg.auth_mode == .host_managed) {
                try writeHostManagedAuthResult(deps);
                return .handled_success;
            }
            const login_provider = try loginProvider(alloc, deps, login_args) orelse {
                try writeStderr(deps, "fx login: no provider selected\n");
                return .handled_failure;
            };
            if (login_args.api_key) {
                const saved = if (login_provider == .google)
                    try runGeminiPasteSetup(alloc, deps, "fx login google")
                else
                    try runPasteSetup(alloc, cfg.secret_store, deps, "fx login");
                return if (saved) .handled_success else .handled_failure;
            }
            try failIfLoginTerminalHungUp();
            configureCommandTrace(alloc);
            retryKeptSignOuts(alloc, cfg, deps, login_provider);
            if (login_provider == .google) {
                return runGooglePlanLogin(alloc, cfg, deps);
            }
            runProviderLogin(alloc, cfg, login_provider) catch |err| {
                if (isTerminalOrOutputGone(err)) return err;
                try writeProviderLoginFailure(alloc, deps, login_provider, .provider_login, err);
                return .handled_failure;
            };
            var token_pass_notice: TokenPassLoginNotice = .{};
            defer token_pass_notice.deinit(alloc);
            var switch_notice: ProviderSwitchLoginNotice = .{};
            defer switch_notice.deinit(alloc);
            if (!try activateProviderSelection(
                alloc,
                cfg,
                deps,
                login_provider,
                .provider_login,
                if (login_provider == .gateway) .fx_login else null,
                if (login_provider == .gateway) &token_pass_notice else null,
                &switch_notice,
            )) return .handled_failure;
            retryKeptSignOuts(alloc, cfg, deps, login_provider);
            switch (login_provider) {
                .gateway => {
                    try writeStdout(deps, "Signed in to Vercel.\n");
                    if (!token_pass_notice.active) {
                        try writeStdout(deps, "AI Gateway access may still require billing or API setup for the selected account.\n");
                    }
                    if (token_pass_notice.line) |line| {
                        try writeStdout(deps, line);
                        try writeStdout(deps, "\n");
                    }
                },
                .codex => try writeStdout(deps, "Signed in with Codex.\n"),
                .grok => try writeStdout(deps, "Signed in with Grok.\n"),
                .google => unreachable,
                .configured => try writeStdout(deps, "Custom connections configure auth in ~/.fx/settings.json.\n"),
            }
            try switch_notice.write(deps);
            return .handled_success;
        },
        .logout => |rest| {
            const logout_args = parseLogoutArgs(rest) catch |err| {
                switch (err) {
                    error.DisconnectNeedsGoogle => try writeStderr(deps, "fx logout: --disconnect works only with google\n"),
                    error.InvalidLogoutArgs => {
                        try writeFlagFailure(alloc, deps, .logout, rest);
                        try writeStderr(deps, "usage: fx " ++ builtin_commands.logout_usage ++ "\n");
                    },
                }
                return usage_failure;
            };
            if (cfg.auth_mode == .host_managed) {
                try writeHostManagedAuthResult(deps);
                return .handled_success;
            }
            configureCommandTrace(alloc);
            const login_provider = logout_args.provider orelse .gateway;
            if (login_provider == .codex) {
                const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.codex };
                const outcome = chatgpt_oauth.logout(alloc, cfg.gateway_provider.oauth_transport, wait_line.notice()) catch {
                    try writeStderr(deps, "fx logout: failed to durably remove saved Codex login\n");
                    return .handled_failure;
                };
                if (outcome.revocation_failed) {
                    try writeStderr(deps, if (outcome.retry_kept)
                        "fx logout: local Codex session removed, but remote revocation could not be confirmed; " ++ pending_revocation.retry_later ++ "\n"
                    else
                        "fx logout: local Codex session removed, but remote revocation could not be confirmed\n");
                } else {
                    retryKeptSignOuts(alloc, cfg, deps, .codex);
                }
                return switch (outcome.deletion) {
                    .deleted => result: {
                        try writeStdout(deps, "Signed out of Codex.\n");
                        break :result .handled_success;
                    },
                    .missing => result: {
                        try writeStdout(deps, "No Codex login session found.\n");
                        break :result .handled_success;
                    },
                    .deleted_not_durable => result: {
                        try writeStderr(deps, "fx logout: failed to durably remove saved Codex login\n");
                        break :result .handled_failure;
                    },
                };
            }
            if (login_provider == .grok) {
                const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.grok };
                const outcome = grok_oauth.logout(alloc, cfg.gateway_provider.oauth_transport, wait_line.notice()) catch {
                    try writeStderr(deps, "fx logout: failed to durably remove saved Grok login\n");
                    return .handled_failure;
                };
                if (outcome.revocation_failed) {
                    try writeStderr(deps, if (outcome.retry_kept)
                        "fx logout: local Grok session removed, but remote revocation could not be confirmed; " ++ pending_revocation.retry_later ++ "\n"
                    else
                        "fx logout: local Grok session removed, but remote revocation could not be confirmed\n");
                } else {
                    retryKeptSignOuts(alloc, cfg, deps, .grok);
                }
                return switch (outcome.deletion) {
                    .deleted => result: {
                        try writeStdout(deps, "Signed out of Grok.\n");
                        break :result .handled_success;
                    },
                    .missing => result: {
                        try writeStdout(deps, "No Grok login session found.\n");
                        break :result .handled_success;
                    },
                    .deleted_not_durable => result: {
                        try writeStderr(deps, "fx logout: failed to durably remove saved Grok login\n");
                        break :result .handled_failure;
                    },
                };
            }
            if (login_provider == .google) return runGoogleLogout(alloc, cfg, deps, logout_args.disconnect);
            const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.fx_login };
            const result = login_flow.logout(alloc, cfg.gateway_provider.oauth_transport, wait_line.notice()) catch |err| switch (err) {
                error.SessionDeleteFailed => {
                    try writeStderr(deps, "fx logout: failed to durably remove saved fx login\n");
                    return .handled_failure;
                },
            };
            if (!result.local_durability_failed) {
                var preference = config_runtime.attemptUserPreferences(
                    alloc,
                    .{ .clear_credential_source = true },
                );
                defer preference.deinit(alloc);
                switch (preference) {
                    .outcome => {},
                    .failure => |failure| {
                        debug_trace.logf(
                            "auth",
                            "logout credential preference clear failed err={t}",
                            .{failure.err},
                        );
                        try writeStderr(deps, "fx logout: signed out, but failed to clear the saved fx login selection\n");
                        return .handled_failure;
                    },
                }
            }
            if (result.local_durability_failed) {
                try writeStderr(deps, "fx logout: failed to durably remove saved fx login\n");
            } else {
                try writeStdout(
                    deps,
                    if (result.session_deleted) "Signed out of fx.\n" else "No fx login session found.\n",
                );
            }
            if (result.remote_revocation_failed) {
                try writeStderr(deps, if (result.retry_kept) login_flow.remote_revocation_retry_warning else login_flow.remote_revocation_warning);
                try writeStderr(deps, "\n");
            } else {
                retryKeptSignOuts(alloc, cfg, deps, .gateway);
            }
            return if (result.local_durability_failed) .handled_failure else .handled_success;
        },
        .teams => |rest| {
            if (rest.len != 0) {
                try writeStderr(deps, "usage: fx teams\n");
                return usage_failure;
            }
            if (cfg.auth_mode == .host_managed) {
                try writeHostManagedAuthResult(deps);
                return .handled_success;
            }
            configureCommandTrace(alloc);
            var hangup_watch: StdoutHangupWatch = .{};
            var validation_context = CliTeamValidationContext{
                .alloc = alloc,
                .cfg = &cfg,
                .gateway_ready = gatewayReadyForTeams(alloc, cfg),
                .hangup_watch = &hangup_watch,
            };
            defer validation_context.deinit();
            const team_check: ?auth_runtime.GatewayTeamCheck = if (cfg.provider_set.gateway.model_catalog) |provider|
                .{ .catalog_provider = provider, .models_path = cfg.models_path }
            else
                null;
            hangup_watch.start();
            const teams_result = login_flow.runTeams(
                alloc,
                cfg.gateway_provider.oauth_transport,
                .{
                    .context = &validation_context,
                    .validate_fn = validateCliTeamCredential,
                },
                if (team_check) |*check| check.checker() else null,
                &hangup_watch.cancel,
            );
            hangup_watch.stop();
            teams_result catch |err| {
                if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
                if (isTerminalOrOutputGone(err)) return err;
                const message = switch (err) {
                    error.NoSession => "fx teams: run fx login first\n",
                    error.TeamNeedsSignIn => "fx teams: the selected team needs its own sign-in, such as SAML single sign-on; choose it with /login in fx\n",
                    error.SessionChanged => "fx teams: authentication changed; try again\n",
                    error.TeamRequestFailed => "fx teams: failed to list Vercel teams\n",
                    error.InvalidTeamSelection => "fx teams: no team selected\n",
                    error.AccessDenied => "fx teams: authorization denied\n",
                    error.TeamValidationFailed => "fx teams: selected team could not access AI Gateway\n",
                    error.TeamUnanswered => {
                        const unanswered = validation_context.unanswered.?;
                        const reason = try login_flow.teamUnansweredSwitchText(alloc, unanswered.slug, unanswered.status);
                        defer alloc.free(reason);
                        const text = try alloc.print("fx teams: {s}\n", .{reason});
                        defer alloc.free(text);
                        try writeStderr(deps, text);
                        return .handled_failure;
                    },
                    else => "fx teams: failed to switch team\n",
                };
                try writeStderr(deps, message);
                return .handled_failure;
            };
            if (validation_context.unanswered) |unanswered| {
                var attempt = config_runtime.attemptUserPreferences(alloc, .{ .credential_source = .fx_login });
                defer attempt.deinit(alloc);
                switch (attempt) {
                    .failure => |failure| {
                        debug_trace.logf("config", "teams credential source save failed err={t}", .{failure.err});
                        try writeStderr(deps, "fx teams: changed the team, but failed to save the fx login as the credential\n");
                        return .handled_failure;
                    },
                    .outcome => {},
                }
                const reason = try login_flow.teamUnansweredText(alloc, unanswered.slug, unanswered.status);
                defer alloc.free(reason);
                const warning = try alloc.print("{s}\n", .{reason});
                defer alloc.free(warning);
                try writeStderr(deps, warning);
                return .handled_success;
            }
            var token_pass_notice: TokenPassLoginNotice = .{};
            defer token_pass_notice.deinit(alloc);
            var switch_notice: ProviderSwitchLoginNotice = .{};
            defer switch_notice.deinit(alloc);
            if (!try activateProviderSelection(
                alloc,
                cfg,
                deps,
                .gateway,
                .provider_login,
                .fx_login,
                &token_pass_notice,
                &switch_notice,
            )) return .handled_failure;
            if (token_pass_notice.line) |line| {
                try writeStdout(deps, line);
                try writeStdout(deps, "\n");
            }
            try switch_notice.write(deps);
            return .handled_success;
        },
        .provider => |rest| {
            if (rest.len != 1) {
                try writeStderr(deps, "usage: fx provider <name>\n");
                return usage_failure;
            }
            const target = model_provider.parse(rest[0]) orelse {
                try writeStderr(deps, "fx provider: expected " ++ provider_catalog.provider_name_list ++ ", or a configured name\n");
                return usage_failure;
            };
            configureCommandTrace(alloc);
            const activated = activateProviderSelection(alloc, cfg, deps, target, .provider_command, null, null, null) catch |err| switch (err) {
                error.UnknownConfiguredProvider => return usage_failure,
                else => return err,
            };
            return if (activated) .handled_success else .handled_failure;
        },
        .status => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .status, "status", err, rest);
                return usage_failure;
            };
            var startup = if (cfg.auth_mode == .host_managed)
                try deps.load_startup_status_with_auth_mode(
                    alloc,
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                )
            else
                try deps.load_startup_status(
                    alloc,
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                );
            defer startup.deinit(alloc);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);
            var mcp_inspection = try cfg.inspect_mcp_local_config(
                alloc,
                startup.workspace_root,
            );
            defer mcp_inspection.deinit(alloc);

            var snapshot = statusSnapshotFromStartupWithBuild(startup, .{
                .channel = cfg.build_channel,
                .version = cfg.version,
                .revision = cfg.revision,
            }, mcp_inspection.profile_diagnostic);
            snapshot.mcp = localMcpView(&mcp_inspection);
            snapshot.provider_endpoint = startup.provider_endpoint;
            snapshot.modes = statusModes(cfg.mode_registry, snapshot.permission_mode);
            snapshot.commands = &output_contracts.StatusSnapshot.native_acp_commands;
            const fx_home = try profile_paths.activeRoot(alloc, io_mod.homeDir());
            defer if (fx_home) |path| alloc.free(path);
            snapshot.fx_home = fx_home;
            var hooks_arena = std.heap.ArenaAllocator.init(alloc);
            defer hooks_arena.deinit();
            snapshot.hooks = deps.status_hooks(hooks_arena.allocator(), startup.experimental_hooks, io_mod.homeDir(), startup.workspace_root);
            if (opts.format == .json) {
                try writeStatusJsonLine(alloc, deps, snapshot);
                return .handled_success;
            }

            const text = try snapshot.render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .permissions => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .permissions, "permissions", err, rest);
                return usage_failure;
            };
            var startup = try deps.load_startup_state_without_credentials(alloc, cfg.default_model, cfg.default_agent_step_limit);
            defer startup.deinit(alloc);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);
            const rules = try permissionRulesForSnapshot(alloc, startup.permission_rules);
            defer if (rules.rules.len > 0) alloc.free(rules.rules);

            const text = try (output_contracts.PermissionsSnapshot{
                .workspace_root = startup.workspace_root,
                .mode = permissionModeForSnapshot(startup.permission_mode),
                .grants = &.{},
                .rules = rules,
                .runtime_grants_available = false,
            }).render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .slack => |rest| {
            if (rest.len == 0) {
                const help = try command_specs.renderTopLevelCommandHelp(alloc, cfg.command_catalog, .slack);
                defer alloc.free(help);
                try writeStdout(deps, help);
                return .handled_success;
            }
            const opts = slack_install.parse(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .slack, "slack", err, rest);
                return usage_failure;
            };
            var arena: std.heap.ArenaAllocator = .init(alloc);
            defer arena.deinit();
            const snapshot = slack_install.run(arena.allocator(), opts.action, cfg.gateway_provider.oauth_transport, cfg.url_opener) catch |err| {
                if (isTerminalOrOutputGone(err)) return err;
                try writeCommandFailure(alloc, deps, "slack", err, opts.format);
                return .handled_failure;
            };
            const text = try snapshot.render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .mcp => |rest| {
            return runTopLevelMcp(alloc, rest, cfg, deps);
        },
        .tool => |rest| {
            const call_args = try alloc.alloc([:0]const u8, rest.len + 1);
            defer alloc.free(call_args);
            call_args[0] = "call";
            @memcpy(call_args[1..], rest);
            return runTopLevelMcp(alloc, call_args, cfg, deps);
        },
        .hook => |rest| {
            return runTopLevelHook(alloc, rest, cfg, deps);
        },
        .mod => |rest| {
            if (comptime build_options.libfx) return .handled_failure;
            return runModVerbs(alloc, rest, deps);
        },
        .models => |rest| {
            const opts = parseLocalSurfaceArgs(modelsListArgs(rest)) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .models, "models", err, rest);
                return usage_failure;
            };

            var hangup_watch: StdoutHangupWatch = .{};
            hangup_watch.start();
            defer hangup_watch.stop();
            var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
            const startup_result = if (cfg.auth_mode == .host_managed)
                deps.load_catalog_startup_state_with_auth_mode(
                    alloc,
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                    null,
                    null,
                )
            else
                deps.load_startup_state(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                );
            var startup = startup_result catch |err| {
                if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
                return err;
            };
            defer startup.deinit(alloc);
            if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            const catalog_access = startup.modelCatalogAccess();
            var available_providers = cfg.provider_set;
            available_providers.definitions = startup.configured_providers.definitions;
            const catalog_provider = available_providers.select(startup.provider).cli_model_catalog orelse {
                try writeStderr(deps, switch (startup.provider) {
                    .gateway => "fx models: Gateway model catalog is unavailable\n",
                    .codex => "fx models: Codex model catalog is unavailable\n",
                    .grok => "fx models: Grok model catalog is unavailable\n",
                    .google => "fx models: Google model catalog is unavailable\n",
                    .configured => "fx models: Configured model catalog is unavailable\n",
                });
                return .handled_failure;
            };
            const fetch_result = catalog_provider.fetch(alloc, .{
                .access = catalog_access,
                .endpoint = cfg.models_path,
                .cancel_flag = &hangup_watch.cancel,
            });
            hangup_watch.stop();
            const loaded = switch (fetch_result) {
                .loaded => |loaded| loaded,
                .failure => |failure| {
                    if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
                    const error_name = @errorName(failure.failure.asError());
                    const message = try modelListFailureMessage(alloc, failure.failure, startup.provider);
                    defer alloc.free(message);
                    if (opts.format == .json) {
                        try writeJsonCommandFailureCode(
                            alloc,
                            deps,
                            "models",
                            error_name,
                            message,
                        );
                    } else {
                        try writeStderr(deps, "fx models: ");
                        try writeStderr(deps, message);
                        try writeStderr(deps, "\n");
                    }
                    return .handled_failure;
                },
            };
            var ids = loaded.ids;
            defer collections.freeStringList(alloc, &ids);
            var entries = loaded.entries;
            defer model_catalog.freeModelCatalog(alloc, &entries);
            defer if (loaded.notice) |notice| alloc.free(notice);
            if (loaded.notice) |notice| {
                try writeStderr(deps, "fx models: ");
                try writeStderr(deps, notice);
                try writeStderr(deps, "\n");
            }
            const details = try modelDetails(
                alloc,
                ids.items,
                entries.items,
                available_providers.select(startup.provider),
                startup.provider,
            );
            defer alloc.free(details);

            var connections: std.ArrayList(output_contracts.ConnectionModels) = .empty;
            defer {
                for (connections.items) |connection| alloc.free(connection.ids);
                connections.deinit(alloc);
            }
            for (startup.configured_providers.definitions) |definition| {
                if (startup.provider == .configured and std.mem.eql(u8, startup.provider.label(), definition.id)) continue;
                const declared = try alloc.alloc([]const u8, definition.model_metadata.len);
                errdefer alloc.free(declared);
                for (definition.model_metadata, declared) |metadata, *id| id.* = metadata.id;
                try connections.append(alloc, .{ .name = definition.id, .mod_name = definition.mod_name, .ids = declared });
            }

            const text = try (output_contracts.ModelListSnapshot{
                .ids = ids.items,
                .details = details,
                .provider = startup.provider,
                .private_models_hidden = loaded.provenance.access.private_models_may_be_hidden,
                .public_only_reason = loaded.provenance.access.public_only_reason,
                .connections = connections.items,
            }).render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .doctor => |rest| {
            const opts = parseDoctorArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .doctor, "doctor", err, rest);
                return usage_failure;
            };
            return runDoctor(alloc, cfg, deps, opts);
        },
        .session => |rest| {
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "fork")) {
                var fork = parseSessionForkArgs(alloc, rest[1..]) catch |err| {
                    try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", err, rest[1..]);
                    return usage_failure;
                };
                defer fork.deinit(alloc);
                return runSessionFork(alloc, deps, fork);
            }
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "recover")) {
                var recovery = parseSessionRecoveryArgs(
                    alloc,
                    rest[1..],
                ) catch |err| {
                    try writeUsageOrJsonError(
                        alloc,
                        cfg.command_catalog,
                        deps,
                        .session,
                        "session",
                        err,
                        rest[1..],
                    );
                    return usage_failure;
                };
                defer recovery.deinit(alloc);
                return runSessionRecovery(alloc, deps, recovery);
            }

            var opts = parseSessionDetailArgs(alloc, rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", err, rest);
                return usage_failure;
            };
            defer opts.deinit(alloc);

            const target = opts.target orelse {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", error.InvalidSessionDetailArgs, rest);
                return usage_failure;
            };
            return runSessionDetail(alloc, deps, target, opts.format, opts.tail);
        },
        .sessions => |rest| {
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "convert")) {
                const format = parseSessionConvertArgs(rest[1..]) catch |err| {
                    try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .sessions, "sessions", err, rest);
                    return usage_failure;
                };
                return runSessionConvert(alloc, deps, format);
            }
            const opts = parseSessionListArgs(sessionListArgs(rest)) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .sessions, "sessions", err, rest);
                return usage_failure;
            };
            if (opts.live) {
                if (opts.paging_flag) |flag| {
                    try writeLivePagingError(alloc, cfg.command_catalog, deps, flag, opts.format);
                    return usage_failure;
                }
                return runLiveSessionList(alloc, deps, opts);
            }
            return runSessionList(alloc, deps, opts);
        },
        .workspace => |rest| {
            const opts = parseWorkspaceArgs(rest) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return usage_failure;
            };
            var startup = deps.load_startup_state_without_credentials(
                alloc,
                cfg.default_model,
                cfg.default_agent_step_limit,
            ) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return .handled_failure;
            };
            defer startup.deinit(alloc);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            if (opts.action == null) {
                const snapshot = output_contracts.WorkspaceSnapshot.fromAccess(
                    startup.workspace_root,
                    &startup.workspace_access,
                );
                const text = try snapshot.render(alloc, opts.format);
                defer alloc.free(text);
                try writeFormattedOutput(deps, text, opts.format);
                return .handled_success;
            }

            var failure_phase: workspace_commands.FailurePhase = .stage;
            var result = workspace_commands.execute(
                alloc,
                startup.workspace_root,
                &startup.workspace_access,
                opts.action.?,
                &failure_phase,
            ) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return .handled_failure;
            };
            defer result.deinit(alloc);

            switch (result) {
                .updated => |updated| {
                    var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(startup.workspace_root, &updated.access);
                    snapshot.mutation = updated.mutation;
                    const text = try snapshot.render(alloc, opts.format);
                    defer alloc.free(text);
                    try writeFormattedOutput(deps, text, opts.format);
                    return .handled_success;
                },
                .indeterminate => |reconciliation| {
                    try writeWorkspaceIndeterminateError(alloc, deps, rest, reconciliation);
                    return .handled_failure;
                },
            }
        },
        .credits => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .credits, "credits", err, rest);
                return usage_failure;
            };
            var hangup_watch: StdoutHangupWatch = .{};
            hangup_watch.start();
            defer hangup_watch.stop();
            var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
            const startup_result = if (cfg.auth_mode == .host_managed)
                deps.load_startup_state_with_auth_mode(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                )
            else
                deps.load_startup_state(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                );
            var startup = startup_result catch |err| {
                if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
                return err;
            };
            defer startup.deinit(alloc);
            if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            const credits = cfg.provider_set.select(startup.provider).credits orelse
                gateway_provider.unavailable_credits_provider;
            var snapshot = credits.fetch(alloc, .{
                .credential = startup.apiKey(),
                .credential_source = if (startup.auth_mode == .host_managed)
                    .host_managed
                else if (startup.credential) |credential|
                    credential.source
                else
                    null,
                .tenant = startup.gatewayTeam(),
                .cancel_flag = &hangup_watch.cancel,
            });
            hangup_watch.stop();
            defer snapshot.deinit(alloc);
            if (snapshot.err_message != null and hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
            const text = try snapshot.render(alloc, opts.format);
            defer alloc.free(text);
            if (snapshot.err_message != null) {
                if (opts.format == .json) {
                    try writeFormattedOutput(deps, text, opts.format);
                } else {
                    try writeStderr(deps, text);
                }
                return .handled_failure;
            }
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .usage => |rest| {
            const opts = parseUsageArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .usage, "usage", err, rest);
                return usage_failure;
            };
            const home = io_mod.homeDir() orelse {
                try writeUsageCommandFailure(alloc, deps, error.HomeNotSet, opts.format);
                return .handled_failure;
            };
            var hangup_watch: StdoutHangupWatch = .{};
            hangup_watch.start();
            defer hangup_watch.stop();
            var sign_in_transport = hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
            var startup = (if (cfg.auth_mode == .host_managed)
                deps.load_startup_state_with_auth_mode(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                )
            else
                deps.load_startup_state(
                    alloc,
                    sign_in_transport.provider(),
                    cfg.secret_store,
                    cfg.default_model,
                    cfg.default_agent_step_limit,
                )) catch |err| {
                if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
                try writeUsageCommandFailure(alloc, deps, err, opts.format);
                return .handled_failure;
            };
            defer startup.deinit(alloc);
            if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;

            var dashboard = usage.Dashboard.init(alloc, usage_host.host(home));
            defer dashboard.deinit();
            var label_buf: usage_host.LabelBuffer = undefined;
            if (startup.credential) |c| {
                if (usage_host.fromCredential(c, &label_buf)) |credential| {
                    dashboard.open(credential);
                } else {
                    dashboard.openUnavailable(.unsupported_provider);
                }
            } else {
                dashboard.openUnavailable(.no_gateway_sign_in);
            }
            dashboard.waitForFetchUnless(&hangup_watch.hung_up);
            if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
            hangup_watch.stop();
            var snapshot = try dashboard.snapshot(alloc);
            defer snapshot.deinit();
            const text = try (output_contracts.UsageSnapshot{ .snapshot = &snapshot, .period = opts.period }).render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return if (snapshot.status == .ready) .handled_success else .handled_failure;
        },
        .upgrade => |rest| {
            const upgrade_runtime = @import("../upgrade/upgrade_runtime.zig");
            var rejected_channel: ?[]const u8 = null;
            const opts = parseUpgradeArgs(rest, &rejected_channel) catch |err| {
                if (rejected_channel) |value| if (!argsContainJson(.upgrade, rest)) {
                    const line = try alloc.print("fx upgrade: invalid value for --channel: {f}\n", .{text_utils.terminalSafe(value)});
                    defer alloc.free(line);
                    try writeStderr(deps, line);
                };
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .upgrade, "upgrade", err, rest);
                return usage_failure;
            };

            var startup = deps.load_startup_state_without_credentials(
                alloc,
                cfg.default_model,
                cfg.default_agent_step_limit,
            ) catch |err| {
                if (opts.format == .json) {
                    try writeJsonCommandFailure(alloc, deps, "upgrade", err, "failed to load update settings");
                } else {
                    try writeStderr(deps, "fx upgrade: failed to load update settings\n");
                }
                return .handled_failure;
            };
            defer startup.deinit(alloc);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            const channel = opts.channel orelse startup.update_channel;
            if (opts.format == .text and stdoutIsTerminal(deps)) {
                const header = try output_contracts.oneOffHeaderMessageStyled(alloc, !terminal_env.colorDisabled());
                defer alloc.free(header);
                try writeStdout(deps, header);
                try writeStdout(deps, "\n");
            }
            if (opts.channel) |selected| {
                var outcome = config_runtime.setUserPreferences(alloc, .{ .update_channel = selected }) catch |err| {
                    if (opts.format == .json) {
                        try writeJsonCommandFailure(alloc, deps, "upgrade", err, "failed to save update channel");
                    } else {
                        try writeStderr(deps, "fx upgrade: failed to save update channel\n");
                    }
                    return .handled_failure;
                };
                defer outcome.deinit(alloc);
                if (opts.format == .text) {
                    const line = try channelSavedLine(alloc, selected, outcome);
                    defer alloc.free(line);
                    try writeStdout(deps, line);
                }
            }

            var result = upgrade_runtime.run(alloc, .{
                .channel = cfg.build_channel,
                .version = cfg.version,
                .revision = cfg.revision,
                .build = cfg.build_number,
            }, channel, switch (opts.format) {
                .text => .text,
                .json => .json,
            });
            defer result.deinit(alloc);
            const text = result.snapshot.render(alloc, switch (opts.format) {
                .text => .text,
                .json => .json,
            }) catch {
                try writeStderr(deps, "fx upgrade: render failed\n");
                return .handled_failure;
            };
            defer alloc.free(text);
            try writeStdout(deps, text);
            if (opts.format == .json) try writeStdout(deps, "\n");
            return if (result.snapshot.status == .failed) .handled_failure else .handled_success;
        },
        .completion => |rest| {
            const shell = if (rest.len == 1) completion.parseShell(rest[0]) else null;
            if (shell == null) {
                if (rest.len == 1) {
                    try writeStderrLine(alloc, deps, "fx completion: unknown shell {s}; choose bash, zsh, or fish\n", rest[0]);
                }
                try writeTopLevelUsage(cfg.command_catalog, deps, .completion);
                return usage_failure;
            }
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try completion.writeScript(alloc, &out.writer, shell.?, cfg.command_catalog, builtin_commands.launch_options);
            try writeStdout(deps, out.written());
            return .handled_success;
        },
        .config => |rest| {
            var unknown_key: ?settings_keys.UnknownPart = null;
            var problem: ?[]const u8 = null;
            const opts = cli_config.parseArgs(rest, &unknown_key, &problem) catch |err| {
                if (problem) |text| {
                    if (argsContainJson(.config, rest)) {
                        try writeJsonCommandFailure(alloc, deps, "config", err, text);
                        return usage_failure;
                    }
                    try writeStderrLine(alloc, deps, "fx config: {s}\n", text);
                }
                if (!argsContainJson(.config, rest)) {
                    if (unknown_key) |part| {
                        const message = try settings_messages.formatUnknownPath(alloc, part);
                        defer alloc.free(message);
                        try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
                    } else if (err == error.WorkspaceConfigWrite) {
                        try writeStderr(deps, "fx config: " ++ workspace_write_message ++ "\n");
                    }
                }
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .config, "config", err, rest);
                return usage_failure;
            };
            return switch (opts.action) {
                .list, .get => runConfig(alloc, cfg, deps, opts),
                .set, .unset => runConfigWrite(alloc, deps, opts),
                .schema => runConfigSchema(alloc, deps, opts),
            };
        },
        .replay => |rest| {
            const exit_code = try cli_replay.run(alloc, rest);
            return if (exit_code == 0) .handled_success else .{ .handled_exit = exit_code };
        },
        .unknown => |command| {
            try writeStderr(deps, "fx: unknown subcommand: ");
            try writeStderr(deps, command);
            try writeStderr(deps, "\n\n");
            try writeTopLevelHelp(alloc, cfg.command_catalog, deps, cfg.version, .stderr);
            return error.UnknownCliCommand;
        },
    }
}

const TopLevelHelpDestination = enum { stdout, stderr };

fn writeTopLevelHelp(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    version: []const u8,
    destination: TopLevelHelpDestination,
) !void {
    const text = try command_specs.renderTopLevelHelp(
        alloc,
        command_catalog,
        command_specs.top_level_help_default_width,
        version,
    );
    defer alloc.free(text);
    switch (destination) {
        .stdout => try writeStdout(deps, text),
        .stderr => try writeStderr(deps, text),
    }
}

fn runGithubWorkflow(
    alloc: Allocator,
    args: []const [:0]const u8,
    cfg: Config,
    launch_modifiers: LaunchModifiers,
    deps: RunDeps,
    workflow: github_workflows.Workflow,
) !RunResult {
    var bad: ?BadAgentValue = null;
    var opts = parseWorkflowArgs(alloc, args, &bad) catch |err| switch (err) {
        error.InvalidWorkflowArgs, error.InvalidAgentRunValue => {
            const kind: TopLevelKind = switch (workflow) {
                .pull_request => .pr,
                .issue => .issue,
            };
            if (bad) |value| {
                try writeBadAgentValue(alloc, deps, @tagName(kind), value);
            } else {
                try writeFlagFailure(alloc, deps, kind, args);
            }
            try writeTopLevelUsage(cfg.command_catalog, deps, kind);
            return usage_failure;
        },
        else => return err,
    };
    defer opts.deinit(alloc);

    const prompt = switch (workflow) {
        .pull_request => github_workflows.buildPrompt(alloc, workflow, workflowLanguagePlaceholder(), opts.context) catch |err| switch (err) {
            error.NotGitRepository => {
                try writeStderr(deps, "fx pr: requires running inside a git repository\n");
                return .handled_failure;
            },
            else => return err,
        },
        .issue => try github_workflows.buildPrompt(alloc, workflow, workflowLanguagePlaceholder(), opts.context),
    };
    defer alloc.free(prompt);

    const workflow_cfg = workflowConfigWithLaunchModifiers(cfg, launch_modifiers);
    if (!opts.create) {
        const exit_code = try cli_ask.runPrompt(alloc, prompt, opts.agent, workflow_cfg, cfg.context_registry, cfg.tool_set);
        return if (exit_code == 0) .handled_success else .handled_failure;
    }

    const run_result = try cli_ask.runPromptCapture(alloc, prompt, opts.agent, workflow_cfg, cfg.context_registry, cfg.tool_set);
    defer run_result.deinit(alloc);
    if (run_result.exit_code != 0) return .handled_failure;

    const draft = draftFromRun(alloc, run_result) catch {
        try writeStderr(deps, switch (workflow) {
            .pull_request => "fx pr: failed to parse drafted PR title/body\n",
            .issue => "fx issue: failed to parse drafted issue title/body\n",
        });
        return .handled_failure;
    };
    defer draft.deinit(alloc);

    const published = try github_publish.publish(alloc, switch (workflow) {
        .pull_request => .pull_request,
        .issue => .issue,
    }, draft);
    defer published.deinit(alloc);
    if (!published.ok) {
        try writeStderr(deps, switch (workflow) {
            .pull_request => "fx pr: ",
            .issue => "fx issue: ",
        });
        try writeStderr(deps, published.text);
        try writeStderr(deps, "\n");
        return .handled_failure;
    }
    try writeStdout(deps, published.text);
    try writeStdout(deps, "\n");
    return .handled_success;
}

fn draftFromRun(alloc: Allocator, run_result: cli_ask.PromptRunResult) !github_publish.Draft {
    return github_publish.parseDraft(alloc, run_result.final_source);
}

fn writeStdout(deps: RunDeps, text: []const u8) !void {
    try deps.write_stdout(deps.stdout_ctx, text);
}

fn writeStderr(deps: RunDeps, text: []const u8) !void {
    try deps.write_stderr(deps.stderr_ctx, text);
}

fn runPasteSetup(
    alloc: Allocator,
    secret_store: host.SecretStore,
    deps: RunDeps,
    command: []const u8,
) !bool {
    if (secret_store.isDisabled()) {
        try writePasteFailure(alloc, deps, command, "stored API keys are disabled by FX_DISABLE_KEYCHAIN");
        return false;
    }
    if (!try deps.setup_terminal_available(deps.setup_ctx)) {
        try writePasteFailure(alloc, deps, command, "an interactive terminal is required to paste an API key");
        return false;
    }

    try writeStderr(deps, "Paste AI Gateway API key (input hidden): ");
    const stored_interactively = secret_store.storeInteractive() catch |err| {
        if (isTerminalOrOutputGone(err)) return err;
        try writeStderr(deps, "\n");
        try writePasteFailure(alloc, deps, command, "API key was not saved");
        return false;
    };
    if (!stored_interactively) {
        const key = deps.read_masked_key(
            deps.setup_ctx,
            alloc,
            deps.write_stderr,
            deps.stderr_ctx,
        ) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            try writeStderr(deps, "\n");
            try writePasteFailure(alloc, deps, command, "API key was not saved");
            return false;
        };
        defer secret.zeroAndFree(alloc, key);
        try writeStderr(deps, "\n");
        secret_store.store(alloc, key) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            try writePasteFailure(alloc, deps, command, "API key was not saved");
            return false;
        };
    }

    const message = try alloc.print(
        "Saved API key to {s}.\n",
        .{secret_store.backend_label},
    );
    defer alloc.free(message);
    try writeStdout(deps, message);
    return true;
}

fn writePasteFailure(alloc: Allocator, deps: RunDeps, command: []const u8, problem: []const u8) !void {
    const message = try alloc.print("{s}: {s}\n", .{ command, problem });
    defer alloc.free(message);
    try writeStderr(deps, message);
}

fn runGooglePlanLogin(alloc: Allocator, cfg: Config, deps: RunDeps) !RunResult {
    const email = runGoogleLoginAttempt(alloc, cfg, deps, false) catch |err| switch (err) {
        error.GoogleScopeMissing => blk: {
            try writeStderr(deps, "Google did not grant permission to run Gemini models on your Google AI Ultra plan.\n");
            if (!try deps.setup_terminal_available(deps.setup_ctx)) {
                try writeStderr(deps, "Run fx login google to try again.\n");
                return .handled_failure;
            }
            if (!try promptYesNoConsentRetry(deps)) {
                return .handled_failure;
            }
            break :blk runGoogleLoginAttempt(alloc, cfg, deps, true) catch |retry_err| {
                return try handleGoogleLoginError(alloc, deps, retry_err);
            };
        },
        else => return try handleGoogleLoginError(alloc, deps, err),
    };
    defer alloc.free(email);

    var switch_notice: ProviderSwitchLoginNotice = .{};
    defer switch_notice.deinit(alloc);
    if (!try activateProviderSelection(
        alloc,
        cfg,
        deps,
        .google,
        .provider_login,
        .google_subscription,
        null,
        &switch_notice,
    )) return .handled_failure;
    retryKeptSignOuts(alloc, cfg, deps, .google);

    const line = try alloc.print("Google AI Ultra plan connected ({f}).\n", .{text_utils.terminalSafe(email)});
    defer alloc.free(line);
    try writeStdout(deps, line);
    try writeStdout(
        deps,
        "Requests follow the Gemini API Unpaid Services Terms: https://ai.google.dev/gemini-api/terms#unpaid-services\n",
    );
    try switch_notice.write(deps);
    return .handled_success;
}

fn runGoogleLoginAttempt(alloc: Allocator, cfg: Config, _: RunDeps, force_consent: bool) ![]u8 {
    return google_oauth.runLoginWithOptions(
        alloc,
        cfg.gateway_provider.oauth_transport,
        cfg.url_opener,
        .{ .force_consent = force_consent },
    );
}

fn handleGoogleLoginError(alloc: Allocator, deps: RunDeps, err: anyerror) !RunResult {
    if (isTerminalOrOutputGone(err)) return err;
    switch (err) {
        error.Interrupted => return .{ .handled_exit = 130 },
        error.GoogleAccessDenied => {
            try writeStderr(deps, "Sign-in was canceled.\n");
            return .handled_failure;
        },
        error.GoogleClientNotConfigured => {
            try writeStderr(
                deps,
                "fx login google: this build has no Google client secret, so it cannot sign in with Google. Use fx login google --api-key.\n",
            );
            return .handled_failure;
        },
        error.GoogleScopeMissing => {
            try writeStderr(
                deps,
                "Google did not grant permission to run Gemini models on your Google AI Ultra plan. Run fx login google to try again.\n",
            );
            return .handled_failure;
        },
        error.InvalidGoogleCallbackUrl => {
            try writeStderr(
                deps,
                "fx login google: paste the full callback URL from your browser (http://127.0.0.1:.../oauth2callback?...)\n",
            );
            return .handled_failure;
        },
        error.GoogleOAuthStateMismatch => {
            try writeStderr(deps, "fx login google: sign-in state could not be verified\n");
            return .handled_failure;
        },
        error.LoginTimedOut => {
            try writeStderr(deps, "fx login google: sign-in timed out; run fx login google to try again\n");
            return .handled_failure;
        },
        else => {
            try writeProviderLoginFailure(alloc, deps, .google, .provider_login, err);
            return .handled_failure;
        },
    }
}

fn promptYesNoConsentRetry(deps: RunDeps) !bool {
    return promptYesNoConsentRetryFromFd(deps, std.posix.STDIN_FILENO);
}

fn promptYesNoConsentRetryFromFd(deps: RunDeps, fd: std.posix.fd_t) !bool {
    writeStderr(deps, "Retry sign-in and ask for permission again? [y/N] ") catch |err| {
        if (isTerminalOrOutputGone(err) or err == error.BrokenPipe) return err;
        return false;
    };
    var buf: [64]u8 = undefined;
    const read_len = std.posix.read(fd, &buf) catch |err| {
        if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
        return false;
    };
    if (read_len == 0) {
        if (terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
        return false;
    }
    const line_end = std.mem.findScalar(u8, buf[0..read_len], '\n') orelse read_len;
    const trimmed = std.mem.trim(u8, buf[0..line_end], " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "y") or std.ascii.eqlIgnoreCase(trimmed, "yes");
}

fn storeGeminiInteractiveDefault(_: ?*anyopaque) host.SecretStoreWriteError!bool {
    return gemini_api_key.storeInteractive();
}

fn runGeminiPasteSetup(alloc: Allocator, deps: RunDeps, command: []const u8) !bool {
    if (!try deps.setup_terminal_available(deps.setup_ctx)) {
        try writePasteFailure(alloc, deps, command, "an interactive terminal is required to paste an API key");
        return false;
    }

    try writeStderr(deps, "Paste Gemini API key (input hidden): ");
    const stored_interactively = deps.store_gemini_interactive(deps.setup_ctx) catch |err| {
        if (isTerminalOrOutputGone(err)) return err;
        try writeStderr(deps, "\n");
        try writePasteFailure(alloc, deps, command, "API key was not saved");
        return false;
    };
    if (!stored_interactively) {
        const key = deps.read_masked_key(
            deps.setup_ctx,
            alloc,
            deps.write_stderr,
            deps.stderr_ctx,
        ) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            try writeStderr(deps, "\n");
            try writePasteFailure(alloc, deps, command, "API key was not saved");
            return false;
        };
        defer secret.zeroAndFree(alloc, key);
        try writeStderr(deps, "\n");
        gemini_api_key.save(alloc, key) catch |err| {
            if (isTerminalOrOutputGone(err)) return err;
            try writePasteFailure(alloc, deps, command, "API key was not saved");
            return false;
        };
    }

    const label = if (stored_interactively) gemini_api_key.keychain_label else gemini_api_key.backendLabel();
    const message = try alloc.print("Saved Gemini API key to {s}.\n", .{label});
    defer alloc.free(message);
    try writeStdout(deps, message);
    return true;
}

fn runGoogleLogout(alloc: Allocator, cfg: Config, deps: RunDeps, disconnect: bool) !RunResult {
    if (disconnect) {
        const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.google };
        _ = wait_line;
        const disconnect_res = google_oauth.disconnectAccount(alloc, cfg.gateway_provider.oauth_transport, null) catch {
            try writeStderr(deps, "fx logout: failed to durably remove saved Google session\n");
            return .handled_failure;
        };
        const key_deleted = gemini_api_key.delete(alloc) catch {
            try writeStderr(deps, "fx logout: failed to durably remove saved Gemini API key\n");
            return .handled_failure;
        };
        if (key_deleted) try writeStdout(deps, "Signed out of Google.\n");
        if (disconnect_res.local_deleted) {
            if (disconnect_res.remote_revoked) {
                retryKeptSignOuts(alloc, cfg, deps, .google);
                try writeStdout(deps, "Disconnected your Google Account.\n");
            } else {
                try writeStderr(deps, if (disconnect_res.retry_kept)
                    "fx logout: local Google session removed, but remote revocation could not be confirmed; " ++ pending_revocation.retry_later ++ ".\n"
                else
                    "fx logout: local Google session removed, but remote revocation could not be confirmed.\n");
                try writeStderr(deps, "You can also remove fx at " ++ google_oauth.connections_url ++ ".\n");
            }
            return .handled_success;
        }
        retryKeptSignOuts(alloc, cfg, deps, .google);
        if (!key_deleted) try writeStdout(deps, "No Google Account session found.\n");
        return .handled_success;
    }

    const plan_deleted = google_oauth.signOutOnDevice(alloc, null) catch {
        try writeStderr(deps, "fx logout: failed to durably remove saved Google session\n");
        return .handled_failure;
    };
    const key_deleted = gemini_api_key.delete(alloc) catch {
        try writeStderr(deps, "fx logout: failed to durably remove saved Gemini API key\n");
        return .handled_failure;
    };
    retryKeptSignOuts(alloc, cfg, deps, .google);
    if (plan_deleted) try writeStdout(deps, "Signed out of Google AI Ultra plan on this device.\n");
    if (key_deleted) try writeStdout(deps, "Signed out of Google.\n");
    if (!plan_deleted and !key_deleted) try writeStdout(deps, "No Google API key found.\n");
    return .handled_success;
}

fn setupTerminalAvailableDefault(_: ?*anyopaque) error{TerminalHungUp}!bool {
    terminal_hangup.requireTerminals(std.posix.STDIN_FILENO, std.posix.STDERR_FILENO) catch |err| switch (err) {
        error.NotATerminal => return false,
        error.TerminalHungUp => return error.TerminalHungUp,
    };
    return true;
}

fn readMaskedKeyDefault(
    _: ?*anyopaque,
    alloc: Allocator,
    write_mask: WriteFn,
    write_ctx: ?*anyopaque,
) ![]u8 {
    var raw = try MaskedKeyRawMode.enable();
    defer raw.disable();

    var input: std.ArrayList(u8) = .empty;
    errdefer {
        if (input.capacity > 0) secret.zeroAndFree(alloc, input.allocatedSlice());
    }

    while (input.items.len < 8 * 1024) {
        var byte: [1]u8 = undefined;
        const n = std.posix.read(std.posix.STDIN_FILENO, &byte) catch |err| {
            if (terminal_hangup.terminalGone(std.posix.STDIN_FILENO, err)) return error.TerminalHungUp;
            return err;
        };
        if (n == 0) {
            if (terminal_hangup.terminalInputGone(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
            return error.SetupCancelled;
        }
        switch (byte[0]) {
            '\r', '\n' => {
                if (input.items.len == 0) continue;
                const owned = try alloc.dupe(u8, input.items);
                secret.zeroAndFree(alloc, input.allocatedSlice());
                input = .empty;
                return owned;
            },
            3, 4, 0x1b => return error.SetupCancelled,
            8, 127 => if (input.items.len > 0) {
                _ = input.pop();
                try write_mask(write_ctx, "\x08 \x08");
            },
            0x20...0x7e => {
                try input.append(alloc, byte[0]);
                try write_mask(write_ctx, "•");
            },
            else => {},
        }
    }
    return error.SetupKeyTooLong;
}

const MaskedKeyRawMode = struct {
    original: std.posix.termios = undefined,
    stdin_fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    active: bool = false,

    fn enable() !MaskedKeyRawMode {
        return enableFds(std.posix.STDIN_FILENO, std.posix.STDERR_FILENO);
    }

    fn enableFds(stdin_fd: std.posix.fd_t, stderr_fd: std.posix.fd_t) !MaskedKeyRawMode {
        try terminal_hangup.requireTerminals(stdin_fd, stderr_fd);

        var self: MaskedKeyRawMode = .{ .stdin_fd = stdin_fd };
        self.original = io_mod.tcgetattr(stdin_fd) catch |err| {
            if (terminal_hangup.terminalInputGone(stdin_fd)) return error.TerminalHungUp;
            return err;
        };
        var raw = self.original;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;
        raw.cflag.CSIZE = .CS8;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        const vmin_idx = switch (builtin.target.os.tag) {
            .linux => 6,
            else => 16,
        };
        const vtime_idx = switch (builtin.target.os.tag) {
            .linux => 5,
            else => 17,
        };
        if (vmin_idx < raw.cc.len and vtime_idx < raw.cc.len) {
            raw.cc[vmin_idx] = 1;
            raw.cc[vtime_idx] = 0;
        }
        try terminal_hangup.tcsetattrOrHangUp(stdin_fd, .FLUSH, raw);
        self.active = true;
        return self;
    }

    fn disable(self: *MaskedKeyRawMode) void {
        if (!self.active) return;
        io_mod.tcsetattr(self.stdin_fd, .FLUSH, self.original) catch {};
        self.active = false;
    }
};

fn writeConfigDiagnostics(
    alloc: Allocator,
    deps: RunDeps,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    for (diagnostics) |diagnostic| {
        const note = diagnostic.note();
        if (note == null and !diagnostic.reportAtStartup()) continue;
        var notice_writer: std.Io.Writer.Allocating = .init(alloc);
        defer notice_writer.deinit();
        if (note) |text| {
            const label: []const u8 = if (diagnostic.isWarning()) "warning" else "note";
            try notice_writer.writer.print("fx: {s}: {s}", .{ label, text });
        } else {
            try notice_writer.writer.print(
                "fx: config {s}: {s}",
                .{ @tagName(diagnostic.layer), @tagName(diagnostic.cause) },
            );
            try config_runtime.writeDiagnosticMetadata(&notice_writer.writer, diagnostic);
        }
        try notice_writer.writer.writeByte('\n');
        const notice = try notice_writer.toOwnedSlice();
        defer alloc.free(notice);
        try writeStderr(deps, notice);
    }
}

fn writeFormattedOutput(deps: RunDeps, text: []const u8, format: output_contracts.OutputFormat) !void {
    switch (format) {
        .text => try writeStdout(deps, text),
        .json => try writeJsonLine(deps, text),
    }
}

fn writeJsonLine(deps: RunDeps, text: []const u8) !void {
    @setRuntimeSafety(false);
    var buf: [4096]u8 = undefined;
    if (text.len < buf.len) {
        @memcpy(buf[0..text.len], text);
        buf[text.len] = '\n';
        return writeStdout(deps, buf[0 .. text.len + 1]);
    }

    try writeStdout(deps, text);
    try writeStdout(deps, "\n");
}

const JsonLinePayload = union(enum) {
    status: output_contracts.StatusSnapshot,
    doctor: output_contracts.DoctorSnapshot,
};

fn writeRenderedJsonLine(alloc: Allocator, deps: RunDeps, fixed_buffer: []u8, payload: JsonLinePayload) !void {
    var writer: std.Io.Writer = .fixed(fixed_buffer);
    renderJsonLinePayload(&writer, payload) catch |err| switch (err) {
        error.WriteFailed => {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try renderJsonLinePayload(&out.writer, payload);
            return writeJsonLine(deps, out.writer.buffered());
        },
    };
    try writeJsonLine(deps, writer.buffered());
}

fn renderJsonLinePayload(writer: *std.Io.Writer, payload: JsonLinePayload) std.Io.Writer.Error!void {
    switch (payload) {
        .status => |snapshot| try snapshot.writeJson(writer),
        .doctor => |snapshot| try snapshot.writeJson(writer),
    }
}

fn writeStatusJsonLine(alloc: Allocator, deps: RunDeps, snapshot: output_contracts.StatusSnapshot) !void {
    var buf: [1024]u8 = undefined;
    try writeRenderedJsonLine(alloc, deps, buf[0..], .{ .status = snapshot });
}

fn statusSnapshotFromStartupWithBuild(
    startup: startup_state.StartupStatus,
    build: update_target.CurrentBuild,
    mcp_config_diagnostic: mcp_contract.ProfileConfigDiagnostic,
) output_contracts.StatusSnapshot {
    return .{
        .model = startup.selected_model,
        .model_origin = startup.model_origin.label(),
        .effort = startup.effort,
        .provider = startup.provider,
        .auth = startup.auth,
        .auth_help = startup.auth.missingHelp(.cli),
        .permission_mode = permissionModeForSnapshot(startup.permission_mode),
        .workspace_root = startup.workspace_root,
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = startup.agent_step_limit,
        .ultrafast_requested = startup.ultrafast_mode,
        .update_channel = startup.update_channel.label(),
        .build_channel = build.channel.label(),
        .build_revision = build.revision,
        .mcp_config_error = switch (mcp_config_diagnostic) {
            .clear, .warning => null,
            .failed => |err| @errorName(err),
        },
        .mcp_config_warning = switch (mcp_config_diagnostic) {
            .warning => |warning| warning,
            .clear, .failed => null,
        },
    };
}

fn writeDoctorJsonLine(alloc: Allocator, deps: RunDeps, snapshot: output_contracts.DoctorSnapshot) !void {
    var buf: [4096]u8 = undefined;
    try writeRenderedJsonLine(alloc, deps, buf[0..], .{ .doctor = snapshot });
}

fn doctorSnapshotFromRuntime(snapshot: doctor_runtime.Snapshot) output_contracts.DoctorSnapshot {
    return .{
        .workspace_root = snapshot.workspace_root,
        .model = snapshot.model,
        .provider = snapshot.provider,
        .auth = snapshot.auth,
        .permission_mode = permissionModeForSnapshot(snapshot.permission_mode),
        .agent_step_limit = snapshot.agent_step_limit,
        .checks = snapshot.checks,
    };
}

fn isTerminalOrOutputGone(err: anyerror) bool {
    return err == error.TerminalHungUp or
        err == error.TerminalInputClosed or
        err == error.OutputReaderGone;
}

fn writeRealStdout(ctx: ?*anyopaque, text: []const u8) !void {
    const written = if (comptime builtin.target.os.tag != .windows)
        writeFdAll(std.posix.STDOUT_FILENO, text)
    else
        std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
    written catch |err| {
        if (comptime builtin.target.os.tag != .windows) {
            if (terminal_hangup.terminalGone(std.posix.STDOUT_FILENO, err)) return error.TerminalHungUp;
        }
        OwnOutput.noteFailure(ctx, err);
        return err;
    };
}

fn writeRealStderr(ctx: ?*anyopaque, text: []const u8) !void {
    const written = if (comptime builtin.target.os.tag != .windows)
        writeFdAll(std.posix.STDERR_FILENO, text)
    else
        std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
    written catch |err| {
        if (comptime builtin.target.os.tag != .windows) {
            if (terminal_hangup.terminalGone(std.posix.STDERR_FILENO, err)) return error.TerminalHungUp;
        }
        OwnOutput.noteFailure(ctx, err);
        return err;
    };
}

fn writeFdAll(fd: std.posix.fd_t, text: []const u8) !void {
    @setRuntimeSafety(false);
    var remaining = text;
    while (remaining.len > 0) {
        const written = std.c.write(fd, remaining.ptr, remaining.len);
        if (written <= 0) {
            if (written < 0) switch (std.posix.errno(written)) {
                .PIPE => return error.BrokenPipe,
                .IO => return error.InputOutput,
                else => {},
            };
            return error.WriteFailed;
        }
        remaining = remaining[@intCast(written)..];
    }
}

fn environMapDefault(_: ?*anyopaque) ?*const std.process.Environ.Map {
    return io_mod.environMap();
}

fn writeTopLevelUsage(command_catalog: CommandCatalog, deps: RunDeps, kind: TopLevelKind) !void {
    try writeStderr(deps, "usage: fx ");
    try writeStderr(deps, command_specs.topLevelUsage(command_catalog, kind));
    try writeStderr(deps, "\n");
}

fn localMcpView(
    inspection: *const mcp_health.LocalConfigInspection,
) output_contracts.McpLocalSnapshot {
    return .{
        .servers = inspection.snapshot.servers,
        .configuration_issues = inspection.snapshot.configuration_issues,
        .inspection_error = inspection.inspection_error,
    };
}

fn runTopLevelHook(alloc: Allocator, rest: []const [:0]const u8, cfg: Config, deps: RunDeps) !RunResult {
    _ = cfg;
    const agent_is_fx = hooks_host.trust.refusedForAgent(io_mod.getenv("AI_AGENT"));
    if (!hook_verbs.needsSettings(rest, agent_is_fx)) {
        return printHookRun(alloc, deps, rest, false, "", agent_is_fx);
    }
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);
    var detailed = deps.load_hook_settings(alloc, workspace_root) catch |err| {
        try writeStderrLine(alloc, deps, "fx hook: could not read settings: {s}\n", @errorName(err));
        return .handled_failure;
    };
    defer detailed.deinit(alloc);
    try writeConfigDiagnostics(alloc, deps, detailed.diagnostics);
    return printHookRun(alloc, deps, rest, detailed.settings.experimental_hooks orelse false, workspace_root, agent_is_fx);
}

fn printHookRun(
    alloc: Allocator,
    deps: RunDeps,
    rest: []const [:0]const u8,
    hooks_enabled: bool,
    workspace_root: []const u8,
    agent_is_fx: bool,
) !RunResult {
    var stdout_text: std.Io.Writer.Allocating = .init(alloc);
    defer stdout_text.deinit();
    var stderr_text: std.Io.Writer.Allocating = .init(alloc);
    defer stderr_text.deinit();
    const code = blk: {
        hooks_host.installExitSignals(&hooks_host.surface_exit_signals);
        defer hooks_host.restoreExitSignals(&hooks_host.surface_exit_signals);
        break :blk hook_verbs.run(.{
            .gpa = alloc,
            .out = &stdout_text.writer,
            .err = &stderr_text.writer,
            .home = io_mod.homeDir(),
            .workspace_root = workspace_root,
            .hooks_enabled = hooks_enabled,
            .agent_is_fx = agent_is_fx,
        }, rest);
    };
    try writeStdout(deps, stdout_text.written());
    try writeStderr(deps, stderr_text.written());
    return switch (code) {
        0 => .handled_success,
        1 => .handled_failure,
        else => .{ .handled_exit = code },
    };
}

fn runTopLevelMcp(
    alloc: Allocator,
    rest: []const [:0]const u8,
    cfg: Config,
    deps: RunDeps,
) !RunResult {
    return runMcpVerbs(alloc, rest, cfg, deps);
}

fn runModVerbs(alloc: Allocator, rest: []const [:0]const u8, deps: RunDeps) !RunResult {
    if (comptime build_options.libfx) return .handled_failure;
    const home = io_mod.homeDir() orelse {
        try writeStderr(deps, "fx mod: " ++ io_mod.no_home_dir_reason ++ "\n");
        return .handled_failure;
    };
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);
    const args = try alloc.alloc([]const u8, rest.len);
    defer alloc.free(args);
    for (rest, args) |r, *a| a.* = r;
    var out_buffer: [1024]u8 = undefined;
    var err_buffer: [512]u8 = undefined;
    var out: DepsWriter = .init(deps, .stdout, &out_buffer);
    var err: DepsWriter = .init(deps, .stderr, &err_buffer);
    err.quiet_after = &out;
    const code = mod_verbs.run(.{
        .gpa = alloc,
        .out = &out.interface,
        .err = &err.interface,
        .surface = .cli,
        .home = home,
        .err_hung_up = .{ .ctx = &err, .check = DepsWriter.hungUpProbe },
    }, args);
    if (out.hungUp() or err.hungUp()) return error.TerminalHungUp;
    return switch (code) {
        0 => .handled_success,
        1 => .handled_failure,
        else => .{ .handled_exit = code },
    };
}

fn runMcpVerbs(alloc: Allocator, rest: []const [:0]const u8, cfg: Config, deps: RunDeps) !RunResult {
    const home = io_mod.homeDir() orelse {
        try writeStderr(deps, "fx mcp: " ++ io_mod.no_home_dir_reason ++ "\n");
        return .handled_failure;
    };
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);
    const args = try alloc.alloc([]const u8, rest.len);
    defer alloc.free(args);
    for (rest, args) |r, *a| a.* = r;
    var out_buffer: [1024]u8 = undefined;
    var err_buffer: [512]u8 = undefined;
    var out: DepsWriter = .init(deps, .stdout, &out_buffer);
    var err: DepsWriter = .init(deps, .stderr, &err_buffer);
    err.quiet_after = &out;
    var hosts: CliMcpHosts = .{ .alloc = alloc, .cfg = cfg, .workspace_root = workspace_root };
    const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.mcp_kept };
    const code = mcp_verbs.run(.{
        .gpa = alloc,
        .out = &out.interface,
        .err = &err.interface,
        .surface = .cli,
        .home = home,
        .workspace_root = workspace_root,
        .hosts = .{ .context = &hosts, .get = CliMcpHosts.get, .release = CliMcpHosts.release, .changed = CliMcpHosts.changed },
        .agent_is_fx = hooks_host.trust.refusedForAgent(io_mod.getenv("AI_AGENT")),
        .kept_sign_outs = .{ .transport = cfg.gateway_provider.oauth_transport, .notice = wait_line.notice() },
    }, args);
    if (out.hungUp() or err.hungUp()) return error.TerminalHungUp;
    return switch (code) {
        0 => .handled_success,
        1 => .handled_failure,
        else => .{ .handled_exit = code },
    };
}

const CliMcpHosts = struct {
    alloc: Allocator,
    cfg: Config,
    workspace_root: []const u8,

    fn get(context: *anyopaque, notify: ?mcp_verbs.Notify) anyerror!?*mcp_host.Host {
        const self: *CliMcpHosts = @ptrCast(@alignCast(context));
        const load = self.cfg.load_mcp_host orelse return null;
        return load(self.alloc, self.workspace_root, self.cfg.tool_set.registry, .{ .notify = notify });
    }

    fn release(_: *anyopaque, _: *mcp_host.Host) void {
        mcp_host.signalServersForExit();
    }

    fn changed(_: *anyopaque) void {}
};

const DepsWriter = struct {
    deps: RunDeps,
    stream: enum { stdout, stderr },
    interface: std.Io.Writer,
    failure: ?anyerror = null,
    quiet_after: ?*const DepsWriter = null,

    fn hungUp(self: *const DepsWriter) bool {
        const failure = self.failure orelse return false;
        return failure == error.TerminalHungUp;
    }

    fn hungUpProbe(ctx: *const anyopaque) bool {
        const self: *const DepsWriter = @ptrCast(@alignCast(ctx));
        if (self.quiet_after) |other| if (other.hungUp()) return true;
        return self.hungUp();
    }

    fn init(deps: RunDeps, stream: @FieldType(DepsWriter, "stream"), buffer: []u8) DepsWriter {
        return .{ .deps = deps, .stream = stream, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn emit(self: *DepsWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        if (self.quiet_after) |other| if (other.hungUp()) {
            debug_trace.logf("cli", "dropped {d} bytes of {s}: its terminal partner hung up", .{ bytes.len, @tagName(self.stream) });
            return;
        };
        const written = switch (self.stream) {
            .stdout => writeStdout(self.deps, bytes),
            .stderr => writeStderr(self.deps, bytes),
        };
        written catch |err| {
            if (!self.hungUp()) self.failure = err;
            return error.WriteFailed;
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *DepsWriter = @alignCast(@fieldParentPtr("interface", w));
        const buffered = w.buffered();
        w.end = 0;
        try self.emit(buffered);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.emit(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.emit(last);
        return n + last.len * splat;
    }
};

const StderrRecorder = struct {
    bytes: usize = 0,

    fn write(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *StderrRecorder = @ptrCast(@alignCast(ctx.?));
        self.bytes += bytes.len;
    }
};

const BytesSeenBrokenPipe = struct {
    bytes: usize = 0,

    fn write(ctx: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *BytesSeenBrokenPipe = @ptrCast(@alignCast(ctx.?));
        self.bytes += bytes.len;
        return error.BrokenPipe;
    }
};

fn writeMcpProfileWarningIfPresent(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
) !void {
    const diagnostic = try cfg.inspect_mcp_profile_config(alloc);
    const warning = switch (diagnostic) {
        .warning => |value| value,
        .clear, .failed => return,
    };
    try writeMcpProfileWarning(alloc, deps, warning);
}

fn writeMcpProfileWarning(
    alloc: Allocator,
    deps: RunDeps,
    warning: mcp_contract.ProfileConfigWarning,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.print(
        "fx: {s}/mcp.json warning: {s}",
        .{ profile_paths.displayRoot(), @tagName(warning.cause) },
    );
    if (warning.key()) |key| {
        var encoded = try text_utils.encodeTerminalSafe(alloc, key, 128);
        defer encoded.deinit(alloc);
        try out.writer.print(" key={s}", .{encoded.bytes});
    }
    try out.writer.print(
        " additional_matches={d}\n",
        .{warning.additional_matches},
    );
    try writeStderr(deps, out.written());
}

fn writeUsageOrJsonError(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    usage_kind: TopLevelKind,
    output_kind: []const u8,
    err: anyerror,
    args: anytype,
) !void {
    if (argsContainJson(usage_kind, args)) {
        if (try flagProblem(alloc, usage_kind, args)) |problem| {
            defer alloc.free(problem);
            return writeJsonCommandFailure(alloc, deps, output_kind, err, problem);
        }
        try writeCommandFailure(alloc, deps, output_kind, err, .json);
    } else {
        try writeFlagFailure(alloc, deps, usage_kind, args);
        try writeTopLevelUsage(command_catalog, deps, usage_kind);
    }
}

fn parsedOptions(kind: TopLevelKind) ?command_specs.PackedOptionList {
    return switch (kind) {
        .status, .models, .permissions, .credits => builtin_commands.json_only_options,
        .doctor => builtin_commands.doctor_options,
        .slack => command_specs.packed_slack_options,
        .sessions => builtin_commands.sessions_options,
        .login => builtin_commands.login_options,
        .logout => builtin_commands.google_logout_options,
        .usage => builtin_commands.usage_options,
        .upgrade => builtin_commands.upgrade_options,
        .workspace => builtin_commands.workspace_options,
        .hook => builtin_commands.hook_parse_options,
        .config => builtin_commands.config_parse_options,
        .session => builtin_commands.session_options,
        .acp => builtin_commands.acp_options,
        .pr, .issue => builtin_commands.pr_options,
        else => null,
    };
}

fn writeFlagFailure(alloc: Allocator, deps: RunDeps, kind: TopLevelKind, args: anytype) !void {
    const problem = try flagProblem(alloc, kind, args) orelse return;
    defer alloc.free(problem);
    try writeStderrLine(alloc, deps, "fx {s}: ", @tagName(kind));
    try writeStderr(deps, problem);
    try writeStderr(deps, "\n");
}

fn flagProblem(alloc: Allocator, kind: TopLevelKind, args: anytype) !?[]u8 {
    const docs = parsedOptions(kind) orelse return null;
    const parser: cli_flags.Parser = switch (kind) {
        .session, .config => .initDashOperands(docs, args),
        else => .init(docs, args),
    };
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();
    if (cli_flags.failureOf(parser)) |failure| {
        try failure.write(&writer.writer);
        switch (kind) {
            .acp, .pr, .issue => try flag_placement.writeLaunchFlagHint(&writer.writer, @tagName(kind), failure),
            else => {},
        }
    } else if (!try cli_flags.writeRangeFailure(&writer.writer, parser)) {
        return null;
    }
    return try writer.toOwnedSlice();
}

fn writeUsageCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    const message = usageFailureMessage(err);
    if (format == .json) {
        return writeJsonCommandFailure(
            alloc,
            deps,
            "usage",
            err,
            message,
        );
    }
    try writeStderr(deps, "fx usage: ");
    try writeStderr(deps, message);
    try writeStderr(deps, "\n");
}

fn usageFailureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.HomeNotSet => io_mod.no_home_dir_reason,
        error.DurablePathUnsafe,
        error.PrivateStatePermissionsUnsupported,
        => "the ~/.fx folder is unsafe",
        else => "couldn't load the fx profile",
    };
}

fn writeWorkspaceCommandError(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    args: []const [:0]const u8,
    err: anyerror,
) !void {
    if (!argsContainJson(.workspace, args)) {
        if (output_contracts.workspaceErrorMessage(err)) |message| {
            try writeStderr(deps, "fx workspace: ");
            try writeStderr(deps, message);
            try writeStderr(deps, "\n");
            return;
        }
        try writeFlagFailure(alloc, deps, .workspace, args);
        try writeTopLevelUsage(command_catalog, deps, .workspace);
        return;
    }

    const message = output_contracts.workspaceErrorMessage(err) orelse "invalid arguments";
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"kind\":\"workspace\",\"error\":");
    try text_utils.writeJsonCompact(message, &out.writer);
    try out.writer.writeAll(",\"code\":");
    try text_utils.writeJsonCompact(@errorName(err), &out.writer);
    try out.writer.writeByte('}');
    try writeJsonLine(deps, out.writer.buffered());
}

fn writeWorkspaceIndeterminateError(
    alloc: Allocator,
    deps: RunDeps,
    args: []const [:0]const u8,
    reconciliation: workspace_commands.Reconciliation,
) !void {
    const message = switch (reconciliation) {
        .intended => "settings durability is uncertain; reloaded settings match the requested update",
        .previous => "settings durability is uncertain; reloaded settings match the previous state, so the update was not applied",
        .unconfirmed => "settings durability is uncertain; reloaded settings match neither the requested nor previous state",
    };
    if (!argsContainJson(.workspace, args)) {
        try writeStderr(deps, "fx workspace: ");
        try writeStderr(deps, message);
        try writeStderr(deps, "\n");
        return;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"kind\":\"workspace\",\"error\":");
    try text_utils.writeJsonCompact(message, &out.writer);
    try out.writer.writeAll(",\"code\":\"SettingsCommitIndeterminate\"}");
    try writeJsonLine(deps, out.writer.buffered());
}

fn argsContainJson(kind: TopLevelKind, args: []const [:0]const u8) bool {
    const docs = parsedOptions(kind) orelse return false;
    return cli_flags.hasJsonFlag(switch (kind) {
        .session, .config => .initDashOperands(docs, args),
        else => .init(docs, args),
    });
}

fn workflowLanguagePlaceholder() types.ConversationLanguage {
    return types.ConversationLanguage.default();
}

fn statusModes(registry: mode_registry.Registry, permission_mode: types.PermissionMode) ?output_contracts.StatusSnapshot.SessionModes {
    if (registry.modes.len == 0) return null;
    return .{ .current = registry.startingModeId(permission_mode), .all = registry.modes };
}

fn permissionModeForSnapshot(mode: anytype) types.PermissionMode {
    return switch (mode) {
        .ask => .ask,
        .auto => .auto,
        .yolo => .yolo,
    };
}

fn permissionRulesForSnapshot(alloc: Allocator, active_rules: anytype) !types.PermissionRuleSet {
    if (active_rules.rules.len == 0) return .{};
    const rules = try alloc.alloc(types.PermissionRule, active_rules.rules.len);
    for (active_rules.rules, 0..) |rule, i| {
        rules[i] = .{
            .permission = rule.permission,
            .pattern = rule.pattern,
            .action = switch (rule.action) {
                .allow => .allow,
                .ask => .ask,
                .deny => .deny,
            },
        };
    }
    return .{ .rules = rules };
}

fn modelDetails(
    alloc: Allocator,
    ids: []const []const u8,
    entries: []const model_catalog.ModelCatalogEntry,
    bundle: provider_set.Bundle,
    provider: model_provider.ProviderId,
) ![]const output_contracts.ModelDetail {
    if (entries.len == 0) return &.{};
    const details = try alloc.alloc(output_contracts.ModelDetail, ids.len);
    for (ids, details) |id, *detail| {
        const entry = for (entries) |candidate| {
            if (std.mem.eql(u8, candidate.id, id)) break candidate;
        } else null;
        const capabilities = model_capabilities.mergeCapabilities(
            bundle.fallbackModelCapabilities(id),
            if (entry) |found| model_catalog_metadata.fromCatalogEntry(found) else null,
        );
        detail.* = .{
            .name = if (entry) |found| found.name else null,
            .efforts = capabilities.reasoning_efforts,
            .fast = capabilities.supports_fast_mode,
            .ultrafast = model_capabilities.ultrafastSupported(capabilities, provider, id),
        };
    }
    return details;
}

fn modelListFailureMessage(alloc: Allocator, failure: model_catalog.Failure, provider: model_provider.ProviderId) Allocator.Error![]u8 {
    if (failure.category == .transport) {
        return alloc.print(
            "could not list models: couldn't connect to {s}; check your network connection or firewall",
            .{model_catalog.serviceName(provider)},
        );
    }
    return alloc.print("could not list models: {s}", .{catalogFailureDetail(failure)});
}

fn catalogFailureDetail(failure: model_catalog.Failure) []const u8 {
    return switch (failure.category) {
        .authentication => "AuthenticationRejected",
        .cancellation => "the request was cancelled",
        .malformed_response => "MalformedResponse",
        .resource_exhausted => "OutOfMemory",
        .rate_limited, .gateway_unavailable, .transport, .http_status, .runtime => "Unavailable",
    };
}

fn writeCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    if (format != .json) return err;
    const message = commandFailureMessage(err) orelse return err;
    return writeJsonCommandFailure(alloc, deps, kind, err, message);
}

fn writeJsonCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    err: anyerror,
    message: []const u8,
) !void {
    return writeJsonCommandFailureCode(
        alloc,
        deps,
        kind,
        @errorName(err),
        message,
    );
}

fn writeJsonCommandFailureCode(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    code: []const u8,
    message: []const u8,
) !void {
    const json = try (output_contracts.CommandFailureSnapshot{
        .kind = kind,
        .message = message,
        .code = code,
    }).renderJson(alloc);
    defer alloc.free(json);
    try writeJsonLine(deps, json);
}

fn sessionListStyle(deps: RunDeps) output_contracts.ListStyle {
    const styled = deps.write_stdout == &writeRealStdout and
        terminal_env.stdoutIsTerminal() and
        !terminal_env.colorDisabled();
    return .{
        .color = styled,
        .columns = if (styled) terminal_env.stdoutColumns() else null,
        .now_ms = io_mod.milliTimestamp(),
        .home = io_mod.homeDir(),
    };
}

fn writeSessionList(
    alloc: Allocator,
    deps: RunDeps,
    page: session_store.SessionListPage,
    opts: SessionListOptions,
) !RunResult {
    const next_cursor = if (page.has_more and page.summaries.items.len > 0)
        try formatSessionListCursor(
            alloc,
            page.summaries.items[page.summaries.items.len - 1],
        )
    else
        null;
    defer if (next_cursor) |cursor| alloc.free(cursor);

    const text = try (output_contracts.SessionListSnapshot{
        .sessions = page.summaries.items,
        .has_more = page.has_more,
        .next_cursor = next_cursor,
        .skipped_invalid = page.skipped_invalid,
        .all_workspaces = opts.scope == .all_workspaces,
        .style = sessionListStyle(deps),
    }).render(alloc, opts.format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, opts.format);
    return .handled_success;
}

fn writeSessionSummary(
    alloc: Allocator,
    deps: RunDeps,
    summary: session_store.SessionSummary,
    format: output_contracts.OutputFormat,
) !RunResult {
    const text = try (output_contracts.SessionSummarySnapshot{ .summary = summary }).render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return .handled_success;
}

fn writeSessionDetail(
    alloc: Allocator,
    deps: RunDeps,
    state: session_codec.DurableSessionState,
    format: output_contracts.OutputFormat,
    tail: ?usize,
    address: ?[]const u8,
) !RunResult {
    const text = try (output_contracts.SessionDetailSnapshot{ .state = state, .tail = tail, .address = address }).render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return .handled_success;
}

fn writeSessionRecovery(
    alloc: Allocator,
    deps: RunDeps,
    result: session_store.SessionRecoveryResult,
    format: output_contracts.OutputFormat,
) !RunResult {
    const text = try (output_contracts.SessionRecoverySnapshot{ .result = result }).render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return if (result.status == .recovered) .handled_success else .handled_failure;
}

fn writeSessionFork(
    alloc: Allocator,
    deps: RunDeps,
    result: session_store.SessionForkResult,
    format: output_contracts.OutputFormat,
) !RunResult {
    const text = try (output_contracts.SessionForkSnapshot{ .result = result }).render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return .handled_success;
}

fn runSessionList(alloc: Allocator, deps: RunDeps, opts: SessionListOptions) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), opts.format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    const scope: ?[]const u8 = switch (opts.scope) {
        .current_workspace => workspace_root,
        .all_workspaces => null,
    };
    var page = session_adapter.listPage(&store, alloc, scope, opts.continuation, opts.limit) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), opts.format);
        return .handled_failure;
    };
    defer page.deinit(alloc);
    return writeSessionList(alloc, deps, page, opts);
}

fn runLiveSessionList(alloc: Allocator, deps: RunDeps, opts: SessionListOptions) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), opts.format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    const scope: ?[]const u8 = switch (opts.scope) {
        .current_workspace => workspace_root,
        .all_workspaces => null,
    };
    var list = session_adapter.listLive(&store, alloc, scope) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), opts.format);
        return .handled_failure;
    };
    defer list.deinit();
    const text = try (output_contracts.LiveSessionListSnapshot{
        .sessions = list.sessions,
        .all_workspaces = opts.scope == .all_workspaces,
        .style = sessionListStyle(deps),
    }).render(alloc, opts.format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, opts.format);
    return .handled_success;
}

fn writeLivePagingError(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    flag: []const u8,
    format: output_contracts.OutputFormat,
) !void {
    const message = try alloc.print("--live lists every live session, so it takes no {s}", .{flag});
    defer alloc.free(message);
    if (format == .json) return writeJsonCommandFailure(alloc, deps, "sessions", error.InvalidLocalSurfaceArgs, message);
    try writeStderrLine(alloc, deps, "fx sessions: {s}\n", message);
    try writeTopLevelUsage(command_catalog, deps, .sessions);
}

const SessionConvertFlag = enum { json };
const session_convert_flag_ids = cli_flags.idTable(SessionConvertFlag, builtin_commands.sessions_convert_options);

fn parseSessionConvertArgs(args: []const [:0]const u8) !output_contracts.OutputFormat {
    var format: output_contracts.OutputFormat = .text;
    var parser: cli_flags.Parser = .init(builtin_commands.sessions_convert_options, args);
    while (parser.next() catch return error.InvalidLocalSurfaceArgs) |item| switch (item) {
        .positional => return error.InvalidLocalSurfaceArgs,
        .option => |match| switch (session_convert_flag_ids[match.index].?) {
            .json => format = .json,
        },
    };
    return format;
}

fn runSessionConvert(alloc: Allocator, deps: RunDeps, format: output_contracts.OutputFormat) !RunResult {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    var report = session_adapter.convertAll(&store, alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "sessions", session_adapter.commandError(err), format);
        return .handled_failure;
    };
    defer report.deinit(alloc);
    const skipped = try alloc.alloc(output_contracts.SessionConvertSnapshot.Skipped, report.skipped.items.len);
    defer alloc.free(skipped);
    for (report.skipped.items, skipped) |from, *to| to.* = .{ .id = from.id, .code = from.code, .reason = from.reason };
    const left_out = try alloc.alloc(output_contracts.SessionConvertSnapshot.LeftOut, report.left_out.items.len);
    defer alloc.free(left_out);
    var reasons = std.heap.ArenaAllocator.init(alloc);
    defer reasons.deinit();
    for (report.left_out.items, left_out) |from, *to| to.* = .{
        .id = from.id,
        .member = from.file.member,
        .file = from.file.file,
        .cause = @tagName(from.file.cause),
        .reason = try from.file.reason(reasons.allocator()),
        .bytes = from.file.bytes,
        .limit = session_adapter.ConvertReport.file_limit_bytes,
    };
    const kept = try alloc.alloc(output_contracts.SessionConvertSnapshot.Kept, report.kept_children.len);
    defer alloc.free(kept);
    for (report.kept_children, kept) |from, *to| to.* = .{ .id = from.id, .reason = from.reason };
    const snapshot: output_contracts.SessionConvertSnapshot = .{
        .converted = report.converted,
        .busy = report.busy,
        .unreadable = report.unreadable,
        .skipped = skipped,
        .left_out = left_out,
        .kept = kept,
    };
    const text = try snapshot.render(alloc, format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
    return if (skipped.len == 0) .handled_success else .handled_failure;
}

fn runSessionDetail(
    alloc: Allocator,
    deps: RunDeps,
    target: SessionDetailTarget,
    format: output_contracts.OutputFormat,
    tail: ?usize,
) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    switch (target) {
        .last => {
            const workspace_root = try io_mod.realpathAlloc(alloc, ".");
            defer alloc.free(workspace_root);
            var page = session_adapter.listPage(&store, alloc, workspace_root, null, 1) catch |err| {
                try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), format);
                return .handled_failure;
            };
            defer page.deinit(alloc);
            if (page.summaries.items.len == 0) {
                try writeLookupFailure(alloc, deps, "session", session_adapter.noLatestError(&store, alloc), format);
                return .handled_failure;
            }
            if (tail == null) return writeSessionSummary(alloc, deps, page.summaries.items[0], format);
            return writeRootDetail(alloc, deps, &store, page.summaries.items[0].id, format, tail);
        },
        .current => {
            const identity: child_env.Identity = .{
                .session_id = io_mod.getenv(child_env.session_id_name),
                .agent = io_mod.getenv(child_env.agent_name),
            };
            const named = child_env.sessionTarget(alloc, identity) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidSessionId => {
                    try writeLookupFailure(alloc, deps, "session", err, format);
                    return .handled_failure;
                },
            };
            const id = named orelse {
                try writeLookupFailure(alloc, deps, "session", error.NotInFxSession, format);
                return .handled_failure;
            };
            defer alloc.free(id);
            return writeTargetDetail(alloc, deps, &store, id, format, tail);
        },
        .id => |id| return writeTargetDetail(alloc, deps, &store, id, format, tail),
    }
}

fn writeTargetDetail(
    alloc: Allocator,
    deps: RunDeps,
    store: *session_adapter.Store,
    id: []const u8,
    format: output_contracts.OutputFormat,
    tail: ?usize,
) !RunResult {
    const parsed = session_adapter.parseSessionTarget(id) catch |err| {
        try writeLookupFailure(alloc, deps, "session", err, format);
        return .handled_failure;
    };
    switch (parsed) {
        .session => return writeRootDetail(alloc, deps, store, id, format, tail),
        .agent => |address| return writeAgentDetail(alloc, deps, store, id, address, format, tail),
        .invalid => |problem| {
            try writeAgentAddressInvalid(alloc, deps, id, problem, format);
            return .handled_failure;
        },
    }
}

fn writeRootDetail(
    alloc: Allocator,
    deps: RunDeps,
    store: *session_adapter.Store,
    id: []const u8,
    format: output_contracts.OutputFormat,
    tail: ?usize,
) !RunResult {
    var resumed = session_adapter.readSession(store, alloc, id) catch |err| {
        try writeSessionDetailFailure(alloc, deps, id, session_adapter.commandError(err), store.problem.text(), format);
        return .handled_failure;
    };
    defer resumed.deinit(alloc);
    return writeSessionDetail(alloc, deps, resumed.state, format, tail, null);
}

fn writeAgentDetail(
    alloc: Allocator,
    deps: RunDeps,
    store: *session_adapter.Store,
    target: []const u8,
    address: session_adapter.AgentAddress,
    format: output_contracts.OutputFormat,
    tail: ?usize,
) !RunResult {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const lookup = session_adapter.resolveAgent(store, arena.allocator(), address) catch |err| {
        try writeSessionDetailFailure(alloc, deps, target, session_adapter.commandError(err), store.problem.text(), format);
        return .handled_failure;
    };
    const child_id = switch (lookup) {
        .found => |id| id,
        .missing => |missing| {
            try writeAgentMissing(alloc, deps, missing.parent, missing.name, missing.names, format);
            return .handled_failure;
        },
    };
    var resumed = session_adapter.readChild(store, alloc, child_id) catch |err| {
        try writeSessionDetailFailure(alloc, deps, target, session_adapter.commandError(err), store.problem.text(), format);
        return .handled_failure;
    };
    defer resumed.deinit(alloc);
    return writeSessionDetail(alloc, deps, resumed.state, format, tail, target);
}

fn writeAgentAddressInvalid(
    alloc: Allocator,
    deps: RunDeps,
    text: []const u8,
    problem: session_adapter.AddressProblem,
    format: output_contracts.OutputFormat,
) !void {
    var message: std.Io.Writer.Allocating = .init(alloc);
    defer message.deinit();
    try problem.describe(&message.writer, text);
    if (format == .json) return writeJsonCommandFailureCode(alloc, deps, "session", "InvalidAgentAddress", message.written());
    try writeStderrLine(alloc, deps, "fx session: {s}\n", message.written());
}

fn writeAgentMissing(
    alloc: Allocator,
    deps: RunDeps,
    parent: []const u8,
    name: []const u8,
    names: []const []const u8,
    format: output_contracts.OutputFormat,
) !void {
    var message: std.Io.Writer.Allocating = .init(alloc);
    defer message.deinit();
    try message.writer.print("session {s} has no agent named {s}; ", .{ parent, name });
    if (names.len == 0) {
        try message.writer.writeAll("it has no agents");
    } else {
        try message.writer.writeAll("its agents: ");
        for (names, 0..) |known, i| {
            if (i > 0) try message.writer.writeAll(", ");
            try message.writer.writeAll(known);
        }
    }
    if (format == .json) return writeJsonCommandFailureCode(alloc, deps, "session", "AgentNotFound", message.written());
    try writeStderrLine(alloc, deps, "fx session: {s}\n", message.written());
}

fn runSessionRecovery(alloc: Allocator, deps: RunDeps, recovery: SessionRecoveryOptions) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), recovery.format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    var recovered = session_adapter.recover(&store, alloc, recovery.session_id) catch |err| {
        const failure = session_adapter.commandError(err);
        if (failure == error.DurablePathUnsafe and store.problem.len > 0) {
            try writeRecoveryUnsafe(alloc, deps, recovery.session_id, store.problem.text(), recovery.format);
            return .handled_failure;
        }
        try writeLookupFailure(alloc, deps, "session", failure, recovery.format);
        return .handled_failure;
    };
    defer recovered.deinit(alloc);
    const source_id = try alloc.dupe(u8, recovery.session_id);
    const recovered_id = alloc.dupe(u8, recovered.id) catch |err| {
        alloc.free(source_id);
        return err;
    };
    var result: session_store.SessionRecoveryResult = .{
        .source_session_id = source_id,
        .recovered_session_id = recovered_id,
        .history_len = recovered.history_len,
        .status = if (recovered.files_complete) .recovered else .recovered_with_unverified_artifacts,
        .permission_rules_dropped = recovered.permission_rules_dropped,
    };
    defer result.deinit(alloc);
    return writeSessionRecovery(alloc, deps, result, recovery.format);
}

fn writeRecoveryUnsafe(
    alloc: Allocator,
    deps: RunDeps,
    session_id: []const u8,
    reason: []const u8,
    format: output_contracts.OutputFormat,
) !void {
    const message = try alloc.print("session {s} can't be recovered safely: {s}", .{ session_id, reason });
    defer alloc.free(message);
    if (format == .json) return writeJsonCommandFailure(alloc, deps, "session", error.DurablePathUnsafe, message);
    try writeSessionReasonLine(alloc, deps, message);
}

fn runSessionFork(alloc: Allocator, deps: RunDeps, fork: SessionForkOptions) !RunResult {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), fork.format);
        return .handled_failure;
    };
    defer store.deinit(alloc);
    const source_id = (try resolveForkSource(alloc, deps, &store, fork.target, fork.format)) orelse return .handled_failure;
    defer alloc.free(source_id);
    var forked = session_adapter.forkSession(&store, alloc, source_id) catch |err| {
        try writeSessionDetailFailure(alloc, deps, source_id, session_adapter.commandError(err), store.problem.text(), fork.format);
        return .handled_failure;
    };
    defer forked.deinit(alloc);
    return writeSessionFork(alloc, deps, .{
        .source_session_id = source_id,
        .fork_session_id = forked.id,
        .workspace_root = forked.workspace_root,
        .history_len = forked.history_len,
        .copied_agents = forked.copied_agents,
        .files_complete = forked.files_complete,
    }, fork.format);
}

fn resolveForkSource(
    alloc: Allocator,
    deps: RunDeps,
    store: *session_adapter.Store,
    target: SessionForkTarget,
    format: output_contracts.OutputFormat,
) !?[]u8 {
    switch (target) {
        .id => |id| return try alloc.dupe(u8, id),
        .last => {
            const workspace_root = try io_mod.realpathAlloc(alloc, ".");
            defer alloc.free(workspace_root);
            var page = session_adapter.listPage(store, alloc, workspace_root, null, 1) catch |err| {
                try writeLookupFailure(alloc, deps, "session", session_adapter.commandError(err), format);
                return null;
            };
            defer page.deinit(alloc);
            if (page.summaries.items.len == 0) {
                try writeLookupFailure(alloc, deps, "session", session_adapter.noLatestError(store, alloc), format);
                return null;
            }
            return try alloc.dupe(u8, page.summaries.items[0].id);
        },
    }
}

fn writeLookupFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    if (format == .json) {
        return writeCommandFailure(alloc, deps, kind, err, format);
    }

    switch (err) {
        error.NoSavedSessions => {
            try writeStderr(deps, "fx session: no saved sessions for this workspace\n");
        },
        error.NoReadableSessions => {
            try writeStderr(deps, "fx session: saved sessions are unreadable; run `fx doctor` for recovery guidance\n");
        },
        error.SessionNotFound => {
            try writeStderr(deps, "fx session: record not found\n");
        },
        error.InvalidSessionFormat => {
            try writeStderr(
                deps,
                "fx session: record is corrupt; run `fx doctor` for recovery guidance\n",
            );
        },
        error.UnsupportedSessionSchema => {
            try writeStderr(
                deps,
                "fx session: record uses an unsupported session version\n",
            );
        },
        error.InvalidSessionId => {
            try writeStderr(deps, "fx session: invalid session id\n");
        },
        error.NotInFxSession => {
            try writeStderr(deps, "fx session: " ++ not_in_fx_session_message ++ "\n");
        },
        error.SessionRecoveryNotNeeded => {
            try writeStderr(
                deps,
                "fx session: recovery was refused because the session has a valid commit boundary; resume it normally\n",
            );
        },
        error.SessionRecoveryBoundaryInvalid => {
            try writeStderr(
                deps,
                "fx session: no exact trustworthy recovery boundary was found; the source was left unchanged\n",
            );
        },
        error.SessionBusy => {
            try writeStderr(
                deps,
                "fx session: session is busy or the filesystem cannot provide the required lock\n",
            );
        },
        error.DurablePathUnsafe => {
            try writeStderr(
                deps,
                "fx session: durable session storage is unsafe or does not support required private permissions\n",
            );
        },
        error.SessionStoreUnavailable => {
            try writeStderr(deps, "fx session: durable session store is unavailable\n");
        },
        error.HomeNotSet => {
            try writeStderr(deps, "fx ");
            try writeStderr(deps, kind);
            try writeStderr(deps, ": " ++ io_mod.no_home_dir_reason ++ "\n");
        },
        else => return err,
    }
}

fn writeSessionDetailFailure(
    alloc: Allocator,
    deps: RunDeps,
    session_id: []const u8,
    err: anyerror,
    reason: []const u8,
    format: output_contracts.OutputFormat,
) !void {
    const message = switch (err) {
        error.InvalidSessionFormat => if (reason.len > 0) try alloc.print(
            "session {s} can't be read: {s}; run `fx doctor`",
            .{ session_id, reason },
        ) else try alloc.print(
            "session {s} is corrupt; run `fx session recover {s}`",
            .{ session_id, session_id },
        ),
        error.UnsupportedSessionSchema => try alloc.print(
            "session {s} uses an unsupported session version",
            .{session_id},
        ),
        error.DurablePathUnsafe => if (reason.len > 0) try alloc.print(
            "session {s} can't be read safely: {s}",
            .{ session_id, reason },
        ) else return writeLookupFailure(alloc, deps, "session", err, format),
        else => return writeLookupFailure(
            alloc,
            deps,
            "session",
            err,
            format,
        ),
    };
    defer alloc.free(message);
    if (format == .json) {
        return writeJsonCommandFailure(
            alloc,
            deps,
            "session",
            err,
            message,
        );
    }
    try writeSessionReasonLine(alloc, deps, message);
}

fn writeSessionReasonLine(alloc: Allocator, deps: RunDeps, message: []const u8) !void {
    const line = try alloc.print("fx session: {f}\n", .{text_utils.terminalSafeTextLine(message)});
    defer alloc.free(line);
    try writeStderr(deps, line);
}

fn commandFailureMessage(err: anyerror) ?[]const u8 {
    if (lookupFailureMessage(err)) |message| return message;
    return switch (err) {
        error.InvalidLocalSurfaceArgs,
        error.InvalidUsageArgs,
        error.InvalidSessionDetailArgs,
        error.InvalidSessionMigrationArgs,
        error.InvalidSessionRecoveryArgs,
        error.InvalidSessionForkArgs,
        error.InvalidResumeArgs,
        error.InvalidUpgradeArgs,
        error.InvalidConfigArgs,
        error.InvalidSlackArguments,
        => "invalid arguments",
        error.UnknownConfigSetting => "unknown setting",
        error.WorkspaceConfigWrite => workspace_write_message,
        else => null,
    };
}

const not_in_fx_session_message = "FX_SESSION_ID is not set, so this command does not run in an fx session; use fx session last or fx session <id>";

fn lookupFailureMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.NoSavedSessions => "no saved sessions for this workspace",
        error.NoReadableSessions => "saved sessions are unreadable; run `fx doctor` for recovery guidance",
        error.SessionNotFound => "record not found",
        error.InvalidSessionFormat => "record is corrupt; run `fx doctor` for recovery guidance",
        error.UnsupportedSessionSchema => "record uses an unsupported session version",
        error.InvalidSessionId => "invalid session id",
        error.NotInFxSession => not_in_fx_session_message,
        error.SessionRecoveryNotNeeded => "recovery was refused because the session has a valid commit boundary; resume it normally",
        error.SessionRecoveryBoundaryInvalid => "no exact trustworthy recovery boundary was found; the source was left unchanged",
        error.SessionBusy => "session is busy or the filesystem cannot provide the required lock",
        error.SessionPathUnsafe,
        error.DurablePathUnsafe,
        error.PrivateStatePermissionsUnsupported,
        => "durable session storage is unsafe or does not support required private permissions",
        error.SessionStoreUnavailable => "durable session store is unavailable",
        error.HomeNotSet => io_mod.no_home_dir_reason,
        else => null,
    };
}

fn workflowConfig(cfg: Config) @import("cli_ask.zig").Config {
    return .{
        .auth_mode = cfg.auth_mode,
        .command_usage = command_specs.topLevelUsage(cfg.command_catalog, .ask),
        .default_model = cfg.default_model,
        .default_agent_step_limit = cfg.default_agent_step_limit,
        .gateway_retry_count = cfg.gateway_retry_count,
        .gateway_chat_url = cfg.gateway_provider.chat_url.resolve(cfg.gateway_chat_url),
        .gateway_models_path = cfg.models_path,
        .gateway_provider = cfg.gateway_provider,
        .provider_set = cfg.provider_set,
        .process_provider = cfg.process_provider,
        .secret_store = cfg.secret_store,
        .prompt_policy = cfg.prompt_policy,
        .skill_root_policy = cfg.skill_root_policy,
        .ignored_list_entries = cfg.ignored_list_entries,
        .max_list_entries = cfg.max_list_entries,
        .max_read_file_bytes = cfg.max_read_file_bytes,
        .max_read_file_lines = cfg.max_read_file_lines,
        .max_read_file_line_len = cfg.max_read_file_line_len,
        .max_command_output_bytes = cfg.max_command_output_bytes,
        .max_tool_result_bytes = cfg.max_tool_result_bytes,
        .max_history_turns = cfg.max_history_turns,
        .mode_registry = cfg.mode_registry,
        .load_mcp_host = cfg.load_mcp_host,
    };
}

fn workflowConfigWithLaunchModifiers(
    cfg: Config,
    modifiers: LaunchModifiers,
) @import("cli_ask.zig").Config {
    var result = workflowConfig(cfg);
    result.context_limit_overrides = modifiers.context_limit_overrides;
    result.tool_placement_overrides = modifiers.tool_placement_overrides;
    result.additional_directories = modifiers.additional_directories;
    result.saved_directories_suppressed = modifiers.saved_directories_suppressed;
    return result;
}

fn commandSupportsWorkspaceModifiers(command: Command) bool {
    return switch (command) {
        .interactive, .ask, .acp, .pr, .issue, .resume_session => true,
        else => false,
    };
}

fn writeWorkspaceModifierUsage(deps: RunDeps) !void {
    try writeStderr(
        deps,
        "fx: --add-dir and --no-additional-dirs are only supported for interactive, resume, ask, ACP, PR, and issue launches\n",
    );
}

fn writeModelModifierUsage(alloc: Allocator, deps: RunDeps, command: Command, modifiers: LaunchModifiers) !void {
    const example = firstAgentRunFlag(modifiers);
    const routing = modifiers.provider_order_override != null or modifiers.provider_strict_override != null;
    const target: ?[]const u8 = switch (command) {
        .ask => "ask",
        .pr => "pr",
        .issue => "issue",
        .acp => if (routing) null else "acp",
        else => null,
    };
    const message = if (target) |name|
        try alloc.print("fx: put agent-run flags after the command, as in fx {s} {s}\n", .{ name, example })
    else
        try alloc.print("fx: agent-run flags such as {s} apply to a session and to fx ask, fx pr, fx issue, and fx acp\n", .{example[0 .. std.mem.findScalar(u8, example, ' ') orelse example.len]});
    defer alloc.free(message);
    try writeStderr(deps, message);
}

fn firstAgentRunFlag(modifiers: LaunchModifiers) []const u8 {
    if (modifiers.permission_override != null) return "--permission-mode <mode>";
    if (modifiers.provider_override != null) return "--provider <name>";
    if (modifiers.model_override != null) return "--model <id>";
    if (modifiers.effort_override != null) return "--effort <level>";
    if (modifiers.fast_override) |fast| return if (fast) "--fast" else "--no-fast";
    if (modifiers.ultrafast_override) |ultrafast| return if (ultrafast) "--ultrafast" else "--no-ultrafast";
    if (modifiers.provider_order_override != null) return "--provider-order <a,b,...>";
    return if (modifiers.provider_strict_override == true) "--provider-strict" else "--no-provider-strict";
}

fn globalLaunchErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.MissingAddDirectoryValue => "--add-dir requires a directory path",
        error.MissingModelValue => "--model requires a model id",
        error.MissingProfileValue => "--profile requires a profile name",
        error.InvalidProfileName => "--profile names use lowercase letters, digits, '-', or '_'",
        error.InvalidInstancesValue => "--instances takes a whole number of at least 1",
        error.InvalidEffortValue => "--effort value is not a valid reasoning effort",
        error.InvalidProviderValue => "--provider accepts " ++ provider_catalog.provider_name_list ++ ", or a configured provider name",
        error.InvalidProviderOrderValue => "--provider-order accepts comma-separated provider slugs (letters, digits, '-')",
        error.InvalidPermissionModeValue => "--permission-mode accepts ask, auto, or full-access",
        error.InvalidToolPlacementOverride => "--tool-placement takes <tool>=toolbox or <tool>=direct",
        error.UnknownToolPlacementTool => "--tool-placement names a built-in tool that can move: " ++ config_runtime.tool_placement.movable_list,
        error.InvalidToolPlacementValue => "--tool-placement puts a tool in toolbox or direct",
        else => null,
    };
}

const AcpFlag = enum { permission_mode, ask, auto, full_access, yolo, provider, model, effort, fast, no_fast, ultrafast, no_ultrafast, log_file };
const acp_flag_ids = cli_flags.idTable(AcpFlag, builtin_commands.acp_options);

fn parseAcpArgs(alloc: Allocator, args: []const [:0]const u8, bad: *?BadAgentValue) !AcpOptions {
    var opts = AcpOptions{};
    errdefer opts.deinit(alloc);
    var parser: cli_flags.Parser = .init(builtin_commands.acp_options, args);
    while (parser.next() catch return error.InvalidAcpArgs) |item| switch (item) {
        .positional => return error.InvalidAcpArgs,
        .option => |match| {
            const id = acp_flag_ids[match.index].?;
            if (agent_run_flags.fromId(id)) |flag| {
                try applyAgentFlag(alloc, &opts.agent, flag, builtin_commands.acp_options, match, bad);
                continue;
            }
            switch (id) {
                .log_file => opts.log_file = match.value.?,
                else => unreachable,
            }
        },
    };
    return opts;
}

fn runConfigSchema(alloc: Allocator, deps: RunDeps, opts: cli_config.Options) !RunResult {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try settings_schema.write(&out.writer, if (opts.project) .project else .profile);
    try writeStdout(deps, out.written());
    return .handled_success;
}

fn runConfig(alloc: Allocator, cfg: Config, deps: RunDeps, opts: cli_config.Options) !RunResult {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    var paths = try config_runtime.discoverPaths(alloc, workspace_root);
    defer paths.deinit(alloc);

    var failed_file: ?[]const u8 = null;
    var loaded = cli_config.load(alloc, paths, workspace_root, opts.scope, &failed_file) catch |err| {
        const file = failed_file orelse return err;
        const message = try alloc.print("{s} {s}", .{ file, cli_config.loadFailureReason(err) });
        defer alloc.free(message);
        if (opts.format == .json) {
            try writeJsonCommandFailure(alloc, deps, "config", err, message);
        } else {
            try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
        }
        return .handled_failure;
    };
    defer loaded.deinit(alloc);

    var resolved_arena: std.heap.ArenaAllocator = .init(alloc);
    defer resolved_arena.deinit();
    const shown: []const settings_entries.Entry = if (opts.scope == .all and opts.key != null)
        resolvedConfigEntries(alloc, resolved_arena.allocator(), cfg, deps, opts.format, workspace_root, loaded.entries.items) catch |err| blk: {
            debug_trace.logf("config", "resolving settings failed err={s}; showing file values", .{@errorName(err)});
            break :blk loaded.entries.items;
        }
    else
        loaded.entries.items;

    const matches: ?[]settings_entries.Entry = if (opts.key) |key|
        try cli_config.lookupEntries(alloc, shown, key)
    else
        null;
    defer if (matches) |found| alloc.free(found);
    const entries = matches orelse shown;
    const snapshot: output_contracts.ConfigSnapshot = .{
        .entries = entries,
        .unknown = if (opts.key == null) loaded.unknown else &.{},
        .workspace_root = workspace_root,
        .show_origin = opts.show_origin,
        .value_only = opts.key != null and entries.len == 1 and cli_config.sameEntryKey(entries[0].key, opts.key.?),
    };
    if (opts.format == .text) {
        for (snapshot.unknown) |unknown| {
            const message = try settings_messages.formatUnknownSetting(alloc, unknown.key, unknown.file);
            defer alloc.free(message);
            try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
        }
    }

    if (opts.format == .json and opts.key != null and entries.len == 0) {
        const message = try alloc.print("{s} isn't set", .{opts.key.?});
        defer alloc.free(message);
        try writeJsonCommandFailureCode(alloc, deps, "config", "ConfigKeyNotSet", message);
        return .handled_failure;
    }
    const text = try snapshot.render(alloc, opts.format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, opts.format);
    return if (opts.key != null and entries.len == 0) .handled_failure else .handled_success;
}

fn resolvedConfigEntries(
    alloc: Allocator,
    arena: Allocator,
    cfg: Config,
    deps: RunDeps,
    format: output_contracts.OutputFormat,
    workspace_root: []const u8,
    set: []const settings_entries.Entry,
) ![]settings_entries.Entry {
    var detailed = try config_runtime.loadMergedSettingsDetailed(alloc, workspace_root);
    defer detailed.deinit(alloc);
    if (format == .text) try writeConfigDiagnostics(alloc, deps, detailed.diagnostics);
    var state = startup_state.StartupState{ .agent_step_limit = cfg.default_agent_step_limit };
    defer state.deinit(alloc);
    state.model_source = detailed.model_source orelse .compiled_default;
    try startup_state.resolveSettings(alloc, &state, &detailed);
    const selection = try config_runtime.selectProviderModel(cfg.default_model, &detailed.settings, null, config_runtime.modelEnvOverride());
    const entries = try cli_config.effectiveEntries(arena, &state, selection.provider, set);
    for (entries) |*entry| entry.value = try dupeJsonValue(arena, entry.value);
    return entries;
}

fn dupeJsonValue(arena: Allocator, value: std.json.Value) !std.json.Value {
    return switch (value) {
        .string => |text| .{ .string = try arena.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try arena.dupe(u8, text) },
        .array => |array| blk: {
            var copy: std.json.Array = .init(arena);
            for (array.items) |item| try copy.append(try dupeJsonValue(arena, item));
            break :blk .{ .array = copy };
        },
        else => value,
    };
}

const workspace_write_message = "preferences apply to every workspace, so set and unset don't take --workspace";

fn runConfigWrite(alloc: Allocator, deps: RunDeps, opts: cli_config.Options) !RunResult {
    var problem: cli_config.WriteProblem = .none;
    const planned = cli_config.change(opts, &problem) catch |err| {
        const message = try cli_config.formatWriteProblem(alloc, opts.key.?, opts.value, problem, "fx config");
        defer alloc.free(message);
        if (opts.format == .json) {
            try writeJsonCommandFailure(alloc, deps, "config", err, message);
        } else {
            try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
        }
        return usage_failure;
    };
    if (try cli_config.checkThemeValue(alloc, planned.patch)) |message| {
        defer alloc.free(message);
        if (opts.format == .json) {
            try writeJsonCommandFailure(alloc, deps, "config", error.InvalidConfigValue, message);
        } else {
            try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
        }
        return usage_failure;
    }

    var outcome = config_runtime.setUserPreferences(alloc, planned.patch) catch |err| {
        const message = try alloc.print("failed to save {s}/settings.json: {s}", .{ profile_paths.displayRoot(), cli_config.saveFailureReason(err) });
        defer alloc.free(message);
        if (opts.format == .json) {
            try writeJsonCommandFailure(alloc, deps, "config", err, message);
        } else {
            try writeStderrLine(alloc, deps, "fx config: {s}\n", message);
        }
        return .handled_failure;
    };
    defer outcome.deinit(alloc);

    const snapshot: output_contracts.ConfigChangeSnapshot = .{
        .unset = opts.action == .unset,
        .key = opts.key.?,
        .value = planned.value,
        .changed = outcome == .committed,
    };
    const text = try snapshot.render(alloc, opts.format);
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, opts.format);
    return .handled_success;
}

fn writeStderrLine(alloc: Allocator, deps: RunDeps, comptime format: []const u8, value: []const u8) !void {
    const line = try alloc.print(format, .{value});
    defer alloc.free(line);
    try writeStderr(deps, line);
}

fn modelsListArgs(rest: []const [:0]const u8) []const [:0]const u8 {
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "ls")) return rest[1..];
    return rest;
}

fn parseLocalSurfaceArgs(args: []const [:0]const u8) !LocalSurfaceOptions {
    var options = LocalSurfaceOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.json_only_options, args);
    while (parser.next() catch return error.InvalidLocalSurfaceArgs) |item| switch (item) {
        .positional => return error.InvalidLocalSurfaceArgs,
        .option => options.format = .json,
    };
    return options;
}

const DoctorOptions = struct {
    format: output_contracts.OutputFormat = .text,
    fix: bool = false,
    deep: bool = false,
};
const DoctorFlag = enum { json, fix, deep };
const doctor_flag_ids = cli_flags.idTable(DoctorFlag, builtin_commands.doctor_options);

fn parseDoctorArgs(args: []const [:0]const u8) !DoctorOptions {
    var options = DoctorOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.doctor_options, args);
    while (parser.next() catch return error.InvalidLocalSurfaceArgs) |item| switch (item) {
        .positional => return error.InvalidLocalSurfaceArgs,
        .option => |match| switch (doctor_flag_ids[match.index].?) {
            .json => options.format = .json,
            .fix => options.fix = true,
            .deep => options.deep = true,
        },
    };
    return options;
}

const DoctorProbes = struct {
    deadline: i64,
    limit_ms: i64,
    catalog: ?*doctor_probes.CatalogProbe = null,
    processes: std.ArrayList(*doctor_probes.ProcessProbe) = .empty,
    server_children: usize = 0,
    servers: doctor_probes.ServerChecks = .{},
    gh: ?*doctor_probes.ProcessProbe = null,
    waiters: std.Io.Group = .init,
    mcp_statuses: []const mcp_runtime.Status = &.{},
    mcp_checked: bool = false,
    hangup_watch: *StdoutHangupWatch,

    fn start(self: *DoctorProbes, cfg: Config, deps: RunDeps, snapshot: *const doctor_runtime.Snapshot, workspace_root: []const u8) !void {
        const probe_alloc = std.heap.c_allocator;
        if (snapshot.auth.missingHelp(.cli) == null and !snapshot.auth.expired and snapshot.model.len > 0 and snapshot.provider != .configured) {
            try self.startCatalog(cfg, deps, snapshot.model);
        }
        if (cfg.load_mcp_host) |load| {
            const doctor_host = load(probe_alloc, workspace_root, cfg.tool_set.registry, .{}) catch |err| blk: {
                debug_trace.logf("doctor", "MCP server checks skipped: host failed to load err={s}", .{@errorName(err)});
                break :blk null;
            };
            if (doctor_host) |loaded_host| {
                self.mcp_statuses = try loaded_host.runtime.statuses(probe_alloc);
                const exe_path = try self_exe.pathForReexec(probe_alloc);
                defer self.server_children = self.processes.items.len;
                self.servers = try doctor_probes.startServerChildren(probe_alloc, &self.waiters, &self.processes, self.mcp_statuses, exe_path, self.deadline, self.limit_ms, doctor_probes.serverCap(), &self.hangup_watch.hung_up);
                self.mcp_checked = true;
            }
        }
        if (snapshot.in_git_repository and !builtin.is_test) {
            self.gh = try doctor_probes.startGh(probe_alloc, &self.waiters, &self.processes, &self.hangup_watch.hung_up);
        }
    }

    fn startCatalog(self: *DoctorProbes, cfg: Config, deps: RunDeps, model: []const u8) !void {
        const probe_alloc = std.heap.c_allocator;
        const startup = try probe_alloc.create(startup_state.StartupState);
        var sign_in_transport = self.hangup_watch.signInTransport(cfg.gateway_provider.oauth_transport);
        startup.* = (if (cfg.auth_mode == .host_managed)
            deps.load_catalog_startup_state_with_auth_mode(probe_alloc, cfg.secret_store, cfg.default_model, cfg.default_agent_step_limit, cfg.auth_mode, null, null)
        else
            deps.load_startup_state(probe_alloc, sign_in_transport.provider(), cfg.secret_store, cfg.default_model, cfg.default_agent_step_limit)) catch |err| {
            if (self.hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
            debug_trace.logf("doctor", "provider check skipped: startup state failed err={s}", .{@errorName(err)});
            return;
        };
        if (self.hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
        var available = cfg.provider_set;
        available.definitions = startup.configured_providers.definitions;
        const catalog = available.select(startup.provider).cli_model_catalog orelse return;
        const probe = try probe_alloc.create(doctor_probes.CatalogProbe);
        probe.* = .{
            .provider = catalog,
            .access = startup.modelCatalogAccess(),
            .endpoint = cfg.models_path,
            .model = try probe_alloc.dupe(u8, model),
        };
        probe.start();
        self.catalog = probe;
    }

    fn wait(self: *DoctorProbes) ?std.posix.SIG {
        return doctor_probes.wait(self.deadline, self.catalog, self.processes.items, &self.waiters, &self.servers, &self.hangup_watch.hung_up);
    }

    fn writeWaitNotice(self: *const DoctorProbes, alloc: Allocator, progress: *DoctorProgress, provider: model_provider.ProviderId, deadline_ms: i64) !void {
        if (!progress.enabled) return;
        var servers: usize = 0;
        for (self.processes.items[0..self.server_children]) |probe| {
            if (!probe.not_started and probe.spawn_error == null) servers += 1;
        }
        const gh_started = if (self.gh) |gh| gh.spawn_error == null else false;
        const notice = try doctor_probes.waitNotice(alloc, .{
            .provider = if (self.catalog != null) provider else null,
            .mcp_servers = servers,
            .gh = if (gh_started) .checking else .not_checked,
        }, deadline_ms) orelse return;
        defer alloc.free(notice);
        progress.line(notice);
    }

    fn checks(
        self: *const DoctorProbes,
        alloc: Allocator,
        provider: model_provider.ProviderId,
        deadline_ms: i64,
        out: *std.ArrayList(doctor_runtime.Check),
        results: *std.ArrayList(output_contracts.McpServerResult),
    ) !void {
        if (self.catalog) |probe| try doctor_probes.catalogChecks(out, alloc, probe, provider, deadline_ms);
        try doctor_probes.serverStatusChecks(out, alloc, self.mcp_statuses);
        try doctor_probes.serverChildChecks(out, results, alloc, self.processes.items[0..self.server_children], deadline_ms);
        try doctor_probes.ghCheck(out, alloc, self.gh, deadline_ms);
    }
};

const LogoutWaitLine = struct {
    deps: RunDeps,
    text: []const u8,

    const request_s = oauth_transport.default_request_timeout_ms / std.time.ms_per_s;
    const codex = std.fmt.comptimePrint("revoking the Codex login at OpenAI (up to {d} s)...\n", .{request_s});
    const grok = std.fmt.comptimePrint("revoking the Grok login at xAI (up to {d} s)...\n", .{request_s});
    const google = std.fmt.comptimePrint("disconnecting your Google Account (up to {d} s)...\n", .{request_s});
    const fx_login = std.fmt.comptimePrint("revoking the fx login at Vercel (up to {d} s)...\n", .{3 * request_s});

    const codex_kept = std.fmt.comptimePrint("revoking earlier Codex sign-outs at OpenAI (up to {d} s each)...\n", .{request_s});
    const grok_kept = std.fmt.comptimePrint("revoking earlier Grok sign-outs at xAI (up to {d} s each)...\n", .{request_s});
    const google_kept = std.fmt.comptimePrint("revoking earlier Google sign-outs (up to {d} s each)...\n", .{request_s});
    const fx_login_kept = std.fmt.comptimePrint("revoking earlier fx sign-outs at Vercel (up to {d} s each)...\n", .{3 * request_s});
    const mcp_kept = std.fmt.comptimePrint("revoking earlier MCP sign-outs at their servers (up to {d} s each)...\n", .{request_s});

    fn notice(self: *const LogoutWaitLine) ?oauth.BeforeRevocation {
        if (builtin.is_test or !stderrIsTerminal()) return null;
        return .{ .context = self, .run = write };
    }

    fn write(context: *const anyopaque) void {
        const self: *const LogoutWaitLine = @ptrCast(@alignCast(context));
        writeStderr(self.deps, self.text) catch |err| {
            debug_trace.logf("auth", "logout wait line not written err={s}", .{@errorName(err)});
        };
    }
};

fn failIfLoginTerminalHungUp() error{TerminalHungUp}!void {
    try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
}

fn retryKeptSignOuts(alloc: Allocator, cfg: Config, deps: RunDeps, provider: model_provider.ProviderId) void {
    const transport = cfg.gateway_provider.oauth_transport;
    switch (provider) {
        .codex => {
            const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.codex_kept };
            writeDroppedKeptSignOuts(alloc, deps, "Codex", chatgpt_oauth.retryKeptSignOuts(alloc, transport, wait_line.notice()));
        },
        .grok => {
            const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.grok_kept };
            writeDroppedKeptSignOuts(alloc, deps, "Grok", grok_oauth.retryKeptSignOuts(alloc, transport, wait_line.notice()));
        },
        .google => {
            const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.google_kept };
            writeDroppedKeptSignOuts(alloc, deps, "Google", google_oauth.retryKeptSignOuts(alloc, transport, wait_line.notice()));
        },
        .gateway => {
            const wait_line: LogoutWaitLine = .{ .deps = deps, .text = LogoutWaitLine.fx_login_kept };
            writeDroppedKeptSignOuts(alloc, deps, "Vercel", login_flow.retryKeptSignOuts(alloc, transport, wait_line.notice()));
        },
        else => {},
    }
}

fn writeDroppedKeptSignOuts(alloc: Allocator, deps: RunDeps, provider: []const u8, outcome: pending_revocation.RetryOutcome) void {
    if (outcome.dropped == 0) return;
    const notice: pending_revocation.DroppedNotice = .{ .count = outcome.dropped, .provider = provider };
    const line = alloc.print("fx: {f}\n", .{notice}) catch |err| {
        debug_trace.logf("auth", "dropped kept sign-outs not reported provider={s} count={d} err={s}", .{ provider, outcome.dropped, @errorName(err) });
        return;
    };
    defer alloc.free(line);
    writeStderr(deps, line) catch |err| {
        debug_trace.logf("auth", "dropped kept sign-outs not reported provider={s} count={d} err={s}", .{ provider, outcome.dropped, @errorName(err) });
    };
}

fn stderrIsTerminal() bool {
    return std.Io.File.stderr().isTty(io_mod.getIo()) catch false;
}

fn mergeDoctorChecks(
    alloc: Allocator,
    local: []const doctor_runtime.Check,
    probe_checks: []const doctor_runtime.Check,
    provider_asked: bool,
    out: *std.ArrayList(doctor_runtime.Check),
    unconfirmed: *?[]u8,
) !void {
    var verified_auth = false;
    for (probe_checks) |entry| verified_auth = verified_auth or std.mem.eql(u8, entry.name, "auth");
    for (local) |entry| {
        if (std.mem.eql(u8, entry.name, "auth") and entry.status == .ok) {
            if (verified_auth) continue;
            if (provider_asked) {
                unconfirmed.* = try alloc.print("{s}; the provider did not confirm it", .{entry.detail});
                try out.append(alloc, .{ .name = entry.name, .status = .warn, .detail = unconfirmed.*.?, .fix = "run fx doctor again once the provider check passes" });
                continue;
            }
        }
        try out.append(alloc, entry);
    }
    try out.appendSlice(alloc, probe_checks);
}

fn runDoctor(alloc: Allocator, cfg: Config, deps: RunDeps, opts: DoctorOptions) !RunResult {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    var progress: DoctorProgress = .{
        .deps = deps,
        .enabled = opts.format == .text and !builtin.is_test and stderrIsTerminal(),
        .erase = !terminal_env.dumbTerminal(),
    };
    if (progress.enabled) progress.columns = terminal_env.stderrColumns();
    defer progress.clear();
    if (progress.erase) progress.line("checking fx setup...\n");
    var mcp_inspection = try cfg.inspect_mcp_local_config(alloc, workspace_root);
    defer mcp_inspection.deinit(alloc);
    var snapshot = try doctor_runtime.collect(
        alloc,
        cfg.secret_store,
        cfg.default_model,
        cfg.default_agent_step_limit,
        mcp_inspection.profile_diagnostic,
        mcp_inspection.snapshot.configuration_issues,
        .{
            .version = cfg.version,
            .channel = cfg.build_channel.label(),
            .skill_root_policy = cfg.skill_root_policy,
            .summarize_hooks = deps.summarize_hooks,
        },
    );
    defer snapshot.deinit(alloc);
    progress.clear();

    var hangup_watch: StdoutHangupWatch = .{};
    hangup_watch.start();
    defer hangup_watch.stop();
    const deadline_ms = doctor_probes.deadlineMs();
    var probes: DoctorProbes = .{ .deadline = io_mod.milliTimestamp() + deadline_ms, .limit_ms = deadline_ms, .hangup_watch = &hangup_watch };
    const started = probes.start(cfg, deps, &snapshot, workspace_root);
    probes.writeWaitNotice(alloc, &progress, snapshot.provider, deadline_ms) catch |err| {
        debug_trace.logf("doctor", "wait notice not written err={s}", .{@errorName(err)});
    };

    var state_checks: std.ArrayList(doctor_runtime.Check) = .empty;
    defer {
        for (state_checks.items) |*entry| entry.deinit(alloc);
        state_checks.deinit(alloc);
    }
    var stop: DoctorSessionStop = .{ .deadline = if (opts.deep) null else probes.deadline, .probes = if (opts.deep) null else &probes, .hung_up = &hangup_watch.hung_up };
    const state_options: doctor_runtime.StateOptions = .{
        .orphans = if (opts.fix) .remove else .count,
        .blobs = if (opts.deep) .hash else .exists,
        .stop = .{ .context = &stop, .requested = DoctorSessionStop.requested },
        .progress = .{ .context = &progress, .report = DoctorProgress.sessions },
        .limit_ms = if (opts.deep) null else deadline_ms,
    };
    const state_result: anyerror!void = if (opts.deep) {} else doctor_runtime.appendStateChecks(&state_checks, alloc, state_options);
    if (probes.wait()) |sig| doctor_probes.endBySignal(sig);
    if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
    try started;
    try state_result;
    if (opts.deep) try doctor_runtime.appendStateChecks(&state_checks, alloc, state_options);
    if (hangup_watch.hung_up.load(.seq_cst)) return error.TerminalHungUp;
    hangup_watch.stop();
    progress.clear();

    var probe_checks: std.ArrayList(doctor_runtime.Check) = .empty;
    defer {
        for (probe_checks.items) |*entry| entry.deinit(alloc);
        probe_checks.deinit(alloc);
    }
    var server_results: std.ArrayList(output_contracts.McpServerResult) = .empty;
    defer server_results.deinit(alloc);
    try probes.checks(alloc, snapshot.provider, deadline_ms, &probe_checks, &server_results);

    var local: std.ArrayList(doctor_runtime.Check) = .empty;
    defer local.deinit(alloc);
    try local.appendSlice(alloc, snapshot.checks);
    try local.appendSlice(alloc, state_checks.items);
    var checks: std.ArrayList(doctor_runtime.Check) = .empty;
    defer checks.deinit(alloc);
    var unconfirmed: ?[]u8 = null;
    defer if (unconfirmed) |detail| alloc.free(detail);
    try mergeDoctorChecks(alloc, local.items, probe_checks.items, probes.catalog != null, &checks, &unconfirmed);

    var failed = false;
    for (checks.items) |entry| failed = failed or entry.status == .fail;
    var output_snapshot = doctorSnapshotFromRuntime(snapshot);
    output_snapshot.version = cfg.version;
    output_snapshot.checks = checks.items;
    var mcp_view = localMcpView(&mcp_inspection);
    if (probes.mcp_checked) {
        mcp_view.connection_check = .checked;
        mcp_view.results = server_results.items;
    }
    output_snapshot.mcp = mcp_view;
    try writeDoctorReport(alloc, deps, output_snapshot, opts.format);
    return if (failed) .handled_failure else .handled_success;
}

const DoctorSessionStop = struct {
    deadline: ?i64,
    probes: ?*DoctorProbes,
    hung_up: *const std.atomic.Value(bool),

    fn requested(context: *anyopaque) bool {
        const self: *DoctorSessionStop = @ptrCast(@alignCast(context));
        if (self.probes) |probes| probes.servers.startMore(&probes.waiters, probes.deadline);
        if (doctor_probes.stopRequested() or self.hung_up.load(.seq_cst)) return true;
        const deadline = self.deadline orelse return false;
        return io_mod.milliTimestamp() >= deadline;
    }
};

const DoctorProgress = struct {
    deps: RunDeps,
    enabled: bool,
    erase: bool,
    columns: ?usize = null,
    lines: usize = 0,
    open_line: bool = false,

    fn line(self: *DoctorProgress, text: []const u8) void {
        if (!self.enabled) return;
        self.closeOpenLine();
        self.write(self.fit(text[0 .. text.len - 1]));
        self.write("\n");
        self.lines += 1;
    }

    fn rewrite(self: *DoctorProgress, text: []const u8) void {
        if (!self.enabled or !self.erase) return;
        self.write(if (self.open_line) "\r\x1b[2K" else "");
        self.write(self.fit(text));
        self.open_line = true;
    }

    fn fit(self: *const DoctorProgress, text: []const u8) []const u8 {
        const columns = self.columns orelse return text;
        return text[0..@min(text.len, columns -| 1)];
    }

    fn sessions(context: *anyopaque, done: usize, total: usize) void {
        const self: *DoctorProgress = @ptrCast(@alignCast(context));
        if (!self.enabled or total == 0) return;
        var buf: [96]u8 = undefined;
        const text = std.mem.print(&buf, "checking saved sessions ({d} of {d})...", .{ @min(done + 1, total), total }) catch return;
        self.rewrite(text);
    }

    fn clear(self: *DoctorProgress) void {
        if (!self.enabled or !self.erase) return;
        if (self.open_line) self.write("\r\x1b[2K");
        self.open_line = false;
        while (self.lines > 0) : (self.lines -= 1) self.write("\x1b[1A\x1b[2K");
    }

    fn closeOpenLine(self: *DoctorProgress) void {
        if (!self.open_line) return;
        self.write("\n");
        self.open_line = false;
        self.lines += 1;
    }

    fn write(self: *const DoctorProgress, text: []const u8) void {
        if (text.len == 0) return;
        writeStderr(self.deps, text) catch |err| {
            debug_trace.logf("doctor", "progress line not written err={s}", .{@errorName(err)});
        };
    }
};

fn writeDoctorReport(alloc: Allocator, deps: RunDeps, snapshot: output_contracts.DoctorSnapshot, format: output_contracts.OutputFormat) !void {
    if (format == .json) return writeDoctorJsonLine(alloc, deps, snapshot);
    const terminal = !builtin.is_test and terminal_env.stdoutIsTerminal();
    const text = try snapshot.renderTextStyled(alloc, .{
        .color = terminal and !terminal_env.colorDisabled(),
        .columns = if (terminal) terminal_env.stdoutColumns() else null,
    });
    defer alloc.free(text);
    try writeFormattedOutput(deps, text, format);
}

const UpgradeFlag = enum { channel, json };
const upgrade_flag_ids = cli_flags.idTable(UpgradeFlag, builtin_commands.upgrade_options);

fn parseUpgradeArgs(args: []const [:0]const u8, rejected_channel: *?[]const u8) !UpgradeOptions {
    var options = UpgradeOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.upgrade_options, args);
    while (parser.next() catch return error.InvalidUpgradeArgs) |item| switch (item) {
        .positional => return error.InvalidUpgradeArgs,
        .option => |match| switch (upgrade_flag_ids[match.index].?) {
            .channel => options.channel = update_target.Channel.parse(match.value.?) orelse {
                rejected_channel.* = match.value.?;
                return error.InvalidUpgradeArgs;
            },
            .json => options.format = .json,
        },
    };
    return options;
}

fn channelSavedLine(
    alloc: Allocator,
    channel: update_target.Channel,
    outcome: config_runtime.CommitOutcome,
) ![]u8 {
    return switch (outcome) {
        .unchanged => alloc.print("Release channel is already {s}.\n", .{channel.label()}),
        .committed => alloc.print("Release channel set to {s} in {s}/settings.json.\n", .{ channel.label(), profile_paths.displayRoot() }),
    };
}

const SessionListFlag = enum { live, all, limit, cursor, json };
const session_list_flag_ids = cli_flags.idTable(SessionListFlag, builtin_commands.sessions_options);

fn sessionListArgs(rest: []const [:0]const u8) []const [:0]const u8 {
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "ls")) return rest[1..];
    return rest;
}

fn parseSessionListArgs(args: []const [:0]const u8) !SessionListOptions {
    var options = SessionListOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.sessions_options, args);
    while (parser.next() catch return error.InvalidLocalSurfaceArgs) |item| switch (item) {
        .positional => return error.InvalidLocalSurfaceArgs,
        .option => |match| switch (session_list_flag_ids[match.index].?) {
            .live => options.live = true,
            .all => options.scope = .all_workspaces,
            .limit => {
                options.limit = std.fmt.parseUnsigned(usize, match.value.?, 10) catch
                    return error.InvalidLocalSurfaceArgs;
                if (options.limit == 0 or options.limit > session_store.session_list_max_limit)
                    return error.InvalidLocalSurfaceArgs;
                if (options.paging_flag == null) options.paging_flag = "--limit";
            },
            .cursor => {
                options.continuation = try parseSessionListCursor(match.value.?);
                if (options.paging_flag == null) options.paging_flag = "--cursor";
            },
            .json => options.format = .json,
        },
    };
    return options;
}

const UsageFlag = enum { period, json };
const usage_flag_ids = cli_flags.idTable(UsageFlag, builtin_commands.usage_options);

fn parseUsageArgs(args: []const [:0]const u8) !UsageOptions {
    var options = UsageOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.usage_options, args);
    while (parser.next() catch return error.InvalidUsageArgs) |item| switch (item) {
        .positional => return error.InvalidUsageArgs,
        .option => |match| switch (usage_flag_ids[match.index].?) {
            .period => {
                const period = match.value.?;
                options.period = if (std.mem.eql(u8, period, "today"))
                    .today
                else if (std.mem.eql(u8, period, "7d"))
                    .days_7
                else if (std.mem.eql(u8, period, "month"))
                    .month
                else
                    return error.InvalidUsageArgs;
            },
            .json => options.format = .json,
        },
    };
    return options;
}

fn parseSessionListCursor(raw: []const u8) !session_store.ResumableSessionContinuation {
    if (raw.len == 0 or raw.len > 320) return error.InvalidLocalSurfaceArgs;
    var fields = std.mem.splitScalar(u8, raw, ':');
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidLocalSurfaceArgs, "v1")) {
        return error.InvalidLocalSurfaceArgs;
    }
    const updated_text = fields.next() orelse return error.InvalidLocalSurfaceArgs;
    const id = fields.next() orelse return error.InvalidLocalSurfaceArgs;
    if (fields.next() != null) return error.InvalidLocalSurfaceArgs;
    session_store.validateSessionId(id) catch return error.InvalidLocalSurfaceArgs;
    const updated_at_ms = std.fmt.parseInt(i64, updated_text, 10) catch
        return error.InvalidLocalSurfaceArgs;
    var canonical: [320]u8 = undefined;
    const encoded = std.mem.print(
        &canonical,
        "v1:{d}:{s}",
        .{ updated_at_ms, id },
    ) catch return error.InvalidLocalSurfaceArgs;
    if (!std.mem.eql(u8, encoded, raw)) return error.InvalidLocalSurfaceArgs;
    return .{ .updated_at_ms = updated_at_ms, .id = id };
}

fn formatSessionListCursor(
    alloc: Allocator,
    summary: session_store.SessionSummary,
) ![]u8 {
    return alloc.print(
        "v1:{d}:{s}",
        .{ summary.updated_at_ms, summary.id },
    );
}

fn parseWorkspaceArgs(args: []const [:0]const u8) !WorkspaceOptions {
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;
    var options = WorkspaceOptions{};
    var parser: cli_flags.Parser = .init(builtin_commands.workspace_options, args);
    while (parser.next() catch return error.InvalidWorkspaceArgs) |item| switch (item) {
        .option => options.format = .json,
        .positional => |arg| {
            if (positional_len >= positional.len) return error.InvalidWorkspaceArgs;
            positional[positional_len] = arg;
            positional_len += 1;
        },
    };

    if (positional_len == 0) return options;
    if (std.mem.eql(u8, positional[0], "list")) {
        if (positional_len != 1) return error.InvalidWorkspaceArgs;
        return options;
    }
    if (std.mem.eql(u8, positional[0], "clear")) {
        if (positional_len != 1) return error.InvalidWorkspaceArgs;
        options.action = .clear;
        return options;
    }
    if (std.mem.eql(u8, positional[0], "add")) {
        if (positional_len != 2 or positional[1].len == 0) return error.InvalidWorkspaceArgs;
        options.action = .{ .add = positional[1] };
        return options;
    }
    if (std.mem.eql(u8, positional[0], "remove")) {
        if (positional_len != 2 or positional[1].len == 0) return error.InvalidWorkspaceArgs;
        options.action = .{ .remove = positional[1] };
        return options;
    }
    return error.InvalidWorkspaceArgs;
}

const SessionFlag = enum { id, tail, json };
const session_flag_ids = cli_flags.idTable(SessionFlag, builtin_commands.session_options);

const session_tail_max = 1000;

const SessionTargetArgs = struct {
    format: output_contracts.OutputFormat = .text,
    target: ?[]const u8 = null,
    exact_id: bool = false,
    tail: ?usize = null,
};

fn parseSessionTargetArgs(args: []const [:0]const u8) error{InvalidSessionArgs}!SessionTargetArgs {
    var parsed: SessionTargetArgs = .{};
    var positional: ?[]const u8 = null;
    var id_flag: ?[]const u8 = null;
    var parser: cli_flags.Parser = .initDashOperands(builtin_commands.session_options, args);
    while (parser.next() catch return error.InvalidSessionArgs) |item| switch (item) {
        .positional => |arg| {
            if (positional != null) return error.InvalidSessionArgs;
            positional = arg;
        },
        .option => |match| switch (session_flag_ids[match.index].?) {
            .id => id_flag = match.value.?,
            .tail => {
                const count = std.fmt.parseUnsigned(usize, match.value.?, 10) catch return error.InvalidSessionArgs;
                if (count == 0 or count > session_tail_max) return error.InvalidSessionArgs;
                parsed.tail = count;
            },
            .json => parsed.format = .json,
        },
    };
    if (positional != null and id_flag != null) return error.InvalidSessionArgs;
    const raw = id_flag orelse positional orelse return parsed;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidSessionArgs;
    parsed.target = trimmed;
    parsed.exact_id = id_flag != null;
    return parsed;
}

fn parseSessionDetailArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !SessionDetailOptions {
    const parsed = parseSessionTargetArgs(args) catch return error.InvalidSessionDetailArgs;
    var options = SessionDetailOptions{ .format = parsed.format, .tail = parsed.tail };
    const target = parsed.target orelse return options;
    options.target = if (!parsed.exact_id and std.mem.eql(u8, target, "last"))
        .last
    else if (!parsed.exact_id and std.mem.eql(u8, target, "current"))
        .current
    else
        .{ .id = try alloc.dupe(u8, target) };
    return options;
}

fn parseSessionRecoveryArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !SessionRecoveryOptions {
    const parsed = parseSessionTargetArgs(args) catch return error.InvalidSessionRecoveryArgs;
    if (parsed.tail != null) return error.InvalidSessionRecoveryArgs;
    const target = parsed.target orelse return error.InvalidSessionRecoveryArgs;
    return .{
        .format = parsed.format,
        .session_id = try alloc.dupe(u8, target),
    };
}

fn parseSessionForkArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !SessionForkOptions {
    const parsed = parseSessionTargetArgs(args) catch return error.InvalidSessionForkArgs;
    if (parsed.tail != null) return error.InvalidSessionForkArgs;
    const target = parsed.target orelse return error.InvalidSessionForkArgs;
    return .{
        .format = parsed.format,
        .target = if (!parsed.exact_id and std.mem.eql(u8, target, "last"))
            .last
        else
            .{ .id = try alloc.dupe(u8, target) },
    };
}

fn parseResumeArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
    top_level_alias: bool,
) !ResumeTarget {
    if (args.len == 0) return .last;

    if (top_level_alias) {
        const flag = args[0];
        if (std.mem.startsWith(u8, flag, resume_inline_prefix)) {
            if (args.len != 1) return error.InvalidResumeArgs;
            return resumeValueTarget(alloc, flag[resume_inline_prefix.len..]);
        }
        if (std.mem.eql(u8, flag, "--resume") or std.mem.eql(u8, flag, resume_short_flag)) {
            return switch (args.len) {
                1 => .pick,
                2 => resumeValueTarget(alloc, args[1]),
                else => error.InvalidResumeArgs,
            };
        }
        if (std.mem.eql(u8, flag, "--resume-last")) return error.RemovedResumeLast;
        if (std.mem.startsWith(u8, flag, resume_id_alias_prefix)) return error.RemovedResumeIdAlias;
        if (args.len != 1) return error.InvalidResumeArgs;
        if (std.mem.eql(u8, flag, "-c") or std.mem.eql(u8, flag, "--continue")) return .remembered;
        return error.InvalidResumeArgs;
    }

    if (std.mem.eql(u8, args[0], "--resume")) return error.RemovedResumeLastFlag;
    if (std.mem.eql(u8, args[0], "--id")) return error.RemovedResumeIdFlag;
    if (args.len != 1) return error.InvalidResumeArgs;
    return resumeValueTarget(alloc, args[0]);
}

fn resumeValueTarget(alloc: Allocator, value: []const u8) !ResumeTarget {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidResumeArgs;
    if (std.mem.eql(u8, trimmed, "last")) return .last;
    if (std.mem.startsWith(u8, trimmed, "/")) return .{ .folder = try alloc.dupe(u8, trimmed) };
    return .{ .id = try alloc.dupe(u8, trimmed) };
}

pub fn resolveResumeFolder(alloc: Allocator, target: *ResumeTarget) !?[]const u8 {
    const folder = switch (target.*) {
        .folder => |value| value,
        else => return null,
    };
    const id = session_adapter.sessionIdFromProfileFolder(alloc, io_mod.homeDir(), folder) catch |err| switch (err) {
        error.NotSessionFolder => return folder,
        error.OutOfMemory => return err,
    };
    alloc.free(folder);
    target.* = .{ .id = id };
    return null;
}

fn removedSpellingHint(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.RemovedResumeLast => "fx: --resume-last was removed; use fx --resume last\n",
        error.RemovedResumeIdAlias => "fx: --resume-<id> was removed; use fx --resume <id>\n",
        error.RemovedResumeCommand => "fx: fx resume was removed; use fx --resume [last|<id>] or fx session resume [last|<id>]\n",
        error.RemovedResumeIdFlag => "fx session resume: --id was removed; use fx session resume <id>\n",
        error.RemovedResumeLastFlag => "fx session resume: --resume --last was removed; use fx session resume last\n",
        error.RemovedSetupCommand => "fx: fx setup was removed; use fx login vercel --api-key\n",
        else => null,
    };
}

const WorkflowFlag = enum { permission_mode, ask, auto, full_access, yolo, provider, model, effort, fast, no_fast, ultrafast, no_ultrafast, provider_order, provider_strict, no_provider_strict, create };
const workflow_flag_ids = cli_flags.idTable(WorkflowFlag, builtin_commands.pr_options);

fn parseWorkflowArgs(alloc: Allocator, args: []const [:0]const u8, bad: *?BadAgentValue) !WorkflowOptions {
    var opts: WorkflowOptions = .{};
    errdefer opts.agent.deinit(alloc);
    var parser: cli_flags.Parser = .initPrefix(builtin_commands.pr_options, args);
    while (parser.next() catch return error.InvalidWorkflowArgs) |item| {
        const id = workflow_flag_ids[item.option.index].?;
        if (agent_run_flags.fromId(id)) |flag| {
            try applyAgentFlag(alloc, &opts.agent, flag, builtin_commands.pr_options, item.option, bad);
            continue;
        }
        switch (id) {
            .create => opts.create = true,
            else => unreachable,
        }
    }
    var context_start = parser.index;
    if (context_start < args.len) {
        const arg = args[context_start];
        if (std.mem.eql(u8, arg, "--")) {
            context_start += 1;
        } else if (arg.len >= 2 and arg[0] == '-') {
            return error.InvalidWorkflowArgs;
        }
    }
    opts.context = try joinArgs(alloc, args[context_start..]);
    return opts;
}

fn joinArgs(alloc: Allocator, args: []const [:0]const u8) ![]u8 {
    if (args.len == 0) return alloc.dupe(u8, "");

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (args, 0..) |arg, i| {
        if (i > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(arg);
    }
    return try out.toOwnedSlice();
}

fn isVersionFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v");
}

const CaptureOutput = struct {
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,
    setup_store_calls: usize = 0,
    setup_read_calls: usize = 0,
    setup_value_matched: bool = false,
    setup_interactive_store: bool = false,
    setup_store_disabled: bool = false,
    setup_terminal: bool = true,
    setup_terminal_hung_up: bool = false,
    gemini_interactive: bool = false,
    gemini_interactive_calls: usize = 0,
    login_choice: LoginProviderChoice = .no_terminal,
    login_pick_calls: usize = 0,

    fn init(alloc: Allocator) CaptureOutput {
        return .{
            .stdout = .init(alloc),
            .stderr = .init(alloc),
        };
    }

    fn deinit(self: *@This()) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }

    fn deps(self: *@This()) RunDeps {
        return .{
            .stdout_ctx = self,
            .stderr_ctx = self,
            .setup_ctx = self,
            .write_stdout = captureStdout,
            .write_stderr = captureStderr,
            .read_masked_key = captureReadMaskedKey,
            .status_hooks = statusHooksNotChecked,
            .summarize_hooks = summarizeHooksNone,
            .setup_terminal_available = captureSetupTerminalAvailable,
            .pick_login_provider = capturePickLoginProvider,
            .store_gemini_interactive = captureStoreGeminiInteractive,
        };
    }

    fn secretStore(self: *@This()) host.SecretStore {
        return .{
            .context = self,
            .backend_label = "test credential store",
            .is_disabled_fn = captureSecretStoreIsDisabled,
            .load_fn = captureSecretStoreLoad,
            .store_fn = captureSecretStoreWrite,
            .store_interactive_fn = captureSecretStoreInteractiveWrite,
        };
    }
};

fn captureStdout(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    try capture.stdout.writer.writeAll(text);
}

fn captureStderr(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    try capture.stderr.writer.writeAll(text);
}

fn captureSetupTerminalAvailable(ctx: ?*anyopaque) error{TerminalHungUp}!bool {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    if (capture.setup_terminal_hung_up) return error.TerminalHungUp;
    return capture.setup_terminal;
}

fn capturePickLoginProvider(ctx: ?*anyopaque, _: Allocator) !LoginProviderChoice {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.login_pick_calls += 1;
    return capture.login_choice;
}

fn captureStoreGeminiInteractive(ctx: ?*anyopaque) host.SecretStoreWriteError!bool {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.gemini_interactive_calls += 1;
    return capture.gemini_interactive;
}

fn captureReadMaskedKey(
    ctx: ?*anyopaque,
    alloc: Allocator,
    _: WriteFn,
    _: ?*anyopaque,
) ![]u8 {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.setup_read_calls += 1;
    return alloc.dupe(u8, "paste-only-test-key");
}

fn captureSecretStoreIsDisabled(ctx: ?*anyopaque) bool {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    return capture.setup_store_disabled;
}

fn captureSecretStoreLoad(
    _: ?*anyopaque,
    _: Allocator,
) host.SecretStoreLoadError!?[]u8 {
    return null;
}

fn captureSecretStoreWrite(
    ctx: ?*anyopaque,
    _: Allocator,
    value: []const u8,
) host.SecretStoreWriteError!void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    capture.setup_store_calls += 1;
    capture.setup_value_matched = std.mem.eql(u8, value, "paste-only-test-key");
}

fn captureSecretStoreInteractiveWrite(
    ctx: ?*anyopaque,
) host.SecretStoreWriteError!bool {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    if (!capture.setup_interactive_store) return false;
    capture.setup_store_calls += 1;
    return true;
}

fn statusHooksNotChecked(_: Allocator, _: bool, _: ?[]const u8, _: []const u8) output_contracts.HooksStatus {
    return .not_checked;
}

fn summarizeHooksNone(_: Allocator, enabled: bool, _: []const u8, _: []const u8) anyerror!output_contracts.HooksSummary {
    return .{ .enabled = enabled, .count = 0, .trusted = 0, .waiting = 0, .disabled = 0, .trust_refused = false, .problems = &.{} };
}

const ModelFetchProbe = struct {
    const Outcome = enum {
        success,
        described,
        failure,
        cancelled,
    };

    called: bool = false,
    outcome: Outcome = .success,

    fn describedEntry(alloc: Allocator) !model_catalog.ModelCatalogEntry {
        const id = try alloc.dupe(u8, "private/blue-hornbill");
        errdefer alloc.free(id);
        const name = try alloc.dupe(u8, "Blue Hornbill");
        errdefer alloc.free(name);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
        errdefer efforts.deinit(alloc);
        try efforts.appendSlice(alloc, &.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") });
        return .{
            .id = id,
            .name = name,
            .model_type = model_type,
            .reasoning_efforts = efforts,
            .supports_fast_mode = true,
            .supports_ultrafast_mode = true,
        };
    }

    fn provider(self: *ModelFetchProbe) gateway_provider.CliModelCatalogProvider {
        return .{
            .context = self,
            .fetch_fn = fetch,
        };
    }

    fn failure(
        input: gateway_provider.CliModelCatalogInput,
        category: model_catalog.FailureCategory,
    ) gateway_provider.CliModelCatalogResult {
        return .{ .failure = .{
            .access = .init(input.access),
            .anonymous_fallback_used = false,
            .failure = .{ .category = category },
        } };
    }

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: gateway_provider.CliModelCatalogInput,
    ) gateway_provider.CliModelCatalogResult {
        const self: *ModelFetchProbe = @ptrCast(@alignCast(raw.?));
        self.called = true;
        if (!std.mem.eql(u8, input.access.authorizationCredential() orelse "", "test-key") or
            !std.mem.eql(u8, input.access.teamContext() orelse "", "team_123") or
            input.access.credentialSource() != .ai_gateway_api_key or
            !std.mem.eql(u8, input.endpoint, "/v1/models") or
            input.cancel_flag == null or input.cancel_flag.?.load(.seq_cst))
        {
            return failure(input, .runtime);
        }

        switch (self.outcome) {
            .failure => return failure(input, .runtime),
            .cancelled => return failure(input, .cancellation),
            .success, .described => {},
        }

        var ids: std.ArrayList([]u8) = .empty;
        const id = alloc.dupe(u8, "private/blue-hornbill") catch {
            return failure(input, .resource_exhausted);
        };
        ids.append(alloc, id) catch {
            alloc.free(id);
            return failure(input, .resource_exhausted);
        };
        var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
        if (self.outcome == .described) {
            const entry = describedEntry(alloc) catch {
                collections.freeStringList(alloc, &ids);
                return failure(input, .resource_exhausted);
            };
            entries.append(alloc, entry) catch {
                model_catalog.freeModelCatalogEntry(alloc, entry);
                collections.freeStringList(alloc, &ids);
                return failure(input, .resource_exhausted);
            };
        }
        return .{ .loaded = .{
            .ids = ids,
            .entries = entries,
            .provenance = .{ .access = .init(input.access) },
        } };
    }
};

const ChatUrlProbe = struct {
    called: bool = false,

    fn provider(self: *ChatUrlProbe) gateway_provider.ChatUrlProvider {
        return .{
            .context = self,
            .resolve_fn = resolve,
        };
    }

    fn resolve(raw: ?*anyopaque, fallback: []const u8) []const u8 {
        const self: *ChatUrlProbe = @ptrCast(@alignCast(raw.?));
        self.called = std.mem.eql(u8, fallback, "https://example.test/chat");
        return "http://127.0.0.1:43123/chat";
    }
};

const CreditsProviderProbe = struct {
    outcome: enum { success, failure },
    calls: usize = 0,
    saw_expected_input: bool = false,

    fn provider(self: *CreditsProviderProbe) gateway_provider.CreditsProvider {
        return .{
            .context = self,
            .fetch_fn = fetch,
        };
    }

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: gateway_provider.CreditsLookupInput,
    ) output_contracts.CreditsSnapshot {
        const self: *CreditsProviderProbe = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        self.saw_expected_input =
            std.mem.eql(u8, input.credential orelse "", "test-key") and
            std.mem.eql(u8, input.tenant orelse "", "team_123");
        if (self.outcome == .failure) {
            return ownedCreditsErrorSnapshot(alloc, "gateway unavailable");
        }

        var snapshot = output_contracts.CreditsSnapshot{};
        snapshot.balance = alloc.dupe(u8, "10") catch return ownedCreditsErrorSnapshot(alloc, "invalid JSON response from gateway");
        snapshot.used = alloc.dupe(u8, "2") catch {
            snapshot.deinit(alloc);
            return ownedCreditsErrorSnapshot(alloc, "invalid JSON response from gateway");
        };
        snapshot.plan = alloc.dupe(u8, "pro") catch {
            snapshot.deinit(alloc);
            return ownedCreditsErrorSnapshot(alloc, "invalid JSON response from gateway");
        };
        return snapshot;
    }
};

fn ownedCreditsErrorSnapshot(alloc: Allocator, message: []const u8) output_contracts.CreditsSnapshot {
    return .{ .err_message = alloc.dupe(u8, message) catch null };
}

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
