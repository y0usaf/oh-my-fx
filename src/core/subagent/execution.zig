const std = @import("std");
const managed_execution = @import("../execution/managed_execution.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const runtime_deps = @import("../agent/runtime/deps.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const authority_mod = @import("authority.zig");
const approval_registry_mod = @import("approval_registry.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const live_metrics = @import("live_metrics.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const session = @import("../session/session.zig");
const session_adapter = @import("../session/session_adapter.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const session_child_store = @import("../session/session_child_store.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const types = @import("../shared/types.zig");
const history_range = @import("../shared/history_range.zig");

const Allocator = std.mem.Allocator;

const unannounced_approval_feedback = "fx could not tell your parent about this request, so it was refused.";

const unheld_approval_feedback = "fx could not hold this request for your parent's answer, so it was refused.";

pub const unshown_approval_feedback = "fx could not show this request, so it was refused.";

pub fn resolveLiveToolActionFor(
    resolver: *authority_mod.Resolver,
    child_id: []const u8,
    user_mode: ?types.PermissionMode,
    alloc: Allocator,
    call: types.ToolCall,
    workspace_root: []const u8,
    target: []const u8,
    target_kind: tool_dispatch.PermissionTargetKind,
) !runtime_deps.ResolvedLiveToolAuthority {
    const snapshot = if (user_mode) |mode|
        try resolver.resolveForUser(alloc, child_id, mode)
    else
        try resolver.resolve(alloc, child_id);
    const decision = try authority_mod.decideToolAuthority(
        alloc,
        snapshot.view(),
        workspace_root,
        call.name,
        target,
        target_kind,
    );
    const permission_state = try alloc.create(session_permission_state.State);
    permission_state.* = snapshot.permission_state;
    return .{
        .authority = .{
            .generation = snapshot.generation,
            .root_id = snapshot.root_id,
            .tools = snapshot.tools,
            .integrations = snapshot.integrations,
            .rules = snapshot.rules,
            .grants = snapshot.grants,
            .permission_state = permission_state,
            .permission_mode = snapshot.permission_mode,
        },
        .decision = switch (decision) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
            .unavailable => .unavailable,
        },
    };
}

pub const TurnPreferences = struct {
    provider: @import("../config/model_provider.zig").ProviderId = .gateway,
    model: []const u8,
    effort: types.ReasoningEffort,
    ultrafast_mode: bool = false,
};

pub const CaptureRequest = struct {
    child_id: []const u8,
    parent_id: []const u8,
    source_id: []const u8,
    preferences: TurnPreferences,
};

pub const RunOutcome = enum { completed, awaiting_approval, paused };

pub const ServiceError = error{
    OutOfMemory,
    AdmissionFailed,
    ProviderFailed,
    Cancelled,
    ReceiverRestarting,
};

pub const Services = struct {
    context: ?*anyopaque = null,
    bind_fn: ?*const fn (
        ?*anyopaque,
        *TurnContext,
        *std.atomic.Value(bool),
    ) ServiceError!void = null,
    capture_fn: *const fn (
        ?*anyopaque,
        Allocator,
        CaptureRequest,
    ) ServiceError!domain.AdmissionSnapshot,
    run_fn: *const fn (
        ?*anyopaque,
        *TurnContext,
        domain.QueuedMessage,
        domain.AdmissionSnapshot,
        *std.atomic.Value(bool),
    ) ServiceError!RunOutcome,

    pub fn bind(self: Services, turn: *TurnContext, cancel: *std.atomic.Value(bool)) ServiceError!void {
        const bind_fn = self.bind_fn orelse return;
        return bind_fn(self.context, turn, cancel);
    }

    pub fn capture(
        self: Services,
        alloc: Allocator,
        request: CaptureRequest,
    ) ServiceError!domain.AdmissionSnapshot {
        return self.capture_fn(self.context, alloc, request);
    }

    pub fn run(
        self: Services,
        turn: *TurnContext,
        message: domain.QueuedMessage,
        admission: domain.AdmissionSnapshot,
        cancel: *std.atomic.Value(bool),
    ) ServiceError!RunOutcome {
        return self.run_fn(self.context, turn, message, admission, cancel);
    }
};

pub const CommitError = error{
    OutOfMemory,
    InvalidWorkId,
    TurnAlreadyCommitted,
    SessionCommitFailed,
};

pub const HostedRelease = struct {
    count: std.atomic.Value(u32) = .init(0),
    released: std.Io.Event = .unset,

    pub fn hold(self: *HostedRelease) void {
        _ = self.count.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *HostedRelease) void {
        self.released.set(io_mod.getIo());
        _ = self.count.fetchSub(1, .release);
    }

    pub fn held(self: *const HostedRelease) bool {
        return self.count.load(.acquire) > 0;
    }

    pub fn waitReleased(self: *HostedRelease, timeout_ms: i64) bool {
        const deadline = io_mod.milliTimestamp() + timeout_ms;
        while (true) {
            if (!self.held()) return true;
            if (io_mod.milliTimestamp() >= deadline) return false;
            self.released.reset();
            if (!self.held()) return true;
            self.released.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .raw = .fromMilliseconds(50),
                .clock = .awake,
            } }) catch {};
        }
    }
};

