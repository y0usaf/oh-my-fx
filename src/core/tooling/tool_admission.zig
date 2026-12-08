const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const builtin_tools_built = build_options.builtin_tools;
const host_target = @import("../hosts/target.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const vision_contracts = @import("../agent/runtime/vision_contracts.zig");
const command_admission = @import("../permissions/command_admission.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const command_environment = @import("../execution/command_environment.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const file_mutation = @import("file_mutation.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const text_utils = @import("../shared/text_utils.zig");
const diff_mod = @import("../output/diff.zig");
const pathing = @import("../workspace/pathing.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const terminal_managed_observer = @import("../terminal/managed_observer.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permissions = @import("../permissions/permissions.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const tool_presentation = @import("tool_presentation.zig");
const sandbox_policy = @import("../runner/runner.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const context_limits = @import("../config/context_limits.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const current_branch = @import("../workspace/current_branch.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const result_store = @import("../session/result_store.zig");
const session_child_store = @import("../session/session_child_store.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const WorkerRuntime = worker_runtime.WorkerRuntime;

pub const HostSandboxDefault = enum {
    none,
    allow_sandboxed,
    prompt,
};

const SessionPermissionStateProvider = struct {
    context: *anyopaque,
    snapshot_fn: *const fn (
        context: *anyopaque,
        alloc: Allocator,
    ) anyerror!session_permission_state.State,

    pub fn snapshot(
        self: SessionPermissionStateProvider,
        alloc: Allocator,
    ) !session_permission_state.State {
        return self.snapshot_fn(self.context, alloc);
    }
};

const ReviewResultStore = struct {
    capability: ?*session_child_store.SessionChildCapability = null,
    result_dir: ?[]const u8 = null,
};

const ReviewResultReader = struct {
    store: ReviewResultStore,

    fn readWhole(raw: *anyopaque, alloc: Allocator, handle: []const u8) anyerror![]u8 {
        const self: *const ReviewResultReader = @ptrCast(@alignCast(raw));
        if (self.store.capability) |capability| return result_store.readWholeManaged(alloc, capability, handle);
        const dir = self.store.result_dir orelse return error.ResultHandleNotFound;
        return result_store.readWhole(alloc, dir, handle);
    }
};

fn storedResultsFor(input: Input, arena: Allocator) !?permission_auto_classifier.StoredResults {
    const store = input.review_result_store orelse return null;
    if (store.capability == null and store.result_dir == null) return null;
    const reader = try arena.create(ReviewResultReader);
    reader.* = .{ .store = store };
    return .{ .context = reader, .read_fn = ReviewResultReader.readWhole };
}

pub const Input = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    permission_review_turn: ?permission_auto_classifier.ReviewTurnContext = null,
    permission_grants: []const PermissionGrant,
    permission_rules: types.PermissionRuleSet,
    session_permission_state: ?*const session_permission_state.State = null,
    session_permission_state_provider: ?SessionPermissionStateProvider = null,
    tool_registry: tool_dispatch.Registry,
    worker: *WorkerRuntime,
    mcp_review_schema_json: ?[]const u8 = null,
    permission_prompter: ?permission_prompter.Prompter = null,
    advertised_dynamic_tool_names: []const []const u8,
    mcp_runtime: tool_mcp_runtime.RuntimeCapabilities,
    context_limits: context_limits.Values = .{},
    auto_classifier: permission_auto_classifier.Classifier = .disabled(),
    terminal_review_context: ?terminal_managed_observer.Context = null,
    review_result_store: ?ReviewResultStore = null,
    host_sandbox_default: HostSandboxDefault = .none,
    sandbox_policy: ?*const sandbox_policy.Policy = null,
};

fn registeredTool(input: Input, name: []const u8) ?*const tool_dispatch.Tool {
    return input.tool_registry.lookup(name);
}

fn accessScope(input: Input) workspace_access.AccessScope {
    return input.access_scope orelse workspace_access.AccessScope.primaryOnly(input.workspace_root);
}

fn permissionTargetKind(registry: tool_dispatch.Registry, name: []const u8) permissions.PermissionTargetKind {
    return if (registry.lookup(name)) |tool| tool.permission_target_kind else .none;
}

fn toolHasPermissionContract(input: Input, name: []const u8) bool {
    return registeredTool(input, name) != null;
}

fn toolRequiresApproval(input: Input, name: []const u8) bool {
    return if (registeredTool(input, name)) |spec| spec.requires_approval else false;
}

fn registeredTerminalCallReadsOnly(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !bool {
    const tool = registeredTool(input, call.name) orelse return false;
    if (tool.executor_kind != .terminal) return false;
    const decode_ctx = tool_dispatch.DispatchContext{
        .allocator = arena,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .sandbox_policy = input.sandbox_policy,
    };
    const decoded = try tool.decode(decode_ctx, call.arguments_json);
    return switch (decoded) {
        .failure => |reason| blk: {
            arena.free(reason);
            break :blk false;
        },
        .input => |tool_input| blk: {
            defer tool_input.deinit(arena);
            if (tool.validate) |validate| {
                if (try validate(decode_ctx, tool_input)) |reason| {
                    arena.free(reason);
                    break :blk false;
                }
            }
            break :blk tool.reads_only_fn(tool_input);
        },
    };
}

fn toolApprovalPolicy(input: Input, name: []const u8) tool_dispatch.ApprovalPolicy {
    return if (registeredTool(input, name)) |spec| spec.approval_policy else .standard;
}

pub fn callUsesCommandAuthority(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) !bool {
    if (!builtin_tools_built) return false;
    const tool = registry.lookup(call.name) orelse return false;
    if (tool.executor_kind == .run_command) return true;
    const expected_action = tool.captured_command_action orelse return false;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    return std.mem.eql(u8, action, expected_action);
}

fn isRunCommandCall(input: Input, arena: Allocator, call: ToolCall) !bool {
    return callUsesCommandAuthority(input.tool_registry, arena, call);
}

pub fn permissionNameForTool(
    tool_name: []const u8,
    target_kind: permissions.PermissionTargetKind,
) []const u8 {
    if (target_kind == .command_cwd) return "run_command";
    return if (std.mem.eql(u8, tool_name, "shell") or std.mem.eql(u8, tool_name, "monitor")) "terminal" else tool_name;
}

fn permissionNameForCallWithRegistry(
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) ![]const u8 {
    if (call.toolbox_lookup) |lookup| return lookup.permission;
    const command_call = try callUsesCommandAuthority(tool_registry, arena, call);
    return permissionNameForTool(call.name, if (command_call) .command_cwd else .none);
}

pub fn permissionTargetKindForCallWithRegistry(
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) !permissions.PermissionTargetKind {
    if (call.toolbox_lookup != null) return .none;
    return if (try callUsesCommandAuthority(tool_registry, arena, call))
        .command_cwd
    else
        permissionTargetKind(tool_registry, call.name);
}

pub fn suggestedSessionGrantsForCall(
    workspace_root: []const u8,
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
    target_path: []const u8,
    shell_epoch: u64,
) ![]PermissionGrant {
    const permission_name = try permissionNameForCallWithRegistry(tool_registry, arena, call);
    const target_kind = try permissionTargetKindForCallWithRegistry(tool_registry, arena, call);
    return permissions.suggestedSessionGrants(
        arena,
        workspace_root,
        permission_name,
        target_path,
        target_kind,
        shell_epoch,
    );
}

fn permissionNameForCall(input: Input, arena: Allocator, call: ToolCall) ![]const u8 {
    return permissionNameForCallWithRegistry(input.tool_registry, arena, call);
}

fn permissionTargetKindForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !permissions.PermissionTargetKind {
    return permissionTargetKindForCallWithRegistry(input.tool_registry, arena, call);
}

fn registeredWebSearchTarget(input: Input, name: []const u8) ?[]const u8 {
    const spec = registeredTool(input, name) orelse return null;
    if (spec.executor_kind != .web_search) return null;
    return spec.name;
}

pub const FileMutationPreflight = union(enum) {
    allowed: file_mutation_contract.FileExecutionAuthorization,
    prompt: file_mutation_contract.FileExecutionAuthorization,
    permission_required: file_mutation_contract.FileExecutionAuthorization,
    policy_denied,
    tool_failure: []const u8,
};

const FileMutationPreflightRequest = struct {
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    permission_rules: types.PermissionRuleSet,
    session_grants: []const PermissionGrant = &.{},
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant = &.{},
    can_prompt: bool,
    session_permission_state: ?*const session_permission_state.State = null,
    prepare_permission_identity: bool = false,
    hook_asks: bool = false,
    hook_allows: bool = false,
};

const FileMutationPreparationRequest = struct {
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
};

pub const PreparedFileMutationCall = struct {
    call_id: []u8,
    arguments_hash: types.ContentHash,
    workspace_root: []u8,
    input: file_mutation_contract.FileMutationInput,
    targets: file_mutation_contract.ResolvedFileMutationTargets,
    workspace_root_owned: bool = true,
    call_id_owned: bool = true,
    input_owned: bool = true,

    pub fn targetPath(self: PreparedFileMutationCall) []const u8 {
        return self.targets.canonical_target_path;
    }

    pub fn externalActionIdentity(
        self: PreparedFileMutationCall,
    ) ?FileMutationActionIdentity {
        if (self.targets.anchor.scope != .external) return null;
        return FileMutationActionIdentity.init(
            self.targets.canonical_target_path,
            self.input,
        );
    }

    pub fn deinit(self: *PreparedFileMutationCall, alloc: Allocator) void {
        if (self.input_owned) {
            self.input.deinit(alloc);
            self.input_owned = false;
        }
        self.targets.deinit(alloc);
        if (self.call_id_owned) {
            alloc.free(self.call_id);
            self.call_id_owned = false;
        }
        if (self.workspace_root_owned) {
            alloc.free(self.workspace_root);
            self.workspace_root_owned = false;
        }
    }

    fn takeInput(self: *PreparedFileMutationCall) file_mutation_contract.FileMutationInput {
        std.debug.assert(self.input_owned);
        self.input_owned = false;
        return self.input;
    }

    fn takeTargets(self: *PreparedFileMutationCall) file_mutation_contract.ResolvedFileMutationTargets {
        std.debug.assert(self.targets.owns_memory);
        const targets = self.targets;
        self.targets.relinquish();
        return targets;
    }
};

pub const FileMutationActionIdentity = struct {
    kind: file_mutation_contract.Kind,
    target_hash: types.ContentHash,
    first_argument_hash: types.ContentHash,
    second_argument_hash: types.ContentHash,

    fn init(
        canonical_target_path: []const u8,
        input: file_mutation_contract.FileMutationInput,
    ) FileMutationActionIdentity {
        var identity: FileMutationActionIdentity = .{
            .kind = std.meta.activeTag(input),
            .target_hash = hashIdentityField(canonical_target_path),
            .first_argument_hash = undefined,
            .second_argument_hash = undefined,
        };
        switch (input) {
            .write => |write| {
                identity.first_argument_hash = hashIdentityField(write.content);
                identity.second_argument_hash = hashIdentityField(
                    "write-file-no-second-argument",
                );
            },
            .edit => |edit| {
                identity.first_argument_hash = hashIdentityField(edit.old_string);
                identity.second_argument_hash = hashIdentityField(edit.new_string);
            },
        }
        return identity;
    }

    pub fn eql(
        a: FileMutationActionIdentity,
        b: FileMutationActionIdentity,
    ) bool {
        return std.meta.eql(a, b);
    }
};

fn hashIdentityField(value: []const u8) types.ContentHash {
    var digest: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
    return digest;
}

const FileMutationPreparation = union(enum) {
    prepared: PreparedFileMutationCall,
    tool_failure: []const u8,
    not_file_mutation,
};

pub const FileMutationExecutionPreparation = union(enum) {
    prepared: PreparedFileMutationCall,
    target_resolution_failure: []const u8,
    tool_failure: []const u8,
    not_file_mutation,
};

const FileMutationDecodeResult = union(enum) {
    input: file_mutation_contract.FileMutationInput,
    failure: []const u8,
    not_file_mutation,
};

var file_mutation_decode_count: usize = 0;
var file_mutation_resolution_count: usize = 0;

fn decodeFileMutationInput(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !FileMutationDecodeResult {
    const tool = registry.lookup(call.name) orelse return .{
        .failure = try arena.dupe(
            u8,
            "file mutation tool is not registered",
        ),
    };
    const kind: file_mutation_contract.Kind = switch (tool.executor_kind) {
        .write_file => .write,
        .edit_file => .edit,
        .host => return .not_file_mutation,
        else => return .{ .failure = try arena.dupe(
            u8,
            "unsupported file mutation tool",
        ) },
    };
    const take_input = tool.take_file_mutation_input_fn orelse return .{
        .failure = try arena.dupe(
            u8,
            "file mutation tool registration is missing canonical input ownership",
        ),
    };

    if (builtin.is_test) file_mutation_decode_count += 1;
    const decode_ctx = tool_dispatch.DispatchContext{ .allocator = arena };
    const decoded = try tool.decode(decode_ctx, call.arguments_json);
    return switch (decoded) {
        .failure => |reason| .{ .failure = reason },
        .input => |tool_input| blk: {
            var tool_input_owned = true;
            defer if (tool_input_owned) tool_input.deinit(arena);
            if (tool.validate) |validate| {
                if (try validate(decode_ctx, tool_input)) |reason| {
                    break :blk .{ .failure = reason };
                }
            }
            var input = take_input(tool_input, arena);
            tool_input_owned = false;
            if (std.meta.activeTag(input) != kind) {
                input.deinit(arena);
                break :blk .{ .failure = try arena.dupe(
                    u8,
                    "file mutation tool registration returned mismatched input kind",
                ) };
            }
            break :blk .{ .input = input };
        },
    };
}

fn targetFailureText(alloc: Allocator, failure: file_mutation_contract.FileTargetResolutionFailure) ![]const u8 {
    return switch (failure) {
        .hooks_trust_file => try alloc.dupe(u8, "the hooks trust file changes only through fx hook trust"),
        else => try fmt_rt.allocPrint(alloc, "file mutation target resolution failed: {s}", .{@tagName(failure)}),
    };
}

pub fn prepareFileMutationCall(
    alloc: Allocator,
    call: ToolCall,
    request: FileMutationPreparationRequest,
) !FileMutationPreparation {
    return switch (try prepareFileMutationCallForExecution(alloc, call, request)) {
        .prepared => |value| .{ .prepared = value },
        .target_resolution_failure => |reason| .{ .tool_failure = reason },
        .tool_failure => |reason| .{ .tool_failure = reason },
        .not_file_mutation => .not_file_mutation,
    };
}

pub fn prepareFileMutationCallForExecution(
    alloc: Allocator,
    call: ToolCall,
    request: FileMutationPreparationRequest,
) !FileMutationExecutionPreparation {
    var input = switch (try decodeFileMutationInput(
        alloc,
        request.tool_registry,
        call,
    )) {
        .failure => |reason| return .{ .tool_failure = reason },
        .not_file_mutation => return .not_file_mutation,
        .input => |value| value,
    };
    var input_owned = true;
    defer if (input_owned) input.deinit(alloc);

    if (builtin.is_test) file_mutation_resolution_count += 1;
    var targets = switch (try permissions.prepareFileMutationTargets(
        alloc,
        request.workspace_root,
        input,
    )) {
        .target_resolution_failure => |failure| return .{ .target_resolution_failure = try targetFailureText(alloc, failure) },
        .prepared => |value| value,
    };
    errdefer targets.deinit(alloc);

    const workspace_root = try alloc.dupe(u8, request.workspace_root);
    errdefer alloc.free(workspace_root);
    const call_id = try alloc.dupe(u8, call.id);
    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    input_owned = false;
    return .{ .prepared = .{
        .call_id = call_id,
        .arguments_hash = arguments_hasher.finalResult(),
        .workspace_root = workspace_root,
        .input = input,
        .targets = targets,
    } };
}

fn preflightPreparedFileMutation(
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    request: FileMutationPreflightRequest,
) !FileMutationPreflight {
    defer prepared.deinit(arena);
    if (!builtin_tools_built) return .{ .tool_failure = "file mutation preflight is unavailable for host tools" };

    const expected_kind: file_mutation_contract.Kind =
        if (std.mem.eql(u8, call.name, "write_file"))
            .write
        else if (std.mem.eql(u8, call.name, "edit_file"))
            .edit
        else
            return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    if (std.meta.activeTag(prepared.input) != expected_kind or
        !std.mem.eql(u8, prepared.call_id, call.id) or
        !std.mem.eql(u8, prepared.workspace_root, request.workspace_root))
    {
        return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    }
    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    if (!std.mem.eql(u8, &prepared.arguments_hash, &arguments_hasher.finalResult())) {
        return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    }

    var input = prepared.takeInput();
    var input_owned = true;
    defer if (input_owned) input.deinit(arena);
    var targets = prepared.takeTargets();

    const policy_result = if (request.permission_mode == .yolo)
        try permissions.authorizePreparedFileMutationTargets(arena, &targets)
    else
        try permissions.evaluatePreparedFileMutationTargetsInScope(
            arena,
            request.access_scope orelse workspace_access.AccessScope.primaryOnly(request.workspace_root),
            expected_kind,
            &targets,
            request.permission_mode,
            request.permission_rules,
            request.session_grants,
            request.local_grants,
        );
    var policy_targets = switch (policy_result) {
        .target_resolution_failure => |failure| {
            return .{ .tool_failure = try targetFailureText(arena, failure) };
        },
        .policy_denied => return .policy_denied,
        .evaluated => |evaluated| evaluated,
    };
    var policy_targets_owned = true;
    defer if (policy_targets_owned) policy_targets.deinitOwned(arena);

    const edit_prompt_required = policy_targets.prompt_required or request.hook_asks;
    const read_requires_prompt =
        request.permission_mode != .yolo and
        try fileMutationEqualityDisclosureRequiresPrompt(
            arena,
            request,
            policy_targets.canonical_target_path,
        );
    const equality_prompt_required =
        read_requires_prompt and policy_targets.items[0].expected_identity != null;

    var authorization: file_mutation_contract.FileExecutionAuthorization = .{
        .input = input,
        .policy_targets = policy_targets,
        .read_disclosure_required = equality_prompt_required,
        .edit_failure_detail = if (read_requires_prompt) .plain else .file_lines,
    };
    const state_may_decide = if (request.session_permission_state) |state|
        state.rules.items.len > 0
    else
        false;
    if (!edit_prompt_required and
        !equality_prompt_required and
        !state_may_decide and
        !request.prepare_permission_identity)
    {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .allowed = authorization };
    }
    if (!request.can_prompt and edit_prompt_required and equality_prompt_required and !request.hook_asks and !request.hook_allows) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .permission_required = authorization };
    }

    authorization.prepared = switch (try file_mutation.prepareResolvedTarget(
        arena,
        call,
        input,
        policy_targets,
        authorization.edit_failure_detail,
    )) {
        .semantic_failure => |reason| return .{ .tool_failure = reason },
        .prepared => |value| value,
    };
    if (request.session_permission_state) |state| {
        const key = permissionStateKeyForPreparedFileMutation(
            arena,
            authorization.prepared.?,
        ) catch null;
        if (key) |resolved_key| switch (session_permission_state.decide(state.*, resolved_key)) {
            .deny => return .policy_denied,
            .allow => {
                if (!request.hook_asks) {
                    input_owned = false;
                    policy_targets_owned = false;
                    return .{ .allowed = authorization };
                }
            },
            .unresolved => {},
        };
    }
    const prompt_required = request.hook_asks or if (file_mutation_contract.preparedMutationIsNoop(
        authorization.prepared.?,
    ))
        equality_prompt_required
    else
        edit_prompt_required;
    if (!prompt_required or request.prepare_permission_identity) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .allowed = authorization };
    }
    authorization.approval_intent = if (file_mutation_contract.preparedMutationIsNoop(
        authorization.prepared.?,
    ))
        .equality_disclosure
    else
        .mutation;
    if (!request.can_prompt) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .permission_required = authorization };
    }
    authorization.grant_offer = permissions.structuredFileGrantOffer(
        arena,
        request.workspace_root,
        call.name,
        policy_targets,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedFileGrantOffer,
        error.ScopeProjectionTooLarge,
        => return .{ .tool_failure = "file mutation permission scope could not be represented safely" },
    };
    input_owned = false;
    policy_targets_owned = false;
    return .{ .prompt = authorization };
}

pub fn preflightFileMutation(
    arena: Allocator,
    call: ToolCall,
    request: FileMutationPreflightRequest,
) !FileMutationPreflight {
    var prepared = switch (try prepareFileMutationCall(arena, call, .{
        .tool_registry = request.tool_registry,
        .workspace_root = request.workspace_root,
    })) {
        .tool_failure => |reason| return .{ .tool_failure = reason },
        .not_file_mutation => return .{ .tool_failure = "file mutation preflight is unavailable for host tools" },
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);
    return preflightPreparedFileMutation(arena, call, &prepared, request);
}

fn fileMutationEqualityDisclosureRequiresPrompt(
    arena: Allocator,
    request: FileMutationPreflightRequest,
    target_path: []const u8,
) !bool {
    return switch (try permissions.ruleDecisionFor(
        arena,
        request.permission_rules,
        request.workspace_root,
        "read_file",
        target_path,
        permissionTargetKind(request.tool_registry, "read_file"),
    )) {
        .allow, .none => false,
        .deny => true,
        .ask => !permissions.sessionGrantAllowed(
            request.session_grants,
            "read_file",
            target_path,
        ) and !permissions.sessionGrantAllowed(
            request.local_grants,
            "read_file",
            target_path,
        ),
    };
}

const FileMutationAdmission = union(enum) {
    resolved: command_admission.PermissionOutcome,
    prompt: struct {
        authorization: file_mutation_contract.FileExecutionAuthorization,
        unavailable_review: ?command_admission.PermissionOutcome = null,
    },
};

fn fileMutationTargetsContainConfiguredAsk(
    targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) bool {
    for (targets.items) |target| {
        if (target.rule == .ask and !target.session_grant_allowed) return true;
    }
    return false;
}

fn fileMutationAuthorizationMayUseAutoReview(
    authorization: file_mutation_contract.FileExecutionAuthorization,
) bool {
    if (authorization.prepared == null) return false;
    const intent = authorization.approval_intent orelse return false;
    return intent == .mutation and
        !fileMutationTargetsContainConfiguredAsk(authorization.policy_targets);
}

fn fileMutationAuthorizationMayBypassAutoReview(
    input: Input,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) bool {
    const prepared = authorization.prepared orelse return false;
    const intent = authorization.approval_intent orelse return false;
    const target_path = authorization.policy_targets.canonical_target_path;
    const target_is_reversible = accessScope(input).contains(target_path) or
        std.meta.activeTag(prepared.preimage) == .absent;
    return intent == .mutation and
        !authorization.read_disclosure_required and
        target_is_reversible and
        !sensitiveAutoWriteTarget(target_path) and
        !fileMutationTargetsContainConfiguredAsk(authorization.policy_targets);
}

fn sensitiveAutoWriteTarget(path: []const u8) bool {
    return pathContainsComponentSequence(path, &.{ ".git", "hooks" }) or
        pathContainsComponentSequence(path, &.{ ".git", "config" }) or
        pathContainsComponentSequence(path, &.{ ".git", "config.worktree" }) or
        pathContainsComponentSequence(path, &.{ ".ssh", "authorized_keys" }) or
        pathContainsComponentSequence(path, &.{ ".ssh", "config" }) or
        pathContainsComponentSequence(path, &.{ "Library", "LaunchAgents" }) or
        pathContainsComponentSequence(path, &.{ "Library", "LaunchDaemons" }) or
        pathContainsComponentSequence(path, &.{ ".config", "autostart" }) or
        pathContainsComponentSequence(path, &.{ ".config", "fish", "config.fish" }) or
        pathContainsComponentSequence(path, &.{".zshrc"}) or
        pathContainsComponentSequence(path, &.{".bashrc"}) or
        pathContainsComponentSequence(path, &.{".bash_profile"}) or
        pathContainsComponentSequence(path, &.{".profile"});
}

fn pathContainsComponentSequence(
    path: []const u8,
    expected: []const []const u8,
) bool {
    if (expected.len == 0) return false;
    var matched: usize = 0;
    var index: usize = 0;
    while (index < path.len) {
        while (index < path.len and std.Io.Dir.path.isSep(path[index])) : (index += 1) {}
        const start = index;
        while (index < path.len and !std.Io.Dir.path.isSep(path[index])) : (index += 1) {}
        if (start == index) break;
        const component = path[start..index];
        if (std.mem.eql(u8, component, expected[matched])) {
            matched += 1;
            if (matched == expected.len) return true;
        } else {
            matched = if (std.mem.eql(u8, component, expected[0])) 1 else 0;
        }
    }
    return false;
}

fn fileMutationPermissionTargets(
    arena: Allocator,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) ![]permissions.PermissionCallTarget {
    const targets = try arena.alloc(
        permissions.PermissionCallTarget,
        policy_targets.items.len,
    );
    for (policy_targets.items, 0..) |item, index| {
        targets[index] = .{
            .role = @tagName(item.kind),
            .path = try arena.dupe(
                u8,
                policy_targets.permissionPath(item),
            ),
        };
    }
    return targets;
}

fn reviewRequestForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    file_authorization: ?file_mutation_contract.FileExecutionAuthorization,
) !permission_auto_classifier.ReviewRequest {
    const action: permission_auto_classifier.Action =
        if (file_authorization) |authorization| blk: {
            const prepared = authorization.prepared orelse
                return error.FileMutationNotPrepared;
            break :blk .{ .file_mutation = .{
                .tool_name = call.name,
                .display_path = prepared.display_path,
                .preimage = switch (prepared.preimage) {
                    .absent => .absent,
                    .present => .present,
                },
                .additions = prepared.review.additions,
                .deletions = prepared.review.deletions,
                .review = prepared.review,
            } };
        } else if (builtin_tools_built and try isRunCommandCall(input, arena, call)) blk: {
            const command = try runCommandContext(input, arena, call);
            break :blk .{ .command = .{
                .command = command.command,
                .resolved_cwd = command.resolved_cwd,
                .background = false,
                .target_os = command.target_os,
                .environment = command.environment,
            } };
        } else if (builtin_tools_built and try isShellInputCall(input, arena, call)) blk: {
            break :blk .{ .shell_input = .{
                .arguments_json = call.arguments_json,
                .receiver = try shellInputReceiver(input, arena, call),
            } };
        } else blk: {
            break :blk .{ .tool = .{
                .tool_name = call.name,
                .arguments_json = call.arguments_json,
                .schema_json = if (is_dynamic_tool) input.mcp_review_schema_json else null,
                .schema_required = is_dynamic_tool,
            } };
        };
    var review_turn = input.permission_review_turn orelse
        return error.PermissionReviewContextUnavailable;
    const prior_tool_results = try permission_auto_classifier.selectPriorToolResults(
        arena,
        review_turn.current_turn_untrusted_messages,
        review_turn.target_call_id,
    );
    review_turn.current_turn_untrusted_messages = &.{};
    return .{
        .review_turn = review_turn,
        .proven_bindings = try provenBindingsForAction(arena, action),
        .prior_tool_results = prior_tool_results,
        .targets = targets,
        .action = action,
        .stored_results = try storedResultsFor(input, arena),
    };
}

fn isShellInputCall(input: Input, arena: Allocator, call: ToolCall) !bool {
    const tool = registeredTool(input, call.name) orelse return false;
    if (!std.mem.eql(u8, call.name, "shell") or tool.executor_kind != .terminal) return false;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    if (!std.mem.eql(u8, tool_args.optionalStringArg(args, "action") orelse "", "interact")) return false;
    const chars = tool_args.optionalStringArg(args, "chars") orelse return false;
    return chars.len > 0;
}

fn shellInputReceiver(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !?permission_auto_classifier.ShellInputReceiver {
    var context = input.terminal_review_context orelse return null;
    context.alloc = arena;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const session_id = try tool_args.requiredStringArg(args, "session_id");
    const snapshot = terminal_managed_observer.inspectInput(context, session_id) catch |err| {
        if (err == error.OutOfMemory or err == error.Cancelled) return err;
        debug_trace.logf("permission", "event=shell_input_review_receiver_unavailable call_id={s} session_id={s} reason={s}", .{ call.id, session_id, @errorName(err) });
        if (err == error.TerminalSessionEnded or err == error.TerminalSessionNotFound or
            err == error.TerminalSessionLost or err == error.AuthorityRevoked) return error.ShellInputSessionEnded;
        return null;
    };
    return .{
        .session_id = snapshot.session_id,
        .launch_command = snapshot.launch_command,
        .cwd = snapshot.cwd,
        .screen = snapshot.screen,
    };
}

fn shellInputSessionEndedText(arena: Allocator, call: ToolCall) ![]const u8 {
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const session_id = try tool_args.requiredStringArg(args, "session_id");
    return arena.print(
        "Session {f} is no longer running, so it can't take input. Nothing was sent. Start a new session, or read the old session's final output with an interact call that sends no input.",
        .{text_utils.terminalSafe(session_id)},
    );
}

fn provenBindingsForAction(
    arena: Allocator,
    action: permission_auto_classifier.Action,
) !permission_auto_classifier.ProvenBindings {
    const command = switch (action) {
        .command => |value| if (builtin_tools_built) value else return .{},
        .file_mutation, .tool, .shell_input => return .{},
    };
    const expected = try directGitPushBranch(arena, command.command) orelse
        return .{};
    const branch = try current_branch.read(arena, command.resolved_cwd) orelse
        return .{};
    return if (std.mem.eql(u8, expected, branch))
        .{ .current_branch = branch }
    else
        .{};
}

fn directGitPushBranch(
    arena: Allocator,
    command: []const u8,
) Allocator.Error!?[]const u8 {
    if (command_lex.unsafe_compound_indicator(command)) return null;
    var argv = command_lex.tokenize_argv(arena, command) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer argv.deinit(arena);
    if (argv.tokens.len < 4 or
        !std.mem.eql(u8, argv.tokens[0].value, "git") or
        !std.mem.eql(u8, argv.tokens[1].value, "push"))
    {
        return null;
    }
    for (argv.tokens) |token| {
        if (token.raw.len > 0 and token.raw[0] == '#') return null;
        if (!token.quoted and (command_lex.redirection_kind(token.value) != null or
            command_lex.isListOperator(token.value))) return null;
    }
    const branch = argv.tokens[argv.tokens.len - 1];
    if (branch.value.len == 0 or branch.value[0] == '-' or
        std.mem.eql(u8, branch.value, "HEAD") or
        !literalShellToken(branch.raw))
    {
        return null;
    }
    return try arena.dupe(u8, branch.value);
}

fn literalShellToken(raw: []const u8) bool {
    var in_single = false;
    var in_double = false;
    var escaped = false;
    for (raw) |byte| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (byte == '\\' and !in_single) {
            escaped = true;
            continue;
        }
        if (byte == '\'' and !in_double) {
            in_single = !in_single;
            continue;
        }
        if (byte == '"' and !in_single) {
            in_double = !in_double;
            continue;
        }
        if (in_single) continue;
        if (byte == '$' or byte == '`') return false;
        if (!in_double and (byte == '*' or byte == '?' or byte == '[' or
            byte == '~')) return false;
    }
    return !escaped and !in_single and !in_double;
}

const ReviewTrace = struct {
    outcome: diagnostics.AutoReviewOutcome,
    risk: diagnostics.AutoReviewRisk = .none,
    reason: []const u8 = "",
    rationale: []const u8 = "",
    attempts: []const diagnostics.AutoReviewAttempt = &.{},
    attempts_omitted: u16 = 0,
};

fn reviewTraceOf(review: permission_auto_classifier.ParseOutcome) ReviewTrace {
    return switch (review) {
        .valid => |result| .{
            .outcome = switch (result.decision) {
                .clear => .clear,
                .caution => .caution,
            },
            .risk = traceRisk(result.risk),
            .rationale = result.rationale,
        },
        .evidence_incomplete => .{ .outcome = .held, .reason = "review_evidence_incomplete" },
        .invalid => |reason| .{ .outcome = .unavailable, .reason = @tagName(reason) },
    };
}

fn traceRisk(risk: permission_auto_classifier.Risk) diagnostics.AutoReviewRisk {
    return switch (risk) {
        .low => .low,
        .medium => .medium,
        .high => .high,
        .critical => .critical,
    };
}

fn traceOrigin(review_turn: ?permission_auto_classifier.ReviewTurnContext) diagnostics.AutoReviewOrigin {
    const turn = review_turn orelse return .root;
    return switch (turn.origin) {
        .root => .root,
        .subagent => .subagent,
    };
}

fn reviewedActionText(action: permission_auto_classifier.Action) []const u8 {
    return switch (action) {
        .command => |command| command.command,
        .shell_input => |shell_input| shell_input.arguments_json,
        .file_mutation => |mutation| mutation.display_path,
        .tool => |tool| tool.arguments_json,
    };
}

fn recordAutoReview(
    call: ToolCall,
    review_turn: ?permission_auto_classifier.ReviewTurnContext,
    action: ?permission_auto_classifier.Action,
    trace: ReviewTrace,
    started_ms: i64,
    ended_ms: i64,
) void {
    diagnostics.recordAutoReview(.{
        .outcome = trace.outcome,
        .risk = trace.risk,
        .origin = traceOrigin(review_turn),
        .elapsed_ms = @intCast(std.math.clamp(ended_ms - started_ms, 0, std.math.maxInt(u32))),
        .call_id = call.id,
        .tool_name = call.name,
        .action_kind = if (action) |value| @tagName(std.meta.activeTag(value)) else "",
        .action = if (action) |value| reviewedActionText(value) else call.arguments_json,
        .reason = trace.reason,
        .rationale = trace.rationale,
        .attempts = trace.attempts,
        .attempts_omitted = trace.attempts_omitted,
        .at_ms = started_ms,
    });
}

pub fn recordReusedReviewHold(
    call: ToolCall,
    hold: command_admission.PermissionOutcome,
    from_subagent: bool,
) void {
    const evidence_incomplete = hold.denial_reason == .review_evidence_incomplete;
    const caution = hold.auto_review_result;
    diagnostics.recordAutoReview(.{
        .outcome = if (evidence_incomplete) .held else .caution,
        .risk = if (caution) |result| traceRisk(result.risk) else .none,
        .origin = if (from_subagent) .subagent else .root,
        .reused = true,
        .call_id = call.id,
        .tool_name = call.name,
        .action = call.arguments_json,
        .reason = if (evidence_incomplete) "review_evidence_incomplete" else "",
        .rationale = if (caution) |result| result.rationale else "",
        .at_ms = io_mod.milliTimestamp(),
    });
}

fn traceReviewerUnavailable(
    call: ToolCall,
    failure: permission_auto_classifier.InvalidReason,
) void {
    debug_trace.logf(
        "permission",
        "event=auto_review_result tool_name={s} decision=unavailable fallback_reason={s} recovery=agent_replan execution_started=false call_id={s}",
        .{ call.name, @tagName(failure), call.id },
    );
}

fn reviewerUnavailableOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    failure: permission_auto_classifier.InvalidReason,
) !command_admission.PermissionOutcome {
    traceReviewerUnavailable(call, failure);
    const now_ms = io_mod.milliTimestamp();
    recordAutoReview(call, input.permission_review_turn, null, .{ .outcome = .unavailable, .reason = @tagName(failure) }, now_ms, now_ms);
    return .{
        .decision = .deny,
        .denial_reason = .review_unavailable,
        .auto_review_failure = failure,
        .review_explanation = try unavailableReviewExplanation(arena, failure, null),
    };
}

fn unavailableReviewExplanation(
    arena: Allocator,
    failure: permission_auto_classifier.InvalidReason,
    log: ?*const permission_auto_classifier.AttemptLog,
) ![]const u8 {
    const ask = "Allow or reject this action yourself.";
    const last = if (log) |value| value.last() else null;
    var cause_buf: [64]u8 = undefined;
    const cause: []const u8 = if (last) |attempt|
        if (attempt.http_status != 0)
            std.mem.print(&cause_buf, "HTTP {d}", .{attempt.http_status}) catch "HTTP error"
        else if (attempt.error_name.len > 0)
            text_utils.utf8PrefixByBytes(attempt.error_name, 48)
        else
            @tagName(failure)
    else
        @tagName(failure);
    return switch (failure) {
        .transport_transient, .transport_timed_out => arena.print(
            "Safety review unavailable: no answer after {d} tries ({s}). {s}",
            .{ if (log) |value| value.sends() else 1, cause, ask },
        ),
        .transport_permanent, .transport_call_failed => arena.print(
            "Safety review unavailable: the reviewer refused the request ({s}). {s}",
            .{ cause, ask },
        ),
        .turn_review_budget_exhausted => arena.print("Safety review unavailable: this turn used all of its reviews. {s}", .{ask}),
        .reviewer_unconfigured, .transport_unconfigured => arena.print("Safety review unavailable: no reviewer is set up. {s}", .{ask}),
        .stored_answers_unread => arena.print("Safety review unavailable: the reviewer could not read all of your earlier answers. {s}", .{ask}),
        else => if (failure.is_malformed_completion())
            arena.print("Safety review unavailable: the reviewer did not return a valid decision. {s}", .{ask})
        else
            arena.print("Safety review unavailable ({s}). {s}", .{ @tagName(failure), ask }),
    };
}