fn offeredChildGrant(call_name: []const u8, target: []const u8) types.PermissionGrant {
    return .{
        .tool_name = @constCast(call_name),
        .target_path = @constCast(target),
        .shell_epoch = shell_snapshot.processOwner().approvalEpoch(),
    };
}

pub const TurnContext = struct {
    alloc: Allocator,
    runtime: session.SessionRuntime,
    worker: worker_runtime.WorkerRuntime = .{},
    hosted_worker: ?*worker_runtime.WorkerRuntime = null,
    hosted_release: ?*HostedRelease = null,
    managed_executions: managed_execution.Runtime,
    child: ?*session_adapter.Session,
    live_authority: ?*authority_mod.Resolver = null,
    approval_registry: ?*approval_registry_mod.Registry = null,
    approval_worker_route: ?approval_registry_mod.WorkerRoute = null,
    child_id: ?[]const u8 = null,
    child_name: ?[]const u8 = null,
    child_purpose: ?[]const u8 = null,
    active_work_id: ?[]const u8 = null,
    phase_context: ?*anyopaque = null,
    phase_fn: ?*const fn (
        *anyopaque,
        []const u8,
        []const u8,
        child_state.Phase,
    ) anyerror!void = null,
    begin_context: ?*anyopaque = null,
    begin_fn: ?*const fn (*anyopaque) bool = null,
    taken_fn: ?*const fn (*anyopaque) void = null,
    approval_note_context: ?*anyopaque = null,
    approval_note_fn: ?*const fn (*anyopaque, []const u8, []const u8, []const u8) bool = null,
    live_metrics: ?*live_metrics.LiveMetrics = null,
    failure_diagnostic: ?types.ModelFailureDiagnostic = null,
    committed: bool = false,
    workspace_capture: ?turn_capture.Target = null,
    capture_cancel: ?*const std.atomic.Value(bool) = null,
    turn_capture: turn_capture.TurnCapture = .{},
    capture_lock: std.Io.Mutex = .init,

    pub fn init(
        alloc: Allocator,
        child: *session_adapter.Session,
        max_history_turns: usize,
    ) !TurnContext {
        var restored = try child.restore(alloc);
        defer restored.deinit(alloc);
        var runtime = session.SessionRuntime{ .max_history_turns = max_history_turns };
        errdefer runtime.deinit(alloc);
        try runtime.restoreWithPermissionState(
            alloc,
            restored.language,
            restored.history,
            restored.permission_state orelse .{},
        );
        return .{
            .alloc = alloc,
            .runtime = runtime,
            .managed_executions = managed_execution.Runtime.init(alloc),
            .child = child,
        };
    }

    pub fn initHosted(alloc: Allocator, max_history_turns: usize) TurnContext {
        return .{
            .alloc = alloc,
            .runtime = .{ .max_history_turns = max_history_turns },
            .managed_executions = managed_execution.Runtime.init(alloc),
            .child = null,
        };
    }

    fn workspaceCaptureContext(self: *TurnContext) ?turn_capture.Context {
        if (comptime !turn_capture.supported) return null;
        const target = self.workspace_capture orelse return null;
        return target.context(self.child orelse return null, self.capture_cancel);
    }

    pub fn capturesWorkspace(self: *TurnContext) bool {
        return self.workspaceCaptureContext() != null;
    }

    pub fn startWorkspaceCapture(self: *TurnContext, fresh: bool, step: runtime_deps.AgentRuntimeDeps.WorkspaceCaptureStep) void {
        if (comptime !turn_capture.supported) return;
        if (step == .settle) return self.turn_capture.settle();
        const context = self.workspaceCaptureContext() orelse return;
        switch (step) {
            .begin => self.turn_capture.begin(context, fresh),
            .capture => self.turn_capture.start(context, &self.capture_lock),
            .settle => unreachable,
        }
    }

    pub fn reachWorkspace(self: *TurnContext, dir: []const u8, tool_name: []const u8) void {
        if (comptime !turn_capture.supported) return;
        const context = self.workspaceCaptureContext() orelse return;
        self.turn_capture.reach(context, dir, tool_name, &self.capture_lock);
    }

    pub fn isHosted(self: *const TurnContext) bool {
        return self.child == null;
    }

    pub fn hostedTurnBegins(self: *TurnContext) bool {
        const begin = self.begin_fn orelse return true;
        return begin(self.begin_context orelse return true);
    }

    pub fn hostedTurnTaken(self: *TurnContext) void {
        const taken = self.taken_fn orelse return;
        taken(self.begin_context orelse return);
    }

    pub fn deinit(self: *TurnContext) void {
        if (self.hosted_release) |hosted| hosted.release();
        self.managed_executions.deinit();
        self.worker.deinit(self.alloc);
        self.runtime.deinit(self.alloc);
        self.turn_capture.deinit();
        self.* = undefined;
    }

    pub fn setFailureDiagnostic(
        self: *TurnContext,
        code: []const u8,
        detail: []const u8,
    ) void {
        if (self.failure_diagnostic != null) return;
        self.failure_diagnostic = failureDiagnosticValue(code, detail);
    }

    pub fn failureDiagnostic(self: *const TurnContext) ?types.ModelFailureDiagnostic {
        return self.failure_diagnostic;
    }

    pub fn sessionRuntime(self: *TurnContext) *session.SessionRuntime {
        return &self.runtime;
    }

    pub fn beginTurn(self: *TurnContext) !void {
        const child = self.child orelse return;
        try child.beginTurn();
    }

    pub fn childCapability(
        self: *TurnContext,
    ) !*session_child_store.SessionChildCapability {
        const child = self.child orelse return error.ChildCapabilityUnavailable;
        return child.childCapability();
    }

    pub fn workerRuntime(self: *TurnContext) *worker_runtime.WorkerRuntime {
        return self.hosted_worker orelse &self.worker;
    }

    pub fn managedExecutionRuntime(self: *TurnContext) *managed_execution.Runtime {
        return &self.managed_executions;
    }

    pub fn appendLiveText(_: *TurnContext, _: []const u8) void {}

    pub fn appendLiveEvent(
        _: *TurnContext,
        _: worker_runtime.WorkerEvent,
    ) void {}

    pub fn resolveLiveAuthority(
        self: *TurnContext,
        alloc: Allocator,
    ) authority_mod.Error!authority_mod.Snapshot {
        const resolver = self.live_authority orelse
            return error.HostAuthorityUnavailable;
        return resolver.resolve(
            alloc,
            self.child_id orelse return error.ChildNotAttached,
        );
    }

    pub fn liveToolAuthorityProvider(
        self: *TurnContext,
    ) runtime_deps.LiveToolAuthorityProvider {
        return .{ .context = self, .resolve_fn = resolveLiveToolAction };
    }

    pub fn toolActivityRecorder(self: *TurnContext) runtime_deps.ToolActivityRecorder {
        return .{ .context = self, .record_fn = recordToolActivity };
    }

    pub fn permissionPrompter(self: *TurnContext) permission_prompter.Prompter {
        return .{ .context = self, .request_fn = requestChildPermission, .parent_checks = true };
    }

    fn requestChildPermission(
        raw: *anyopaque,
        alloc: Allocator,
        request: permission_request.PermissionRequest,
        call: types.ToolCall,
        review: ?*const @import("../output/diff.zig").FileReview,
        grant_offer: ?[]const types.PermissionGrant,
    ) !permission_request.OwnedPermissionResponse {
        const self: *TurnContext = @ptrCast(@alignCast(raw));
        const child_id = self.child_id orelse return error.ChildNotAttached;
        const work_id = self.active_work_id orelse return error.StaleRequest;
        const prepared = approval_registry_mod.preparedRequestFingerprint(request);
        const grant = offeredChildGrant(call.name, request.command orelse call.name);
        var context = PermissionObservation{
            .turn = self,
            .stable_id = approval_registry_mod.stableApprovalId(
                child_id,
                work_id,
                prepared,
            ),
            .call = call,
            .grants = grant_offer orelse &.{grant},
        };
        return self.workerRuntime().requestPermissionBlockingObserved(
            alloc,
            request,
            review,
            .{ .context = &context, .observe_fn = PermissionObservation.observe },
        ) catch |err| switch (err) {
            error.PermissionRegistrationFailed, error.PermissionCapacityExceeded => return permission_request.OwnedPermissionResponse.init(
                alloc,
                .deny,
                try alloc.dupe(u8, if (context.note_failed) unannounced_approval_feedback else unheld_approval_feedback),
            ),
            else => return err,
        };
    }

    const PermissionObservation = struct {
        turn: *TurnContext,
        stable_id: [64]u8,
        call: types.ToolCall,
        note_failed: bool = false,
        grants: []const types.PermissionGrant,

        fn observe(
            raw: *anyopaque,
            _: *worker_runtime.WorkerRuntime,
            request: permission_request.PermissionRequest,
        ) error{
            OutOfMemory,
            PermissionRegistrationFailed,
            PermissionCapacityExceeded,
        }!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.turn.registerApproval(
                self.turn.alloc,
                &self.stable_id,
                request,
                self.call,
                self.grants,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.CapacityExceeded => error.PermissionCapacityExceeded,
                else => error.PermissionRegistrationFailed,
            };
            if (self.turn.approval_note_fn) |note| {
                const child_id = self.turn.child_id orelse return;
                const context = self.turn.approval_note_context orelse return;
                if (!note(context, child_id, self.turn.child_name orelse child_id, request.label)) {
                    self.note_failed = true;
                    if (self.turn.approval_registry) |registry| registry.withdraw(&self.stable_id);
                    return error.PermissionRegistrationFailed;
                }
                if (self.turn.approval_registry) |registry| registry.markNoted(&self.stable_id);
            }
        }
    };

    fn resolveLiveToolAction(
        raw: *anyopaque,
        alloc: Allocator,
        call: types.ToolCall,
        workspace_root: []const u8,
        target: []const u8,
        target_kind: tool_dispatch.PermissionTargetKind,
    ) !runtime_deps.ResolvedLiveToolAuthority {
        const self: *TurnContext = @ptrCast(@alignCast(raw));
        const resolver = self.live_authority orelse return error.HostAuthorityUnavailable;
        return resolveLiveToolActionFor(
            resolver,
            self.child_id orelse return error.ChildNotAttached,
            null,
            alloc,
            call,
            workspace_root,
            target,
            target_kind,
        );
    }

    fn recordToolActivity(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: runtime_deps.ToolActivityPhase,
    ) !void {}

    pub fn registerApproval(
        self: *TurnContext,
        alloc: Allocator,
        stable_request_id: []const u8,
        request: permission_request.PermissionRequest,
        call: types.ToolCall,
        grants: []const types.PermissionGrant,
    ) (approval_registry_mod.Error || authority_mod.Error)!void {
        const registry = self.approval_registry orelse
            return error.RegistryClosed;
        const worker_route = self.approval_worker_route orelse
            return error.RegistryClosed;
        const child_id = self.child_id orelse return error.ChildNotAttached;
        const work_id = self.active_work_id orelse return error.StaleRequest;
        var authority = try self.resolveLiveAuthority(alloc);
        defer authority.deinit(alloc);
        try self.transitionPhase(work_id, .awaiting_approval);
        registry.registerTool(
            stable_request_id,
            child_id,
            authority.root_id,
            work_id,
            request,
            call,
            grants,
            worker_route,
            io_mod.milliTimestamp(),
        ) catch |err| {
            try self.transitionPhase(work_id, .running);
            return err;
        };
        debug_trace.eventf("subagent", "approval_wait_registered", .{}, "child={s} work_id={s}", .{ child_id, work_id });
    }

    fn transitionPhase(
        self: *TurnContext,
        work_id: []const u8,
        phase: child_state.Phase,
    ) approval_registry_mod.Error!void {
        const apply = self.phase_fn orelse return error.CommitFailed;
        apply(
            self.phase_context orelse return error.CommitFailed,
            self.child_id orelse return error.CommitFailed,
            work_id,
            phase,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CommitFailed,
        };
    }

    pub fn commit(self: *TurnContext, work_id: []const u8, turn: types.HistoryTurn) CommitError!void {
        if (self.child == null) return error.SessionCommitFailed;
        if (self.committed) return error.TurnAlreadyCommitted;
        try self.appendCommittedHistory(work_id, turn);
        self.committed = true;
    }

    fn appendCommittedHistory(self: *TurnContext, work_id: []const u8, turn: types.HistoryTurn) CommitError!void {
        var committed_turn = session.dupeHistoryTurn(self.alloc, turn) catch
            return error.OutOfMemory;
        defer session.freeHistoryTurn(self.alloc, committed_turn);
        session.copyWorkIdToTurn(self.alloc, &committed_turn, work_id) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidWorkId, error.ConflictingWorkId => error.InvalidWorkId,
            };
        };
        var prepared = self.runtime.prepareHistoryEntry(self.alloc, committed_turn) catch
            return error.OutOfMemory;
        var prepared_owned = true;
        defer if (prepared_owned) session.freeHistoryTurn(self.alloc, prepared);
        const child = self.child orelse return error.SessionCommitFailed;
        if (comptime turn_capture.supported) {
            if (self.workspaceCaptureContext()) |context| _ = self.turn_capture.end(context, &self.capture_lock);
        }
        child.prepareTurn(&prepared) catch |err| return commitFailed(child, work_id, "prepare", err);
        const capture_token = self.turn_capture.token();
        const committed = if (capture_token) |token|
            child.commitTurnWithCaptures(prepared, self.runtime.languageSnapshot(), token)
        else
            child.commitTurn(prepared, self.runtime.languageSnapshot());
        committed catch |err| return commitFailed(child, work_id, "commit", err);
        self.turn_capture.committed(capture_token);
        self.runtime.commitPreparedHistoryEntry(self.alloc, prepared);
        prepared_owned = false;
    }

    pub fn commitContextCompaction(
        self: *TurnContext,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        const child = self.child orelse return error.SessionCommitFailed;
        var prefix: ?types.HistoryTurn = if (active_prefix) |value|
            try session.dupeHistoryTurn(self.alloc, .{ .assistant = value })
        else
            null;
        defer if (prefix) |value| session.freeHistoryTurn(self.alloc, value);
        if (prefix) |*value| {
            try session.copyWorkIdToTurn(self.alloc, value, self.active_work_id orelse return error.InvalidWorkId);
        }
        const prepared = try session.prepareCompactedHistory(self.alloc, self.runtime.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(self.runtime.agent.history.items) });
        errdefer types.freeHistoryTurnSlice(self.alloc, prepared);
        try child.commitCompaction(summary, prefix != null, retained_from);
        self.runtime.commitCompactedHistory(self.alloc, prepared);
    }
};