fn unavailableReviewAsks(input: Input, outcome: command_admission.PermissionOutcome) bool {
    if (outcome.denial_reason != .review_unavailable) return false;
    const prompter = input.permission_prompter orelse return false;
    return prompter.person_answers or prompter.parent_checks;
}

fn promptUnavailableReview(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    hold: command_admission.PermissionOutcome,
    label_override: ?[]const u8,
) !command_admission.PermissionOutcome {
    debug_trace.logf(
        "permission",
        "event=auto_review_unavailable_prompt tool_name={s} fallback_reason={s} call_id={s}",
        .{ call.name, if (hold.auto_review_failure) |failure| @tagName(failure) else "none", call.id },
    );
    const asked = promptPermissionOutcome(input, arena, call, null, label_override, .approval_required, hold.review_explanation) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        else => {
            debug_trace.logf(
                "permission",
                "event=auto_review_unavailable_prompt_failed tool_name={s} call_id={s} err={s} kept=hold",
                .{ call.name, call.id, @errorName(err) },
            );
            return hold;
        },
    };
    if (asked.decision == .permission_required) return hold;
    return asked;
}

fn nonAllowAutoReviewOutcome(
    arena: Allocator,
    review: permission_auto_classifier.ParseOutcome,
    log: ?*const permission_auto_classifier.AttemptLog,
) !?command_admission.PermissionOutcome {
    if (review == .evidence_incomplete) {
        return .{
            .decision = .deny,
            .denial_reason = .review_evidence_incomplete,
        };
    }
    return switch (permission_auto_classifier.hostDisposition(review)) {
        .clear => null,
        .unavailable => switch (review) {
            .invalid => |failure| .{
                .decision = .deny,
                .denial_reason = .review_unavailable,
                .auto_review_failure = failure,
                .review_explanation = try unavailableReviewExplanation(arena, failure, log),
            },
            .valid, .evidence_incomplete => unreachable,
        },
        .caution => switch (review) {
            .valid => |result| .{
                .decision = .deny,
                .denial_reason = .review_caution,
                .auto_review_result = result,
            },
            .evidence_incomplete, .invalid => unreachable,
        },
    };
}

fn automaticReviewOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    file_authorization: ?file_mutation_contract.FileExecutionAuthorization,
) !command_admission.PermissionOutcome {
    if (!input.auto_classifier.enabled()) {
        return reviewerUnavailableOutcome(input, arena, call, .reviewer_unconfigured);
    }
    const review_turn = input.permission_review_turn orelse
        return reviewerUnavailableOutcome(input, arena, call, .invalid_context);
    if (!review_turn.review_attempt_available) {
        debug_trace.logf(
            "permission",
            "event=auto_review_budget_exhausted tool_name={s} call_id={s} execution_started=false",
            .{ call.name, call.id },
        );
        return reviewerUnavailableOutcome(input, arena, call, .turn_review_budget_exhausted);
    }

    var request = reviewRequestForCall(
        input,
        arena,
        call,
        targets,
        is_dynamic_tool,
        file_authorization,
    ) catch |err| {
        if (builtin_tools_built and err == error.ShellInputSessionEnded) return .{ .tool_failure = try shellInputSessionEndedText(arena, call) };
        return err;
    };
    var attempt_log: permission_auto_classifier.AttemptLog = .{};
    request.attempt_log = &attempt_log;
    const review = try runAutomaticReview(input, arena, call, request);
    if (try nonAllowAutoReviewOutcome(arena, review, &attempt_log)) |blocked| return blocked;
    var outcome = if (file_authorization) |authorization|
        try exactOnceFileMutationOutcome(arena, call.name, authorization)
    else
        try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            .auto_classifier,
        );
    outcome.auto_review_result = review.valid;
    return outcome;
}

fn traceAttempts(arena: Allocator, request: permission_auto_classifier.ReviewRequest) []const diagnostics.AutoReviewAttempt {
    const log = request.attempt_log orelse return &.{};
    const out = arena.alloc(diagnostics.AutoReviewAttempt, log.slice().len) catch return &.{};
    for (log.slice(), out) |attempt, *slot| slot.* = .init(
        switch (attempt.result) {
            .answered => .answered,
            .malformed => .malformed,
            .timed_out => .timed_out,
            .transient_failure => .transient_failure,
            .permanent_failure => .permanent_failure,
            .call_failed => .call_failed,
            .cancelled => .cancelled,
        },
        attempt.elapsed_ms,
        attempt.error_name,
        attempt.http_status,
    );
    return out;
}

fn traceAttemptsOmitted(request: permission_auto_classifier.ReviewRequest) u16 {
    const log = request.attempt_log orelse return 0;
    return log.omitted;
}

fn runAutomaticReview(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    request: permission_auto_classifier.ReviewRequest,
) !permission_auto_classifier.ParseOutcome {
    const started_ms = io_mod.milliTimestamp();
    debug_trace.logf(
        "permission",
        "event=auto_review_start tool_name={s} action_kind={s} call_id={s}",
        .{ call.name, @tagName(std.meta.activeTag(request.action)), call.id },
    );
    const review = input.auto_classifier.review(arena, request) catch |err| {
        debug_trace.logf(
            "permission",
            "event=auto_review_result tool_name={s} decision=cancelled_or_error fallback_reason={s} elapsed_ms={d} execution_started=false call_id={s}",
            .{ call.name, @errorName(err), io_mod.milliTimestamp() - started_ms, call.id },
        );
        recordAutoReview(call, request.review_turn, request.action, .{ .outcome = .@"error", .reason = @errorName(err), .attempts = traceAttempts(arena, request), .attempts_omitted = traceAttemptsOmitted(request) }, started_ms, io_mod.milliTimestamp());
        return err;
    };
    var trace = reviewTraceOf(review);
    trace.attempts = traceAttempts(arena, request);
    trace.attempts_omitted = traceAttemptsOmitted(request);
    recordAutoReview(call, request.review_turn, request.action, trace, started_ms, io_mod.milliTimestamp());
    switch (review) {
        .valid => |result| debug_trace.logf(
            "permission",
            "event=auto_review_result tool_name={s} decision={s} fallback_reason=none elapsed_ms={d} execution_started=false call_id={s}",
            .{ call.name, @tagName(result.decision), io_mod.milliTimestamp() - started_ms, call.id },
        ),
        .evidence_incomplete => debug_trace.logf(
            "permission",
            "event=auto_review_result tool_name={s} decision=held fallback_reason=review_evidence_incomplete recovery=agent_replan elapsed_ms={d} execution_started=false call_id={s}",
            .{ call.name, io_mod.milliTimestamp() - started_ms, call.id },
        ),
        .invalid => |reason| debug_trace.logf(
            "permission",
            "event=auto_review_result tool_name={s} decision=unavailable fallback_reason={s} recovery=agent_replan elapsed_ms={d} execution_started=false call_id={s}",
            .{ call.name, @tagName(reason), io_mod.milliTimestamp() - started_ms, call.id },
        ),
    }
    return review;
}

fn resolveOrdinaryPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    permission_mode: PermissionMode,
) !command_admission.PermissionOutcome {
    const command_call = if (builtin_tools_built) try isRunCommandCall(input, arena, call) else false;
    if (command_call) {
        const default_outcome = defaultRunCommandPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
        );
        if (default_outcome.execution_authority != null or default_outcome.tool_failure != null) return default_outcome;
    }
    if (toolApprovalPolicy(input, call.name) == .ask_only) {
        return if (permission_mode == .auto)
            ordinaryPermissionOutcome(.once)
        else
            .{ .decision = .permission_required };
    }
    if (permission_mode == .auto and
        !command_call and
        !is_dynamic_tool and
        try registeredTerminalCallReadsOnly(input, arena, call))
    {
        return ordinaryPermissionOutcome(.once);
    }
    if (!command_call and !toolRequiresApproval(input, call.name) and !is_dynamic_tool) {
        return ordinaryPermissionOutcome(.once);
    }

    if (permission_mode == .auto) {
        if (command_call) {
            const command = try runCommandContext(input, arena, call);
            if (command.execution_mode == .captured and
                !(command.environment == .user and
                    (shell_snapshot.processOwner().definesAnyWord(command.command) or
                        shell_snapshot.processOwner().startupNamesUnknown())) and
                try command_effect.knownReversibleAutoCommand(
                    arena,
                    command.command,
                    false,
                ))
            {
                return shellPermissionOutcome(
                    command,
                    .once,
                    .auto_mode,
                );
            }
        }
        return automaticReviewOutcome(
            input,
            arena,
            call,
            targets,
            is_dynamic_tool,
            null,
        );
    }

    return .{ .decision = .permission_required };
}

fn resolveFileMutationAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !FileMutationAdmission {
    return resolveFileMutationPreflightAdmission(
        input,
        arena,
        call,
        permission_mode,
        try preflightFileMutation(
            arena,
            call,
            fileMutationPreflightRequest(input, permission_mode, local_grants),
        ),
    );
}

fn resolvePreparedFileMutationAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !FileMutationAdmission {
    return resolveFileMutationPreflightAdmission(
        input,
        arena,
        call,
        permission_mode,
        try preflightPreparedFileMutation(
            arena,
            call,
            prepared,
            fileMutationPreflightRequest(input, permission_mode, local_grants),
        ),
    );
}

fn fileMutationPreflightRequest(
    input: Input,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) FileMutationPreflightRequest {
    return .{
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .permission_rules = input.permission_rules,
        .session_grants = input.permission_grants,
        .permission_mode = permission_mode,
        .local_grants = local_grants,
        .can_prompt = input.permission_prompter != null or permission_mode == .auto,
        .session_permission_state = input.session_permission_state,
        .hook_asks = hookPermissionOf(input) == .ask,
        .hook_allows = hookPermissionOf(input) == .allow,
    };
}

fn resolveFileMutationPreflightAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    preflight: FileMutationPreflight,
) !FileMutationAdmission {
    return switch (preflight) {
        .tool_failure => |reason| .{ .resolved = .{ .tool_failure = reason } },
        .policy_denied => .{ .resolved = .{ .decision = .policy_denied } },
        .allowed => |authorization| .{ .resolved = .{
            .decision = .once,
            .execution_authority = .{ .file_mutation = authorization },
        } },
        .permission_required, .prompt => |authorization| blk: {
            if (hookPermissionOf(input) == .ask) break :blk .{ .prompt = .{
                .authorization = authorization,
            } };
            if (hookPermissionOf(input) == .allow and
                authorization.prepared != null and
                !fileMutationTargetsContainConfiguredAsk(authorization.policy_targets))
            {
                break :blk .{ .resolved = try exactOnceFileMutationOutcome(arena, call.name, authorization) };
            }
            if (permission_mode == .auto and
                fileMutationAuthorizationMayBypassAutoReview(input, authorization))
            {
                break :blk .{ .resolved = try exactOnceFileMutationOutcome(arena, call.name, authorization) };
            }
            if (permission_mode == .auto and
                fileMutationAuthorizationMayUseAutoReview(authorization))
            {
                const targets = try fileMutationPermissionTargets(
                    arena,
                    authorization.policy_targets,
                );
                const reviewed = try automaticReviewOutcome(
                    input,
                    arena,
                    call,
                    targets,
                    false,
                    authorization,
                );
                if (reviewed.decision != .permission_required) {
                    if (unavailableReviewAsks(input, reviewed)) break :blk .{ .prompt = .{
                        .authorization = authorization,
                        .unavailable_review = reviewed,
                    } };
                    break :blk .{ .resolved = reviewed };
                }
                if (input.permission_prompter == null and reviewed.auto_review_result != null) {
                    break :blk .{ .resolved = reviewed };
                }
            }
            break :blk .{ .prompt = .{
                .authorization = authorization,
            } };
        },
    };
}

pub fn requestPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    if (input.session_permission_state == null) {
        if (input.session_permission_state_provider) |provider| {
            var snapshot = try provider.snapshot(arena);
            defer snapshot.deinit(arena);
            var resolved = input;
            resolved.session_permission_state = &snapshot;
            resolved.session_permission_state_provider = null;
            return requestPermissionOutcomeResolved(
                resolved,
                arena,
                call,
                permission_mode,
                local_grants,
            );
        }
    }
    return requestPermissionOutcomeResolved(
        input,
        arena,
        call,
        permission_mode,
        local_grants,
    );
}

fn hookPermissionOf(input: Input) permission_auto_classifier.HookPermission {
    if (comptime host_target.is_wasm) return .none;
    return if (input.permission_review_turn) |turn| turn.hook_permission else .none;
}

fn permissionRequestVerdictOf(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    label: []const u8,
) ?permission_auto_classifier.PermissionRequestVerdict {
    if (comptime host_target.is_wasm) return null;
    const turn = input.permission_review_turn orelse return null;
    const hook = turn.permission_request_hook orelse return null;
    return hook.run(hook.context, arena, call, label);
}

fn permissionTargetRefusal(arena: Allocator, call: ToolCall, err: anyerror) !?command_admission.PermissionOutcome {
    const failure = (try permissionTargetResolutionFailureMessageTexts(arena, call, err)) orelse return null;
    debug_trace.logf("permission", "event=permission_target_refused tool_name={s} err={s}", .{ call.name, @errorName(err) });
    return .{ .tool_failure = failure.model, .display_output = failure.display };
}

fn requestPermissionOutcomeResolved(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    if (file_mutation_contract.isToolName(call.name) and
        (input.tool_registry.lookup(call.name) == null or
            input.tool_registry.lookup(call.name).?.executor_kind != .host))
    {
        if (!builtin_tools_built) return .{ .tool_failure = "file mutation tool is not registered" };
        return requestFileMutationPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
            local_grants,
        );
    }
    const is_mcp_tool = isAvailableDynamicTool(input, call.name);
    const command_call = if (builtin_tools_built)
        isRunCommandCall(input, arena, call) catch |err|
            return (try permissionTargetRefusal(arena, call, err)) orelse return err
    else
        false;
    if (command_call) {
        const refusal = commandCallRefusal(input, arena, call) catch |err|
            return (try permissionTargetRefusal(arena, call, err)) orelse return err;
        if (refusal) |texts| return .{ .tool_failure = texts.model, .display_output = texts.display };
    }
    if (permission_mode != .yolo and permissions.rulesHideTool(input.permission_rules, call.name)) {
        return .{ .decision = .policy_denied };
    }
    if (!toolHasPermissionContract(input, call.name) and
        !is_mcp_tool and
        !command_call)
    {
        return ordinaryPermissionOutcome(.once);
    }
    const permission_name = try permissionNameForCall(input, arena, call);
    const target_kind = try permissionTargetKindForCall(input, arena, call);
    var targets = permissionTargetsForCall(input, arena, call) catch |err|
        return (try permissionTargetRefusal(arena, call, err)) orelse return err;
    defer targets.deinit(arena);
    const vision_path_authority = visionPathExecutionAuthority(
        arena,
        call,
        targets.items,
    ) catch |err| switch (err) {
        error.InvalidToolArguments => return .{
            .tool_failure = "Vision paths must reference regular files.",
        },
        else => return err,
    };
    const policy_targets = if (vision_path_authority) |authority|
        try visionPathPermissionTargets(arena, authority)
    else
        targets.items;
    const vision_path_label = if (vision_path_authority) |authority|
        try formatVisionPathPermissionLabel(arena, authority)
    else
        null;
    const hook_permission = hookPermissionOf(input);
    if (permission_mode == .yolo and hook_permission != .ask) {
        return bindVisionPathExecutionAuthority(try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            .yolo,
        ), vision_path_authority);
    }
    const shell_grant_call = builtin_tools_built and std.mem.eql(u8, permissions.permissionNameForTool(permission_name), "bash");
    if (shell_grant_call) shell_snapshot.processOwner().checkStartupFiles();
    const grants_apply = !(shell_grant_call and shellCallRequestsReload(arena, call));
    var configured_ask = false;
    var all_targets_authorized_by_rule = true;
    var used_session_grant = false;
    var grant_epoch: ?u64 = null;
    for (policy_targets) |target| {
        switch (try permissions.ruleDecisionFor(arena, input.permission_rules, input.workspace_root, permission_name, target.path, target_kind)) {
            .deny => return .{ .decision = .policy_denied },
            .allow => {},
            .ask => {
                if (grants_apply) {
                    if (permissions.sessionGrantMatch(local_grants, permission_name, target.path)) |match| {
                        used_session_grant = true;
                        if (shell_grant_call) grant_epoch = match.shell_epoch;
                        continue;
                    }
                }
                configured_ask = true;
            },
            .none => all_targets_authorized_by_rule = false,
        }
    }

    if (input.session_permission_state) |state| {
        const key = permissionStateKeyForCall(input, arena, call) catch null;
        if (key) |resolved_key| switch (session_permission_state.decide(state.*, resolved_key)) {
            .deny => return .{
                .decision = .policy_denied,
                .denial_reason = .policy_denied,
            },
            .allow => {
                if (hook_permission != .ask) return bindVisionPathExecutionAuthority(
                    try permissionOutcomeForDecision(
                        input,
                        arena,
                        call,
                        .once,
                        .session_state,
                    ),
                    vision_path_authority,
                );
            },
            .unresolved => {},
        };
    }

    if (hook_permission == .ask) configured_ask = true;

    if (configured_ask) {
        if (input.permission_prompter == null) return .{
            .decision = noninteractivePermissionRequired(call, "configured_rule_ask"),
            .denial_reason = .permission_required,
            .requirement = .configured_rule,
        };
        return bindVisionPathExecutionAuthority(
            try promptPermissionOutcome(
                input,
                arena,
                call,
                null,
                vision_path_label,
                .configured_rule,
                null,
            ),
            vision_path_authority,
        );
    }

    if (all_targets_authorized_by_rule) {
        return bindVisionPathExecutionAuthority(withShellGrantEpoch(try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            if (used_session_grant) .session_grant else .configured_rule,
        ), grant_epoch), vision_path_authority);
    }
    const all_allowed_epoch: ?u64 = if (grants_apply) sessionGrantsAllowAll(local_grants, permission_name, policy_targets) else null;
    if (all_allowed_epoch) |allowed_epoch| {
        if (shell_grant_call and policy_targets.len > 0) {
            grant_epoch = allowed_epoch;
        }
        return bindVisionPathExecutionAuthority(
            withShellGrantEpoch(
                try permissionOutcomeForDecision(input, arena, call, .once, .session_grant),
                grant_epoch,
            ),
            vision_path_authority,
        );
    }
    if (builtin_tools_built and input.host_sandbox_default == .allow_sandboxed and
        try isRunCommandCall(input, arena, call))
    {
        return shellPermissionOutcome(
            try runCommandContext(input, arena, call),
            .once,
            .js_host,
        );
    }
    if (hook_permission == .allow and !configured_ask) {
        return bindVisionPathExecutionAuthority(
            try permissionOutcomeForDecision(input, arena, call, .once, .hook),
            vision_path_authority,
        );
    }
    const resolution = try resolveOrdinaryPermissionOutcome(
        input,
        arena,
        call,
        policy_targets,
        is_mcp_tool,
        permission_mode,
    );
    if (resolution.decision != .permission_required) {
        if (unavailableReviewAsks(input, resolution)) return bindVisionPathExecutionAuthority(
            try promptUnavailableReview(input, arena, call, resolution, vision_path_label),
            vision_path_authority,
        );
        return bindVisionPathExecutionAuthority(resolution, vision_path_authority);
    }
    const unavailable_requirement: command_admission.PermissionRequirement = .approval_required;
    if (input.permission_prompter == null) {
        _ = noninteractivePermissionRequired(
            call,
            if (builtin_tools_built and try isRunCommandCall(input, arena, call))
                "command_requires_approval"
            else
                "tool_requires_approval",
        );
        var blocked = resolution;
        blocked.denial_reason = .permission_required;
        blocked.requirement = unavailable_requirement;
        return bindVisionPathExecutionAuthority(blocked, vision_path_authority);
    }
    return bindVisionPathExecutionAuthority(
        try promptPermissionOutcome(
            input,
            arena,
            call,
            resolution.auto_review_result,
            vision_path_label,
            unavailable_requirement,
            null,
        ),
        vision_path_authority,
    );
}

pub fn appendGrants(
    arena: Allocator,
    base: []const PermissionGrant,
    extra: []const PermissionGrant,
) ![]const PermissionGrant {
    if (extra.len == 0) return base;
    const grants = try arena.alloc(PermissionGrant, base.len + extra.len);
    @memcpy(grants[0..base.len], base);
    @memcpy(grants[base.len..], extra);
    return grants;
}

pub fn exactTargetReadGrants(
    arena: Allocator,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    shell_epoch: u64,
) ![]const PermissionGrant {
    var grants: std.ArrayList(PermissionGrant) = .empty;
    for (policy_targets.items) |item| {
        if (item.kind != .target) continue;
        try grants.append(arena, .{
            .shell_epoch = shell_epoch,
            .tool_name = try arena.dupe(u8, "read"),
            .target_path = try arena.dupe(
                u8,
                policy_targets.permissionPath(item),
            ),
        });
    }
    return grants.toOwnedSlice(arena);
}

fn exactFileMutationGrants(
    arena: Allocator,
    tool_name: []const u8,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    offer: ?file_mutation_contract.FileGrantOffer,
    read_disclosure_only: bool,
    shell_epoch: u64,
) ![]const PermissionGrant {
    if (read_disclosure_only) {
        return exactTargetReadGrants(arena, policy_targets, shell_epoch);
    }
    var grants: std.ArrayList(PermissionGrant) = .empty;
    const offer_grants = if (offer) |value| value.grants else &.{};
    if (offer_grants.len == 0) {
        const permission_name = permissions.permissionNameForTool(tool_name);
        for (policy_targets.items) |item| {
            try grants.append(arena, .{
                .shell_epoch = shell_epoch,
                .tool_name = try arena.dupe(u8, permission_name),
                .target_path = try arena.dupe(
                    u8,
                    policy_targets.permissionPath(item),
                ),
            });
        }
        return grants.toOwnedSlice(arena);
    }
    for (offer_grants, 0..) |offer_grant, idx| {
        const seen = for (offer_grants[0..idx]) |prev| {
            if (std.mem.eql(u8, prev.tool_name, offer_grant.tool_name)) break true;
        } else false;
        if (seen) continue;
        for (policy_targets.items) |item| {
            try grants.append(arena, .{
                .shell_epoch = shell_epoch,
                .tool_name = try arena.dupe(u8, offer_grant.tool_name),
                .target_path = try arena.dupe(
                    u8,
                    policy_targets.permissionPath(item),
                ),
            });
        }
    }
    return grants.toOwnedSlice(arena);
}