fn commitFailed(child: *session_adapter.Session, work_id: []const u8, stage: []const u8, err: anyerror) CommitError {
    debug_trace.logf("subagent", "child turn dropped child_id={s} work_id={s} stage={s} err={s}", .{ child.id(), work_id, stage, @errorName(err) });
    return if (err == error.OutOfMemory) error.OutOfMemory else error.SessionCommitFailed;
}

pub fn failureDiagnosticValue(code: []const u8, detail: []const u8) types.ModelFailureDiagnostic {
    const max_bytes = types.ModelFailureDiagnostic.max_bytes;
    const prefix = text_utils.utf8PrefixByBytes(code, max_bytes);
    const safe_detail = if (text_utils.isTerminalSafe(detail))
        text_utils.utf8PrefixByBytes(detail, max_bytes -| prefix.len -| 2)
    else
        "";
    if (safe_detail.len == 0) return types.ModelFailureDiagnostic.init(prefix);
    var buffer: [max_bytes]u8 = undefined;
    const text = buffer[0 .. prefix.len + 2 + safe_detail.len];
    @memcpy(text[0..prefix.len], prefix);
    @memcpy(text[prefix.len..][0..2], ": ");
    @memcpy(text[prefix.len + 2 ..], safe_detail);
    return types.ModelFailureDiagnostic.init(text);
}