fn exactOnceFileMutationOutcome(
    arena: Allocator,
    tool_name: []const u8,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) !command_admission.PermissionOutcome {
    var approved = authorization;
    approved.approved_once_grants = try exactFileMutationGrants(
        arena,
        tool_name,
        approved.policy_targets,
        approved.grant_offer,
        approved.read_disclosure_required and approved.approval_intent == .equality_disclosure,
        shell_snapshot.processOwner().approvalEpoch(),
    );
    return .{
        .decision = .once,
        .execution_authority = .{ .file_mutation = approved },
    };
}

fn exactApprovalLocalGrants(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    local_grants: []const PermissionGrant,
    authority: command_admission.ToolExecutionAuthority,
    human_approval: command_admission.HumanApprovalProvenance,
) ![]const PermissionGrant {
    switch (authority) {
        .file_mutation => |authorization| {
            if (human_approval.kind == .once) {
                return appendGrants(arena, local_grants, authorization.approved_once_grants);
            }
            const with_offer = if (authorization.grant_offer) |offer|
                try appendGrants(arena, local_grants, offer.grants)
            else
                local_grants;
            return appendGrants(arena, with_offer, authorization.approved_always_read_grants);
        },
        .ordinary, .run_command => {
            var targets = try permissionTargetsForCall(input, arena, call);
            defer targets.deinit(arena);
            const permission_name = try permissionNameForCall(input, arena, call);
            const grants = try arena.alloc(
                PermissionGrant,
                local_grants.len + targets.items.len,
            );
            @memcpy(grants[0..local_grants.len], local_grants);
            for (targets.items, grants[local_grants.len..]) |target, *grant| {
                grant.* = .{
                    .shell_epoch = human_approval.shell_epoch,
                    .tool_name = try arena.dupe(
                        u8,
                        permissions.permissionNameForTool(permission_name),
                    ),
                    .target_path = try arena.dupe(
                        u8,
                        permissions.patternForSessionGrantMatch(
                            permission_name,
                            target.path,
                        ),
                    ),
                };
            }
            return grants;
        },
        .vision_paths => |vision_authority| {
            const grants = try arena.alloc(
                PermissionGrant,
                local_grants.len + vision_authority.targets.len,
            );
            @memcpy(grants[0..local_grants.len], local_grants);
            for (vision_authority.targets, grants[local_grants.len..]) |target, *grant| {
                grant.* = .{
                    .shell_epoch = human_approval.shell_epoch,
                    .tool_name = try arena.dupe(
                        u8,
                        permissions.permissionNameForTool(call.name),
                    ),
                    .target_path = try arena.dupe(
                        u8,
                        permissions.patternForSessionGrantMatch(
                            call.name,
                            target.canonical_path,
                        ),
                    ),
                };
            }
            return grants;
        },
    }
}

pub fn revalidateLiveActionPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    authority: command_admission.ToolExecutionAuthority,
    human_approval: command_admission.HumanApprovalProvenance,
) !command_admission.PermissionOutcome {
    const revalidation_grants = if (human_approval.kind != .none)
        try exactApprovalLocalGrants(
            input,
            arena,
            call,
            local_grants,
            authority,
            human_approval,
        )
    else
        local_grants;
    var outcome = switch (authority) {
        .ordinary => try requestPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
            revalidation_grants,
        ),
        .run_command => |expected| blk: {
            const outcome = try requestPermissionOutcome(
                input,
                arena,
                call,
                permission_mode,
                revalidation_grants,
            );
            if (!outcome.decision.isDenied()) {
                const actual = switch (outcome.execution_authority orelse
                    break :blk invalidLiveActionOutcome()) {
                    .run_command => |value| value,
                    .ordinary, .file_mutation, .vision_paths => break :blk invalidLiveActionOutcome(),
                };
                if (!commandAuthorityFingerprint(expected).eql(
                    commandAuthorityFingerprint(actual),
                )) break :blk invalidLiveActionOutcome();
            }
            break :blk outcome;
        },
        .file_mutation => try requestPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
            revalidation_grants,
        ),
        .vision_paths => |expected| blk: {
            const canonical_call = try canonicalVisionPathCall(arena, call, expected);
            const refreshed = try requestPermissionOutcome(
                input,
                arena,
                canonical_call,
                permission_mode,
                revalidation_grants,
            );
            if (!refreshed.decision.isDenied()) {
                const actual = switch (refreshed.execution_authority orelse
                    break :blk invalidLiveActionOutcome()) {
                    .vision_paths => |value| value,
                    .ordinary, .run_command, .file_mutation => break :blk invalidLiveActionOutcome(),
                };
                if (!visionPathAuthoritiesEqual(expected, actual)) {
                    break :blk invalidLiveActionOutcome();
                }
            }
            break :blk refreshed;
        },
    };
    if (authority == .file_mutation and
        human_approval.kind == .once and
        authority.file_mutation.read_disclosure_required and
        authority.file_mutation.approval_intent == .equality_disclosure and
        !outcome.decision.isDenied() and
        outcome.tool_failure == null and
        outcome.human_approval.kind == .none and
        outcome.decision != .permission_required)
    {
        const still_noop = try fileMutationStillNoop(arena, call, &outcome);

        if (!still_noop) {
            const strict_outcome = try requestPermissionOutcome(
                input,
                arena,
                call,
                permission_mode,
                local_grants,
            );
            if (strict_outcome.human_approval.kind != .none or
                strict_outcome.denial_reason == .user_denied or
                strict_outcome.decision == .permission_required)
            {
                debug_trace.logf(
                    "permission",
                    "revalidation_reprompt call_id={s} tool_name={s} authority=file_mutation reason=reveal_once_changed_to_mutation decision={s}",
                    .{ call.id, call.name, @tagName(strict_outcome.decision) },
                );
            }
            return strict_outcome;
        }
    }
    if (human_approval.kind != .none and
        (outcome.human_approval.kind != .none or
            outcome.denial_reason == .user_denied or
            outcome.decision == .permission_required))
    {
        const missing_file_grants = authority == .file_mutation and
            ((human_approval.kind == .once and authority.file_mutation.approved_once_grants.len == 0) or
                (human_approval.kind != .once and authority.file_mutation.grant_offer == null));
        const reason = if (missing_file_grants)
            "missing_grant_offer"
        else if (authority == .file_mutation)
            "target_or_policy_changed"
        else
            "policy_or_target_changed";
        debug_trace.logf(
            "permission",
            "revalidation_reprompt call_id={s} tool_name={s} authority={s} reason={s} decision={s}",
            .{ call.id, call.name, @tagName(authority), reason, @tagName(outcome.decision) },
        );
    }
    carryApprovedAuthority(&outcome, authority, human_approval);
    return outcome;
}

fn fileMutationStillNoop(
    arena: Allocator,
    call: ToolCall,
    outcome: *command_admission.PermissionOutcome,
) !bool {
    const exec_auth = if (outcome.execution_authority) |*value| value else return false;
    switch (exec_auth.*) {
        .file_mutation => |*new_auth| {
            if (new_auth.prepared == null) {
                switch (try file_mutation.prepare(
                    arena,
                    call,
                    new_auth.input,
                    new_auth.policy_targets,
                    new_auth.edit_failure_detail,
                )) {
                    .prepared => |prep| new_auth.prepared = prep,
                    .semantic_failure => {},
                }
            }
            const prep = new_auth.prepared orelse return false;
            return file_mutation_contract.preparedMutationIsNoop(prep);
        },
        else => return false,
    }
}

fn carryApprovedAuthority(
    outcome: *command_admission.PermissionOutcome,
    authority: command_admission.ToolExecutionAuthority,
    human_approval: command_admission.HumanApprovalProvenance,
) void {
    if (human_approval.kind == .none or
        outcome.human_approval.kind != .none or
        outcome.tool_failure != null or
        outcome.decision.isDenied())
    {
        return;
    }
    outcome.decision = switch (human_approval.kind) {
        .once => .once,
        .always => .always,
        .none => unreachable,
    };
    outcome.human_approval = human_approval;
    if (authority != .file_mutation) return;
    const exec_auth = &(outcome.execution_authority orelse return);
    switch (exec_auth.*) {
        .file_mutation => |*new_auth| {
            new_auth.grant_offer = authority.file_mutation.grant_offer;
            if (human_approval.kind == .once) {
                new_auth.approved_once_grants = authority.file_mutation.approved_once_grants;
                if (authority.file_mutation.read_disclosure_required and
                    authority.file_mutation.approval_intent == .equality_disclosure)
                {
                    new_auth.read_disclosure_required = true;
                    new_auth.approval_intent = .equality_disclosure;
                }
            } else {
                new_auth.approved_always_read_grants = authority.file_mutation.approved_always_read_grants;
            }
        },
        else => {},
    }
}

fn commandAuthorityFingerprint(
    authority: command_admission.CommandExecutionAuthority,
) command_admission.AdmissionFingerprint {
    return switch (authority) {
        .direct_only => |fingerprint| fingerprint,
        .shell_allowed => |allowed| allowed.fingerprint,
    };
}

fn canonicalVisionPathCall(
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.VisionPathExecutionAuthority,
) !ToolCall {
    var request_arena = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer request_arena.deinit();
    const request = try vision_contracts.parse_vision_request(request_arena.allocator(), call.arguments_json);
    const paths = request.paths() orelse return error.InvalidToolArguments;
    if (paths.len != authority.targets.len) return error.InvalidToolArguments;

    const canonical_paths = try arena.alloc([]const u8, authority.targets.len);
    for (authority.targets, canonical_paths) |target, *canonical_path| {
        canonical_path.* = target.canonical_path;
    }

    var arguments: std.Io.Writer.Allocating = .init(arena);
    defer arguments.deinit();
    try arguments.writer.writeAll("{\"paths\":");
    try text_utils.writeJsonCompact(canonical_paths, &arguments.writer);
    try arguments.writer.writeAll(",\"focus\":");
    try text_utils.writeJsonCompact(request.focus, &arguments.writer);
    try arguments.writer.writeByte('}');
    return .{
        .id = call.id,
        .name = call.name,
        .arguments_json = try arguments.toOwnedSlice(),
    };
}

fn visionPathAuthoritiesEqual(
    expected: command_admission.VisionPathExecutionAuthority,
    actual: command_admission.VisionPathExecutionAuthority,
) bool {
    if (expected.targets.len != actual.targets.len) return false;
    for (expected.targets, actual.targets) |expected_target, actual_target| {
        if (!std.mem.eql(
            u8,
            expected_target.canonical_path,
            actual_target.canonical_path,
        ) or !std.meta.eql(expected_target.identity, actual_target.identity)) {
            return false;
        }
    }
    return true;
}

fn invalidLiveActionOutcome() command_admission.PermissionOutcome {
    return .{
        .decision = .policy_denied,
        .denial_reason = .policy_denied,
        .tool_failure = "live authority no longer matches the prepared action",
    };
}

fn requestFileMutationPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    return requestFileMutationPermissionOutcomeFromAdmission(
        input,
        arena,
        call,
        try resolveFileMutationAdmission(
            input,
            arena,
            call,
            permission_mode,
            local_grants,
        ),
    );
}

pub fn requestPreparedFileMutationPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    return requestFileMutationPermissionOutcomeFromAdmission(
        input,
        arena,
        call,
        try resolvePreparedFileMutationAdmission(
            input,
            arena,
            call,
            prepared,
            permission_mode,
            local_grants,
        ),
    );
}

fn requestFileMutationPermissionOutcomeFromAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    admission: FileMutationAdmission,
) !command_admission.PermissionOutcome {
    return switch (admission) {
        .resolved => |outcome| outcome,
        .prompt => |pending| blk: {
            const unavailable: command_admission.PermissionOutcome = pending.unavailable_review orelse .{
                .decision = .permission_required,
                .denial_reason = .permission_required,
                .requirement = if (fileMutationTargetsContainConfiguredAsk(
                    pending.authorization.policy_targets,
                ))
                    .configured_rule
                else
                    .approval_required,
            };
            const prompter = input.permission_prompter orelse break :blk unavailable;
            var authorization = pending.authorization;
            var request_view = try fileMutationPermissionRequest(
                "file_mutation",
                authorization,
            );
            if (pending.unavailable_review) |hold| request_view.explanation = hold.review_explanation;
            const review = if (authorization.prepared) |*prepared|
                &prepared.review
            else
                return error.RequestProjectionTooLarge;
            const shell_epoch = shell_snapshot.processOwner().approvalEpoch();
            const read_disclosure_only = authorization.read_disclosure_required and
                authorization.approval_intent == .equality_disclosure;
            if (permissionRequestVerdictOf(input, arena, call, request_view.label)) |verdict| {
                const hooked: command_admission.PermissionOutcome = switch (verdict) {
                    .allow => allow: {
                        authorization.approved_once_grants = try exactFileMutationGrants(
                            arena,
                            call.name,
                            authorization.policy_targets,
                            authorization.grant_offer,
                            read_disclosure_only,
                            shell_epoch,
                        );
                        break :allow .{
                            .decision = .once,
                            .execution_authority = .{ .file_mutation = authorization },
                            .human_approval = humanApprovalProvenance(.once, shell_epoch),
                        };
                    },
                    .deny => |reason| .{
                        .decision = .deny,
                        .denial_reason = .user_denied,
                        .feedback = try arena.print("A hook denied this request: {s}", .{reason}),
                    },
                    .stopped => |reason| .{
                        .decision = .deny,
                        .denial_reason = .user_denied,
                        .feedback = try arena.print("Request stopped: {s}", .{reason}),
                    },
                    .cancelled => .{
                        .decision = .deny,
                        .denial_reason = .user_denied,
                        .human_approval = humanApprovalProvenance(.deny, shell_epoch),
                    },
                };
                break :blk hooked;
            }
            var response = prompter.request(
                std.heap.c_allocator,
                request_view,
                call,
                review,
                authorization.grant_offer.?.grants,
            ) catch |err| switch (err) {
                error.PermissionPromptUnavailable => break :blk unavailable,
                error.OutOfMemory, error.Cancelled => return err,
                else => if (pending.unavailable_review != null) {
                    debug_trace.logf(
                        "permission",
                        "event=auto_review_unavailable_prompt_failed tool_name={s} call_id={s} err={s} kept=hold",
                        .{ call.name, call.id, @errorName(err) },
                    );
                    break :blk unavailable;
                } else return err,
            };
            defer response.deinit();
            if (response.decision == .once) {
                authorization.approved_once_grants = try exactFileMutationGrants(
                    arena,
                    call.name,
                    authorization.policy_targets,
                    authorization.grant_offer,
                    read_disclosure_only,
                    shell_epoch,
                );
            } else if (response.decision == .always and read_disclosure_only) {
                authorization.approved_always_read_grants = try exactTargetReadGrants(
                    arena,
                    authorization.policy_targets,
                    shell_epoch,
                );
            }
            var outcome: command_admission.PermissionOutcome = .{
                .decision = response.decision,
                .execution_authority = if (response.decision.isDenied()) null else .{
                    .file_mutation = authorization,
                },
                .human_approval = humanApprovalProvenance(response.decision, shell_epoch),
            };
            if (response.decision == .deny) {
                outcome.denial_reason = .user_denied;
            }
            outcome.feedback = try copyPermissionFeedback(arena, &response);
            break :blk outcome;
        },
    };
}

fn fileMutationPermissionRequest(
    label: []const u8,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) permission_request.RequestCloneError!permission_request.PermissionRequest {
    const prepared = authorization.prepared orelse
        return error.RequestProjectionTooLarge;
    const offer = authorization.grant_offer orelse
        return error.RequestProjectionTooLarge;
    const intent = authorization.approval_intent orelse
        return error.RequestProjectionTooLarge;
    const request: permission_request.PermissionRequest = .{
        .label = label,
        .file = .{
            .kind = prepared.kind,
            .intent = intent,
            .preview = prepared.preview,
            .scope = offer.scope,
        },
    };
    _ = try permission_request.fileRequestFootprint(request);
    return request;
}

fn ordinaryPermissionOutcome(decision: ToolPermissionDecision) command_admission.PermissionOutcome {
    return .{
        .decision = decision,
        .execution_authority = if (decision.isDenied()) null else .ordinary,
    };
}

fn visionPathExecutionAuthority(
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
) !?command_admission.VisionPathExecutionAuthority {
    if (!std.mem.eql(u8, call.name, "vision") or
        targets.len == 0 or
        !std.mem.eql(u8, targets[0].role, "image"))
    {
        return null;
    }
    const execution_targets = try arena.alloc(
        command_admission.VisionPathExecutionTarget,
        targets.len,
    );
    for (targets, execution_targets) |target, *execution_target| {
        if (!std.mem.eql(u8, target.role, "image")) {
            return error.InvalidToolArguments;
        }
        var source = image_attachments.openVisionRegularFile(target.path) catch
            return error.InvalidToolArguments;
        defer source.close();
        execution_target.* = .{
            .canonical_path = try arena.dupe(u8, target.path),
            .identity = source.identity,
        };
    }
    return .{ .targets = execution_targets };
}

fn visionPathPermissionTargets(
    arena: Allocator,
    authority: command_admission.VisionPathExecutionAuthority,
) ![]const permissions.PermissionCallTarget {
    const targets = try arena.alloc(
        permissions.PermissionCallTarget,
        authority.targets.len,
    );
    for (authority.targets, targets) |execution_target, *target| {
        target.* = .{
            .role = "image",
            .path = @constCast(execution_target.canonical_path),
        };
    }
    return targets;
}

fn bindVisionPathExecutionAuthority(
    outcome: command_admission.PermissionOutcome,
    vision_authority: ?command_admission.VisionPathExecutionAuthority,
) !command_admission.PermissionOutcome {
    const authority = vision_authority orelse return outcome;
    var bound = outcome;
    if (bound.execution_authority) |execution_authority| {
        switch (execution_authority) {
            .ordinary => bound.execution_authority = .{ .vision_paths = authority },
            .run_command, .file_mutation, .vision_paths => {},
        }
    }
    return bound;
}

fn permissionOutcomeForDecision(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    decision: ToolPermissionDecision,
    source: command_admission.ShellAuthorizationSource,
) !command_admission.PermissionOutcome {
    if (decision.isDenied()) return .{ .decision = decision };
    if (!builtin_tools_built or !try isRunCommandCall(input, arena, call)) {
        return ordinaryPermissionOutcome(decision);
    }
    const command_ctx = runCommandContext(input, arena, call) catch {
        return .{ .decision = .permission_required };
    };
    return shellPermissionOutcome(command_ctx, decision, source);
}

fn shellCallRequestsReload(arena: Allocator, call: ToolCall) bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments_json, .{}) catch return false;
    if (value != .object) return false;
    const args = (tool_args.unwrapRequest(arena, value.object) catch return false) orelse return false;
    const reload = args.get("reload") orelse return false;
    return reload == .bool and reload.bool;
}

fn withShellGrantEpoch(
    outcome: command_admission.PermissionOutcome,
    grant_epoch: ?u64,
) command_admission.PermissionOutcome {
    var bound = outcome;
    if (bound.execution_authority) |*authority| switch (authority.*) {
        .run_command => |*command| switch (command.*) {
            .shell_allowed => |*shell| shell.grant_epoch = grant_epoch,
            .direct_only => {},
        },
        else => {},
    };
    return bound;
}

fn shellPermissionOutcome(
    command_ctx: command_admission.CommandContext,
    decision: ToolPermissionDecision,
    source: command_admission.ShellAuthorizationSource,
) command_admission.PermissionOutcome {
    if (decision.isDenied()) return .{ .decision = decision };
    return .{
        .decision = decision,
        .execution_authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = source,
        } } },
    };
}

fn permissionOutcomeForResponse(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    response: *const permission_request.OwnedPermissionResponse,
    source: command_admission.ShellAuthorizationSource,
    shell_epoch: u64,
) !command_admission.PermissionOutcome {
    var outcome = try permissionOutcomeForDecision(
        input,
        arena,
        call,
        response.decision,
        source,
    );
    outcome.human_approval = humanApprovalProvenance(response.decision, shell_epoch);
    if (response.decision == .deny) outcome.denial_reason = .user_denied;
    outcome.feedback = try copyPermissionFeedback(arena, response);
    return outcome;
}

fn humanApprovalProvenance(
    decision: ToolPermissionDecision,
    shell_epoch: u64,
) command_admission.HumanApprovalProvenance {
    return .{
        .kind = switch (decision) {
            .once => .once,
            .always => .always,
            .deny, .policy_denied, .permission_required => .none,
        },
        .shell_epoch = shell_epoch,
    };
}

fn promptPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    auto_review_result: ?permission_auto_classifier.Result,
    label_override: ?[]const u8,
    unavailable_requirement: command_admission.PermissionRequirement,
    explanation: ?[]const u8,
) !command_admission.PermissionOutcome {
    var request = try interactivePermissionRequest(input, arena, call, label_override);
    request.explanation = explanation;
    const unavailable: command_admission.PermissionOutcome = .{
        .decision = .permission_required,
        .denial_reason = .permission_required,
        .requirement = unavailable_requirement,
        .auto_review_result = auto_review_result,
    };
    const prompter = input.permission_prompter orelse return unavailable;
    const shell_epoch = shell_snapshot.processOwner().approvalEpoch();
    const grant_offer = if (builtin_tools_built and try isRunCommandCall(input, arena, call))
        try exactApprovalLocalGrants(input, arena, call, &.{}, .ordinary, .{ .kind = .none, .shell_epoch = shell_epoch })
    else
        null;
    if (permissionRequestVerdictOf(input, arena, call, request.label)) |verdict| {
        var hooked = switch (verdict) {
            .allow => blk: {
                var outcome = try permissionOutcomeForDecision(input, arena, call, .once, .hook);
                if (outcome.decision == .once) outcome.human_approval = humanApprovalProvenance(.once, shell_epoch);
                break :blk outcome;
            },
            .deny => |reason| blk: {
                const hook_response = permission_request.OwnedPermissionResponse.init(
                    arena,
                    .deny,
                    try arena.print("A hook denied this request: {s}", .{reason}),
                );
                break :blk try permissionOutcomeForResponse(input, arena, call, &hook_response, .interactive_once, shell_epoch);
            },
            .stopped => |reason| blk: {
                const hook_response = permission_request.OwnedPermissionResponse.init(
                    arena,
                    .deny,
                    try arena.print("Request stopped: {s}", .{reason}),
                );
                break :blk try permissionOutcomeForResponse(input, arena, call, &hook_response, .interactive_once, shell_epoch);
            },
            .cancelled => blk: {
                const cancelled_response = permission_request.OwnedPermissionResponse.init(arena, .deny, null);
                break :blk try permissionOutcomeForResponse(input, arena, call, &cancelled_response, .interactive_once, shell_epoch);
            },
        };
        if (!shellCallRequestsReload(arena, call)) hooked = withShellGrantEpoch(hooked, shell_epoch);
        hooked.auto_review_result = auto_review_result;
        return hooked;
    }
    var response = prompter.request(
        std.heap.c_allocator,
        request,
        call,
        null,
        grant_offer,
    ) catch |err| switch (err) {
        error.PermissionPromptUnavailable => return unavailable,
        else => return err,
    };
    defer response.deinit();
    var outcome = try permissionOutcomeForResponse(
        input,
        arena,
        call,
        &response,
        if (response.decision == .always) .interactive_always else .interactive_once,
        shell_epoch,
    );
    if (!shellCallRequestsReload(arena, call)) {
        outcome = withShellGrantEpoch(outcome, shell_epoch);
    }
    outcome.auto_review_result = auto_review_result;
    return outcome;
}

fn requestWorkerPermission(
    raw: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    _: ToolCall,
    review: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const worker: *WorkerRuntime = @ptrCast(@alignCast(raw));
    return worker.requestPermissionBlockingWithReview(alloc, request, review);
}

pub fn workerPrompter(worker: *WorkerRuntime) permission_prompter.Prompter {
    return .{
        .context = @ptrCast(worker),
        .request_fn = requestWorkerPermission,
        .person_answers = true,
    };
}

fn copyPermissionFeedback(
    arena: Allocator,
    response: *const permission_request.OwnedPermissionResponse,
) !?[]const u8 {
    const feedback = response.feedback orelse return null;
    if (feedback.len == 0) return null;
    return @as([]const u8, try arena.dupe(u8, feedback));
}

fn defaultRunCommandPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
) command_admission.PermissionOutcome {
    const command_ctx = runCommandContext(input, arena, call) catch {
        return .{ .decision = .permission_required };
    };
    return switch (command_admission.defaultForRunCommand(
        arena,
        command_ctx,
        permission_mode,
    )) {
        .direct_only => |fingerprint| .{
            .decision = .once,
            .execution_authority = .{ .run_command = .{ .direct_only = fingerprint } },
        },
        .approval_required => |reason| if (reason == .unsafe_git and permission_mode == .auto)
            .{ .tool_failure = unsafe_git_hold_output }
        else
            .{ .decision = .permission_required },
    };
}

const unsafe_git_hold_output =
    "fx did not run this git command. It could not run git here with every program this repository's config " ++
    "names turned off, and plain git could start them. Inspect files with read_file, glob_files or grep_files, " ++
    "or ask the user to run git themselves.";

pub fn runCommandPlacement(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) Allocator.Error!?types.CommandPlacement {
    const context = runCommandContext(input, arena, call) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return context.placement;
}

pub fn runCommandContext(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !command_admission.CommandContext {
    if (!builtin_tools_built or !try isRunCommandCall(input, arena, call)) return error.NotRunCommand;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const command = try tool_args.requiredStringArg(args, "command");
    const execution_mode: command_admission.CommandExecutionMode =
        if (tool_args.optionalBoolArg(args, "tty") orelse false) .tty else .captured;
    const tool = registeredTool(input, call.name) orelse return error.NotRunCommand;
    const cwd = switch (tool.captured_command_host) {
        .workspace_clean => try arena.dupe(u8, input.workspace_root),
        .native => blk: {
            const cwd_arg = tool_args.nullablePlaceholderStringArg(args, "cwd") orelse ".";
            break :blk if (std.mem.eql(u8, cwd_arg, "."))
                try arena.dupe(u8, input.workspace_root)
            else
                try pathing.resolveWorkspaceOrExternalPath(arena, input.workspace_root, cwd_arg);
        },
    };
    const environment_value: command_environment.Environment = switch (tool.captured_command_host) {
        .workspace_clean => .workspace_clean,
        .native => try nativeCommandEnvironment(arena, args, execution_mode),
    };
    var refusal: sandbox_policy.Refusal = .{};
    const placed = try placeShellCommand(
        input.sandbox_policy,
        arena,
        input.workspace_root,
        command,
        tool.captured_command_host == .native,
        runnerRequest(args),
        &refusal,
    );
    return .{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.target.os.tag,
        .environment = environment_value,
        .execution_mode = execution_mode,
        .placement = placed.placement,
        .placement_profile = placed.profile,
        .sandbox = placed.launch,
    };
}

pub const PlaceError = sandbox_policy.PlaceError;

pub const refusal_prefix = "fx did not run this command: ";
const runner_not_prepared_text = refusal_prefix ++
    "remote setup did not prepare the built-in runner for this run. Run it again.";

pub const placement_changed_refusal = refusal_prefix ++
    "its sandbox placement changed after it was approved. Request it again.";

const tty_sandbox_reason = "a tty=true command cannot run in a sandbox. Run it without tty, or change the rule in ~/.fx/sandbox/config.json.";
const invalid_config_suffix = " Fix ~/.fx/sandbox/config.json, or turn off experimental.sandbox_execution.";

pub fn placeShellCommand(
    sandbox: ?*const sandbox_policy.Policy,
    arena: Allocator,
    workspace_root: []const u8,
    command: []const u8,
    native: bool,
    runner: ?sandbox_policy.Request,
    refusal: *sandbox_policy.Refusal,
) sandbox_policy.PlaceError!sandbox_policy.Placed {
    if (comptime host_target.is_wasm) return .{ .placement = .local };
    if (!native) {
        const remote = if (runner) |request| request == .remote else false;
        if (remote and sandbox != null) return error.RemoteRunnerUnavailable;
        return .{ .placement = .local };
    }
    const active = sandbox orelse return .{ .placement = .local };
    return active.place(arena, workspace_root, command, runner, refusal);
}

const RunFields = struct {
    tty: bool = false,
    shell: bool = false,
    reload: bool = false,
    profile_user: bool = false,
    runner: ?sandbox_policy.Request = null,
    cwd: ?[]const u8 = null,
};

fn cwdInsideRoot(arena: Allocator, workspace_root: []const u8, cwd_arg: ?[]const u8) Allocator.Error!bool {
    const resolved = pathing.resolveWorkspaceOrExternalPath(arena, workspace_root, cwd_arg orelse ".") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return pathing.pathInside(workspace_root, resolved);
}

pub fn shellRunRefusalTexts(
    arena: Allocator,
    sandbox: ?*const sandbox_policy.Policy,
    workspace_root: []const u8,
    command: []const u8,
    fields: RunFields,
    native: bool,
) Allocator.Error!?model_context_encoding.ModelAndDisplay {
    if (comptime host_target.is_wasm) return null;
    const active = sandbox orelse return null;
    var refusal: sandbox_policy.Refusal = .{};
    const placed = placeShellCommand(sandbox, arena, workspace_root, command, native, fields.runner, &refusal) catch |err| {
        return try placeErrorText(arena, active, err, refusal, fields.tty);
    };
    if (placed.placement == .local) return null;
    if (fields.shell) return .{ .model = try arena.dupe(u8, "shell applies only to local runs") };
    if (fields.reload) return .{ .model = try arena.dupe(u8, "reload applies only to local runs") };
    if (fields.profile_user) return .{ .model = try arena.dupe(u8, "profile applies only to local runs") };
    if (fields.tty) return .{ .model = try arena.dupe(u8, refusal_prefix ++ tty_sandbox_reason) };
    if (!try cwdInsideRoot(arena, workspace_root, fields.cwd)) {
        return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s}a remote run needs a cwd inside the workspace {f}.",
            .{ refusal_prefix, model_context_encoding.scalar(workspace_root) },
        );
    }
    return null;
}

pub fn placeErrorText(
    arena: Allocator,
    sandbox: *const sandbox_policy.Policy,
    err: sandbox_policy.PlaceError,
    refusal: sandbox_policy.Refusal,
    tty: bool,
) Allocator.Error!model_context_encoding.ModelAndDisplay {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SandboxConfigInvalid => return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s}{f}{s}",
            .{ refusal_prefix, model_context_encoding.scalar(sandbox.message()), invalid_config_suffix },
        ),
        error.SandboxLoginMissing => return .{ .model = try arena.dupe(u8, sandbox_policy.login_missing_text) },
        error.SandboxRunnerNotPrepared => return .{ .model = try arena.dupe(u8, runner_not_prepared_text) },
        error.RemoteRunnerUnavailable => return .{ .model = try arena.dupe(u8, refusal_prefix ++ "remote runners are not available in this host.") },
        error.SandboxWorkspaceUnresolved => return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s}the workspace folder {f} could not be resolved: {f}",
            .{ refusal_prefix, model_context_encoding.scalar(refusal.path), model_context_encoding.scalar(refusal.detail) },
        ),
        error.SandboxStateUnavailable => return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s}the sandbox state folder {f} could not be created: {f}",
            .{ refusal_prefix, model_context_encoding.scalar(refusal.path), model_context_encoding.scalar(refusal.detail) },
        ),
        error.SandboxProviderUnavailable => {
            if (tty) return .{ .model = try arena.dupe(u8, refusal_prefix ++ tty_sandbox_reason) };
            const reason = if (refusal.reason.len > 0) refusal.reason else sandbox.message();
            return try model_context_encoding.formatModelAndDisplay(
                arena,
                "{s}the sandbox provider cannot be used: {f}",
                .{ refusal_prefix, model_context_encoding.scalar(reason) },
            );
        },
    }
}

pub const ApprovedPlacement = struct {
    ctx: command_admission.CommandContext,
    reason: ?sandbox_policy.Reason,
};

pub fn launchlessRemote(command_ctx: command_admission.CommandContext) bool {
    return command_ctx.placement == .remote and command_ctx.sandbox == null;
}

pub fn placementAsApprovedWithReason(
    sandbox: ?*const sandbox_policy.Policy,
    arena: Allocator,
    workspace_root: []const u8,
    approved: command_admission.AdmissionFingerprint,
    command_ctx: command_admission.CommandContext,
    native: bool,
    runner: ?sandbox_policy.Request,
    refusal: *sandbox_policy.Refusal,
) sandbox_policy.PlaceError!?ApprovedPlacement {
    const placed = try placeShellCommand(sandbox, arena, workspace_root, command_ctx.command, native, runner, refusal);
    var placed_ctx = command_ctx;
    placed_ctx.placement = placed.placement;
    placed_ctx.placement_profile = placed.profile;
    placed_ctx.sandbox = placed.launch;
    if (!command_admission.keepsPlacement(approved, placed.placement, placed.profile)) return null;
    return .{ .ctx = placed_ctx, .reason = placed.reason };
}

pub fn placementAsApproved(
    sandbox: ?*const sandbox_policy.Policy,
    arena: Allocator,
    workspace_root: []const u8,
    approved: command_admission.AdmissionFingerprint,
    command_ctx: command_admission.CommandContext,
    native: bool,
    runner: ?sandbox_policy.Request,
) sandbox_policy.PlaceError!?command_admission.CommandContext {
    var refusal: sandbox_policy.Refusal = .{};
    const placed = (try placementAsApprovedWithReason(sandbox, arena, workspace_root, approved, command_ctx, native, runner, &refusal)) orelse return null;
    return placed.ctx;
}

pub fn traceRefusal(site: []const u8, text: []const u8) void {
    debug_trace.logf("permission", "event=shell_refused site={s} reason={f}", .{ site, text_utils.terminalSafe(text) });
}

fn commandCallRefusal(input: Input, arena: Allocator, call: ToolCall) !?model_context_encoding.ModelAndDisplay {
    if (comptime host_target.is_wasm) return null;
    const active = input.sandbox_policy orelse return null;
    const tool = registeredTool(input, call.name) orelse return null;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const command = try tool_args.requiredStringArg(args, "command");
    const fields: RunFields = .{
        .tty = tool_args.optionalBoolArg(args, "tty") orelse false,
        .shell = if (args.get("shell")) |value| std.meta.activeTag(value) != .null else false,
        .reload = tool_args.optionalBoolArg(args, "reload") orelse false,
        .profile_user = std.mem.eql(u8, tool_args.optionalStringArg(args, "profile") orelse "", "user"),
        .runner = runnerRequest(args),
        .cwd = tool_args.nullablePlaceholderStringArg(args, "cwd"),
    };
    const refusal = try shellRunRefusalTexts(arena, active, input.workspace_root, command, fields, tool.captured_command_host == .native);
    if (refusal) |texts| traceRefusal("admission", texts.display orelse texts.model);
    return refusal;
}

fn runnerRequest(args: std.json.ObjectMap) ?sandbox_policy.Request {
    const word = tool_args.optionalStringArg(args, "runner") orelse return null;
    if (std.mem.eql(u8, word, "local")) return .local;
    if (std.mem.eql(u8, word, "remote")) return .remote;
    return null;
}

fn nativeCommandEnvironment(
    arena: Allocator,
    args: std.json.ObjectMap,
    execution_mode: command_admission.CommandExecutionMode,
) !command_environment.Environment {
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    if (execution_mode == .tty) {
        if (try explicitTtyShell(arena, args)) |shell| {
            return shell_resolver.environmentForShellSpec(arena, configured, shell);
        }
    }
    const profile_raw = tool_args.nullablePlaceholderStringArg(args, "profile");
    const profile: ?command_environment.Profile = if (profile_raw) |raw|
        std.meta.stringToEnum(command_environment.Profile, raw) orelse
            return error.InvalidCommandProfile
    else
        null;
    return shell_resolver.environment(arena, configured, profile);
}

fn explicitTtyShell(
    arena: Allocator,
    args: std.json.ObjectMap,
) !?terminal_contracts.ShellSpec {
    var value = args.get("shell") orelse return null;
    if (value == .null or
        (value == .string and tool_args.isNullPlaceholderText(value.string)))
    {
        return null;
    }
    try tool_args.normalizeCompositeObjectValue(arena, &value);
    if (value != .object) return error.InvalidToolArguments;
    const kind = try tool_args.requiredStringArg(value.object, "kind");
    if (!std.mem.eql(u8, kind, "executable")) return error.InvalidToolArguments;
    return .{ .executable = .{
        .path = try tool_args.requiredStringArg(value.object, "path"),
        .clean_start = tool_args.optionalBoolArg(value.object, "clean_start") orelse false,
    } };
}

fn commandStateIdentity(
    arena: Allocator,
    command: command_admission.CommandContext,
) ![]const u8 {
    const identity = switch (command.execution_mode) {
        .captured => command.command,
        .tty => try command_environment.ttyPermissionCommandIdentity(
            arena,
            command.environment,
            command.command,
        ),
    };
    if (command.placement == .local) return identity;
    return command_environment.placementPermissionCommandIdentity(
        arena,
        command.placement,
        command.placement_profile,
        placementDestination(command),
        identity,
    );
}

fn placementDestination(command: command_admission.CommandContext) command_environment.Destination {
    const placed_launch = command.sandbox orelse return .setup;
    const built_in = placed_launch.builtin orelse return .provider;
    return .{ .project = built_in.project_id };
}

pub fn permissionStateKeyForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !session_permission_state.RuleKey {
    if (file_mutation_contract.isToolName(call.name)) {
        return error.PreparedFileMutationRequired;
    }
    if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
        const command = try runCommandContext(input, arena, call);
        const command_identity = try commandStateIdentity(arena, command);
        return session_permission_state.commandKeyV2(
            arena,
            command_identity,
            command.resolved_cwd,
            switch (command.execution_mode) {
                .captured => "foreground",
                .tty => "tty",
            },
            @tagName(command.target_os),
        );
    }

    var canonical: std.Io.Writer.Allocating = .init(arena);
    defer canonical.deinit();
    try writeIdentityField(&canonical.writer, "fx-permission-state-v1");
    var targets = try permissionTargetsForCall(input, arena, call);
    defer targets.deinit(arena);
    try writeIdentityField(&canonical.writer, call.name);
    try writeIdentityField(&canonical.writer, call.arguments_json);
    for (targets.items) |target| {
        try writeIdentityField(&canonical.writer, target.role);
        try writeIdentityField(&canonical.writer, target.path);
    }
    const bytes = try canonical.toOwnedSlice();
    return session_permission_state.RuleKey.init(.structured_tool, bytes);
}

fn commandPermissionIdentityForContext(
    arena: Allocator,
    command: command_admission.CommandContext,
) ![]const u8 {
    const identity = switch (command.execution_mode) {
        .captured => try command_environment.permissionCommandIdentity(
            arena,
            command.environment,
            command.command,
        ),
        .tty => try command_environment.ttyPermissionCommandIdentity(
            arena,
            command.environment,
            command.command,
        ),
    };
    if (command.placement == .local) return identity;
    return command_environment.placementPermissionCommandIdentity(
        arena,
        command.placement,
        command.placement_profile,
        placementDestination(command),
        identity,
    );
}

pub const PreparedPermissionStateAction = struct {
    key: session_permission_state.RuleKey,
    display_identity: []const u8,
};

pub fn preparePermissionStateAction(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !PreparedPermissionStateAction {
    if (!file_mutation_contract.isToolName(call.name)) {
        const request = try interactivePermissionRequest(input, arena, call, null);
        return .{
            .key = try permissionStateKeyForCall(input, arena, call),
            .display_identity = try arena.dupe(u8, request.label),
        };
    }

    var prepared_call = switch (try prepareFileMutationCall(arena, call, .{
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
    })) {
        .prepared => |prepared| prepared,
        .not_file_mutation => return error.PermissionStatePreparationFailed,
        .tool_failure => return error.PermissionStatePreparationFailed,
    };
    defer prepared_call.deinit(arena);
    const preflight = try preflightPreparedFileMutation(arena, call, &prepared_call, .{
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .permission_rules = input.permission_rules,
        .permission_mode = .ask,
        .can_prompt = true,
        .prepare_permission_identity = true,
    });
    const authorization = switch (preflight) {
        .allowed, .prompt, .permission_required => |authorization| authorization,
        .policy_denied => return error.PermissionStatePreparationDenied,
        .tool_failure => return error.PermissionStatePreparationFailed,
    };
    const prepared = authorization.prepared orelse
        return error.PermissionStatePreparationFailed;
    return .{
        .key = try permissionStateKeyForPreparedFileMutation(arena, prepared),
        .display_identity = try filePermissionStateDisplay(arena, prepared),
    };
}

fn permissionStateKeyForPreparedFileMutation(
    arena: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
) !session_permission_state.RuleKey {
    var canonical: std.Io.Writer.Allocating = .init(arena);
    defer canonical.deinit();
    try writeIdentityField(&canonical.writer, "fx-permission-state-file-v1");
    try writeIdentityField(&canonical.writer, prepared.tool_name);
    try writeIdentityField(&canonical.writer, &prepared.arguments_hash);
    try writeIdentityField(&canonical.writer, prepared.target_path);
    try writeIdentityField(&canonical.writer, @tagName(prepared.kind));
    switch (prepared.preimage) {
        .absent => try writeIdentityField(&canonical.writer, "preimage-absent"),
        .present => |preimage| {
            try writeIdentityField(&canonical.writer, "preimage-present");
            try writeIdentityField(&canonical.writer, &preimage.content_hash);
        },
    }
    var after_hash: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(prepared.after_content, &after_hash, .{});
    try writeIdentityField(&canonical.writer, &after_hash);
    for (prepared.policy_targets.items) |target| {
        try writeIdentityField(
            &canonical.writer,
            prepared.policy_targets.canonical_target_path[0..target.path_end],
        );
        try writeIdentityField(&canonical.writer, @tagName(target.kind));
        try writeIdentityField(&canonical.writer, @tagName(target.disposition));
        if (target.expected_identity) |identity| {
            try writeIdentityU64(&canonical.writer, identity.device);
            try writeIdentityU64(&canonical.writer, identity.inode);
            try writeIdentityField(&canonical.writer, @tagName(identity.kind));
        } else {
            try writeIdentityField(&canonical.writer, "identity-absent");
        }
    }
    const bytes = try canonical.toOwnedSlice();
    return session_permission_state.RuleKey.init(.file_mutation, bytes);
}

fn filePermissionStateDisplay(
    arena: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
) ![]const u8 {
    var after_hash: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(prepared.after_content, &after_hash, .{});
    const after_hex = std.fmt.bytesToHex(after_hash[0..8].*, .lower);
    return switch (prepared.preimage) {
        .absent => try arena.print(
            "{s} {s} preimage=absent after={s}",
            .{ prepared.tool_name, prepared.display_path, &after_hex },
        ),
        .present => |preimage| blk: {
            const before_hex = std.fmt.bytesToHex(
                preimage.content_hash[0..8].*,
                .lower,
            );
            break :blk try arena.print(
                "{s} {s} preimage={s} after={s}",
                .{ prepared.tool_name, prepared.display_path, &before_hex, &after_hex },
            );
        },
    };
}

fn writeIdentityU64(writer: *std.Io.Writer, value: u64) !void {
    var bytes: [@sizeOf(u64)]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .big);
    try writeIdentityField(writer, &bytes);
}

fn writeIdentityField(writer: *std.Io.Writer, value: []const u8) !void {
    const value_len = std.math.cast(u64, value.len) orelse
        return error.InvalidPermissionIdentity;
    var length: [@sizeOf(u64)]u8 = undefined;
    std.mem.writeInt(u64, &length, value_len, .big);
    try writer.writeAll(&length);
    try writer.writeAll(value);
}

fn interactivePermissionRequest(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    label_override: ?[]const u8,
) !permission_request.PermissionRequest {
    if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
        const context = try runCommandContext(input, arena, call);
        if (label_override) |label| {
            return .{
                .label = label,
                .amendment_allowed = true,
            };
        }
        return .{
            .label = try tool_presentation.formatRunCommandPermissionLabel(
                arena,
                context.command,
            ),
            .command = try command_environment.formatApprovalCommand(
                arena,
                context.environment,
                context.command,
            ),
            .amendment_allowed = true,
        };
    }
    const tool_arguments_preview = if (isAvailableDynamicTool(input, call.name)) blk: {
        const encoded = try text_utils.encodeTerminalSafe(
            arena,
            call.arguments_json,
            permission_request.max_tool_arguments_preview_bytes,
        );
        break :blk encoded.bytes;
    } else null;
    return .{
        .label = label_override orelse try tool_presentation.formatPermissionLabel(
            arena,
            input.tool_registry,
            call,
        ),
        .tool_arguments_preview = tool_arguments_preview,
    };
}

fn formatVisionPathPermissionLabel(
    arena: Allocator,
    authority: command_admission.VisionPathExecutionAuthority,
) ![]const u8 {
    var label_len: usize = "vision ".len;
    for (authority.targets, 0..) |target, index| {
        if (index > 0) label_len = std.math.add(usize, label_len, ", ".len) catch
            return error.RequestProjectionTooLarge;
        label_len = std.math.add(usize, label_len, target.canonical_path.len) catch
            return error.RequestProjectionTooLarge;
        if (label_len > diff_mod.max_encoded_label_bytes) {
            return error.RequestProjectionTooLarge;
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try out.writer.writeAll("vision ");
    for (authority.targets, 0..) |target, index| {
        if (index > 0) try out.writer.writeAll(", ");
        try out.writer.writeAll(target.canonical_path);
    }
    return try out.toOwnedSlice();
}

fn noninteractivePermissionRequired(call: ToolCall, reason: []const u8) ToolPermissionDecision {
    debug_trace.logf(
        "core",
        "tool permission unavailable mode=headless approval_required=true reason={s} tool={s}",
        .{ reason, call.name },
    );
    return .permission_required;
}

const supported_shells_text = blk: {
    const names = @typeInfo(shell_resolver.ShellKind).@"enum".field_names;
    var text: []const u8 = "";
    for (names, 0..) |name, index| {
        if (index > 0) text = text ++ ", ";
        text = text ++ name;
    }
    break :blk text;
};

fn shellResolutionFailureMessageTexts(
    arena: Allocator,
    call: ToolCall,
    err: anyerror,
) !?model_context_encoding.ModelAndDisplay {
    const headline = switch (err) {
        error.UnsupportedShell => "Unsupported shell",
        error.RelativeShellPath => "Shell path must be absolute",
        error.MissingLoginShell => return .{ .model = try arena.print(
            "Missing login shell; supported shells: {s}",
            .{supported_shells_text},
        ) },
        else => return null,
    };
    if (try shellPathForFailureMessage(arena, call)) |shell_path| {
        return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s} \"{f}\"; supported shells: {s}",
            .{ headline, model_context_encoding.scalar(shell_path), supported_shells_text },
        );
    }
    return .{ .model = try arena.print(
        "{s}; supported shells: {s}",
        .{ headline, supported_shells_text },
    ) };
}

const invalid_tool_arguments_failure = "The tool arguments are not valid for this call.";
const duplicate_vision_path_failure = "Vision paths must reference different files; two paths resolve to the same file.";

pub fn permissionTargetResolutionFailureMessageTexts(
    arena: Allocator,
    call: ToolCall,
    err: anyerror,
) !?model_context_encoding.ModelAndDisplay {
    if (try shellResolutionFailureMessageTexts(arena, call, err)) |msg| return msg;
    if (err == error.DuplicateVisionPath) return .{ .model = try arena.dupe(u8, duplicate_vision_path_failure) };
    if (err == error.InvalidToolArguments) return .{ .model = try arena.dupe(u8, invalid_tool_arguments_failure) };
    const reason: ?[]const u8 = switch (err) {
        error.FileNotFound => "Path not found",
        error.NotDir => "Path is not a directory",
        error.AccessDenied, error.PermissionDenied => "Access denied for path",
        error.PathOutsideWorkspace => "Path is outside the workspace",
        error.SymLinkLoop,
        error.NameTooLong,
        error.BadPathName,
        error.InputOutput,
        error.HomeNotSet,
        error.InvalidPath,
        error.WorkspaceUnavailable,
        => null,
        else => return null,
    };
    const path_arg = try targetPathForFailureMessage(arena, call);
    if (reason) |text| {
        return if (path_arg) |path|
            try model_context_encoding.formatModelAndDisplay(arena, "{s}: {f}", .{ text, model_context_encoding.scalar(path) })
        else
            .{ .model = try arena.dupe(u8, text) };
    }
    return if (path_arg) |path|
        try model_context_encoding.formatModelAndDisplay(arena, "Cannot resolve path \"{f}\": {s}", .{ model_context_encoding.scalar(path), @errorName(err) })
    else
        .{ .model = try arena.print("Cannot resolve tool target path: {s}", .{@errorName(err)}) };
}

fn shellPathForFailureMessage(arena: Allocator, call: ToolCall) !?[]const u8 {
    const raw = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const args = (try tool_args.unwrapRequest(arena, raw)) orelse raw;
    const shell = explicitTtyShell(arena, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    } orelse return null;
    return switch (shell) {
        .executable => |value| if (value.path.len > 0) value.path else null,
        .user_login => null,
    };
}

fn targetPathForFailureMessage(arena: Allocator, call: ToolCall) !?[]const u8 {
    const raw = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const args = (try tool_args.unwrapRequest(arena, raw)) orelse raw;
    const is_file_tool = permissions.allowsExternalPath(call.name);
    const primary_key: []const u8 = if (is_file_tool) "path" else "cwd";
    const secondary_key: []const u8 = if (is_file_tool) "cwd" else "path";
    if (tool_args.optionalStringArg(args, primary_key)) |primary| {
        if (primary.len > 0) return primary;
    }
    if (tool_args.optionalStringArg(args, secondary_key)) |secondary| {
        if (secondary.len > 0) return secondary;
    }
    return null;
}

fn permissionTargetsForCall(input: Input, arena: Allocator, call: ToolCall) !permissions.PermissionCallTargets {
    if (call.toolbox_lookup) |lookup| {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        items[0] = .{ .role = "target", .path = try arena.dupe(u8, lookup.target) };
        return .{ .items = items };
    }
    if (isAvailableDynamicTool(input, call.name)) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        items[0] = .{ .role = "target", .path = try arena.dupe(u8, call.name) };
        return .{ .items = items };
    }
    if (registeredWebSearchTarget(input, call.name)) |target_name| {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer arena.free(items);
        items[0] = .{
            .role = "target",
            .path = try arena.dupe(u8, target_name),
        };
        return .{ .items = items };
    }
    const tool = registeredTool(input, call.name) orelse return error.UnsupportedTool;
    if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer arena.free(items);
        items[0] = .{
            .role = "target",
            .path = try commandPermissionTarget(input, arena, call),
        };
        return .{ .items = items };
    }
    if (tool.executor_kind == .host) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer arena.free(items);
        items[0] = .{ .role = "target", .path = try arena.dupe(u8, call.name) };
        return .{ .items = items };
    }
    var permission_call = call;
    if (std.mem.eql(u8, permission_call.name, "shell")) {
        permission_call.name = "shell";
    }
    return permissions.permissionTargetsForCallInScope(
        arena,
        accessScope(input),
        permission_call,
        tool.permission_target_kind,
    );
}

fn commandPermissionTarget(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) ![]u8 {
    const context = try runCommandContext(input, arena, call);
    const identity = try commandPermissionIdentityForContext(
        arena,
        context,
    );
    return arena.print(
        "{s}::{s}",
        .{ context.resolved_cwd, identity },
    );
}

fn sessionGrantsAllowAll(grants: []const PermissionGrant, tool_name: []const u8, targets: []const permissions.PermissionCallTarget) ?u64 {
    var first_epoch: u64 = 0;
    for (targets, 0..) |target, index| {
        const match = permissions.sessionGrantMatch(grants, tool_name, target.path) orelse return null;
        if (index == 0) first_epoch = match.shell_epoch;
    }
    return first_epoch;
}

pub fn permissionTargetForCall(input: Input, arena: Allocator, call: ToolCall) ![]const u8 {
    if (isAvailableDynamicTool(input, call.name)) return arena.dupe(u8, call.name);
    if (registeredWebSearchTarget(input, call.name)) |target_name| return arena.dupe(u8, target_name);
    const tool = registeredTool(input, call.name) orelse return error.UnsupportedTool;
    if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
        return commandPermissionTarget(input, arena, call);
    }
    if (tool.executor_kind == .host) return arena.dupe(u8, call.name);
    return permissions.permissionTargetForCallInScope(
        arena,
        accessScope(input),
        call,
        tool.permission_target_kind,
    );
}

pub fn permissionTargetForLiveAuthority(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) ![]const u8 {
    return permissionTargetForCall(input, arena, call) catch |err| {
        if (!recoverableExistingPathResolutionFailure(err)) return err;
        const tool = registeredTool(input, call.name) orelse return err;
        if (tool.permission_target_kind != .path_existing) {
            return err;
        }
        return permissions.missingPathTargetForCallInScope(
            arena,
            accessScope(input),
            call,
        ) catch |fallback_err| {
            if (!recoverableExistingPathResolutionFailure(fallback_err)) {
                return fallback_err;
            }
            return permissions.unresolvedPathTargetForCallInScope(
                arena,
                accessScope(input),
                call,
            );
        };
    };
}

fn recoverableExistingPathResolutionFailure(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        => true,
        else => false,
    };
}

fn isAvailableDynamicTool(input: Input, name: []const u8) bool {
    return tool_mcp_runtime.isAvailableDynamicTool(.{
        .is_registered_tool = registeredTool(input, name) != null,
        .advertised_dynamic_tool_names = input.advertised_dynamic_tool_names,
        .runtime = input.mcp_runtime,
    }, name);
}

const test_admission_registry = tool_dispatch.Registry{ .tools = &.{
    test_builtin_tools.glob_files,
    test_builtin_tools.shell,
    test_builtin_tools.shell,
    test_builtin_tools.monitor,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
} };

fn testInputWithClassifier(
    worker: *WorkerRuntime,
    classifier: permission_auto_classifier.Classifier,
) Input {
    return .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .worker = worker,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
        .auto_classifier = classifier,
        .permission_review_turn = testReviewTurn(),
    };
}

const test_review_tool_calls = [_]ToolCall{
    .{ .id = "test-review", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf test\"}" },
};
const test_review_root_messages = [_][]const u8{"test root request"};

fn testReviewTurn() permission_auto_classifier.ReviewTurnContext {
    return .{
        .model = "openai/gpt-5",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &test_review_tool_calls },
        .target_call_id = "test-review",
        .origin = .root,
        .trusted_root_context = test_review_root_messages[0],
    };
}

const SequencePrompter = struct {
    decisions: []const ToolPermissionDecision,
    calls: usize = 0,
    intents: [4]?file_mutation_contract.FileApprovalIntent = .{ null, null, null, null },

    fn request(
        raw: *anyopaque,
        alloc: Allocator,
        req: permission_request.PermissionRequest,
        _: ToolCall,
        _: ?*const diff_mod.FileReview,
        _: ?[]const PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const idx = @min(self.calls, self.decisions.len - 1);
        if (req.file) |f| {
            if (self.calls < self.intents.len) self.intents[self.calls] = f.intent;
        }
        self.calls += 1;
        return permission_request.OwnedPermissionResponse.init(alloc, self.decisions[idx], null);
    }

    fn prompter(self: *@This()) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request };
    }
};

const ExternalRetargetFixture = struct {
    tmp: std.testing.TmpDir,
    workspace: []u8,
    ext_a: []u8,
    ext_b: []u8,

    fn init(alloc: Allocator, existing_ext_b_files: []const []const u8) !ExternalRetargetFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "workspace");
        try tmp.dir.createDirPath(std.testing.io, "ext_a");
        try tmp.dir.createDirPath(std.testing.io, "ext_b");
        for (existing_ext_b_files) |sub_path| {
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = "existing\n" });
        }
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        const ext_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_a");
        errdefer alloc.free(ext_a);
        const ext_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_b");
        errdefer alloc.free(ext_b);
        try tmp.dir.symLink(std.testing.io, ext_a, "workspace/link", .{ .is_directory = true });
        return .{ .tmp = tmp, .workspace = workspace, .ext_a = ext_a, .ext_b = ext_b };
    }

    fn deinit(self: *ExternalRetargetFixture, alloc: Allocator) void {
        alloc.free(self.ext_b);
        alloc.free(self.ext_a);
        alloc.free(self.workspace);
        self.tmp.cleanup();
    }

    fn retargetToB(self: *ExternalRetargetFixture) !void {
        try self.tmp.dir.deleteFile(std.testing.io, "workspace/link");
        try self.tmp.dir.symLink(std.testing.io, self.ext_b, "workspace/link", .{ .is_directory = true });
    }

    fn writeNoteCall(self: *const ExternalRetargetFixture, arena: Allocator, id: []const u8) !ToolCall {
        return .{
            .id = id,
            .name = "write_file",
            .arguments_json = try arena.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"x\\n\"}}", .{self.workspace}),
        };
    }
};

const ExternalNoopFixture = struct {
    tmp: std.testing.TmpDir,
    workspace: []u8,
    external: []u8,
    ext_b: ?[]u8 = null,
    secret_path: []u8,
    link_path: ?[]u8 = null,
    rules: [1]types.PermissionRule,

    fn init(alloc: Allocator) !ExternalNoopFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "workspace");
        try tmp.dir.createDirPath(std.testing.io, "external");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "external/secret.txt", .data = "same\n" });
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
        errdefer alloc.free(external);
        const secret_path = try std.Io.Dir.path.join(alloc, &.{ external, "secret.txt" });
        errdefer alloc.free(secret_path);
        return .{
            .tmp = tmp,
            .workspace = workspace,
            .external = external,
            .secret_path = secret_path,
            .rules = .{.{
                .permission = @constCast("read_file"),
                .pattern = @constCast("*"),
                .action = .ask,
            }},
        };
    }

    fn initWithRetarget(alloc: Allocator) !ExternalNoopFixture {
        var fx = try init(alloc);
        errdefer fx.deinit(alloc);
        try fx.tmp.dir.createDirPath(std.testing.io, "ext_b");
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ext_b/secret.txt", .data = "same\n" });
        fx.ext_b = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, "ext_b");
        try fx.tmp.dir.symLink(std.testing.io, fx.external, "workspace/link", .{ .is_directory = true });
        fx.link_path = try std.Io.Dir.path.join(alloc, &.{ fx.workspace, "link", "secret.txt" });
        return fx;
    }

    fn deinit(self: *ExternalNoopFixture, alloc: Allocator) void {
        if (self.link_path) |path| alloc.free(path);
        alloc.free(self.secret_path);
        if (self.ext_b) |path| alloc.free(path);
        alloc.free(self.external);
        alloc.free(self.workspace);
        self.tmp.cleanup();
    }

    fn input(self: *ExternalNoopFixture, worker: *WorkerRuntime, seq: *SequencePrompter) Input {
        var result = testInputWithClassifier(worker, permission_auto_classifier.Classifier.disabled());
        result.workspace_root = self.workspace;
        result.permission_prompter = seq.prompter();
        result.permission_rules = .{ .rules = &self.rules };
        return result;
    }

    fn overwriteSecret(self: *ExternalNoopFixture, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "external/secret.txt", .data = data });
    }

    fn retargetToB(self: *ExternalNoopFixture) !void {
        try self.tmp.dir.deleteFile(std.testing.io, "workspace/link");
        try self.tmp.dir.symLink(std.testing.io, self.ext_b.?, "workspace/link", .{ .is_directory = true });
    }
};
