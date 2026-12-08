const std = @import("std");
const execution_observation = @import("../agent/runtime/observation.zig");
const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
const approval_registry = @import("approval_registry.zig");
const reports = @import("reports.zig");
const authority = @import("authority.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const managed_owner = @import("managed_owner.zig");
const session_adapter = @import("../session/session_adapter.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const live_metrics = @import("live_metrics.zig");
const activity_status = @import("../output/activity_status.zig");
const quiet_notice = @import("../execution/quiet_notice.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const model_contract = @import("model_contract.zig");
const refusal = @import("refusal.zig");
const start_test_controls = @import("start_test_controls.zig");
const end_test_controls = @import("end_test_controls.zig");
const close_test_controls = @import("close_test_controls.zig");
const publish_test_controls = @import("publish_test_controls.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const testing_event = @import("../shared/testing_event.zig");
const profiles = @import("../profiles/profiles.zig");
const started_with_mod = @import("../profiles/started_with.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const model_provider = @import("../config/model_provider.zig");
const permissions = @import("../permissions/permissions.zig");
const permission_request = @import("../permissions/permission_request.zig");
const session = @import("../session/session.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const session_store = @import("../session/session_store.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const toolbox_core = @import("../tooling/toolbox.zig");
const types = @import("../shared/types.zig");
const usage_ledger = @import("usage_ledger.zig");

const Allocator = std.mem.Allocator;

const MailSenders = std.EnumSet(types.MessageAuthor);

const MailRead = enum { this_turn, next_turn };

const sender_sentences = std.EnumArray(types.MessageAuthor, []const u8).init(.{
    .user = "The user sent a message.",
    .parent = "The agent that started you sent a message.",
    .child = "A report or message arrived.",
});
const reads_now_one = "It follows this result.";
const reads_now_several = "They follow this result.";
const reads_next_one = "It starts your next turn once this one ends, so end your turn to read it.";
const reads_next_several = "They start your next turn once this one ends, so end your turn to read them.";
const answer_user_first = "Answer the user in text first, then call wait again if you still need a report.";
const nothing_can_arrive = "No subagent is working and no message is waiting, so no report or message will arrive. If shell returned running, call shell with action interact and the session_id from that result. Otherwise continue, or end your turn.";
const answer_owed = "You have not answered the user's message yet, so wait returned at once. " ++ answer_user_first;
const held_wait_prefix = "{\"ok\":true,\"result\":\"" ++ answer_owed ++ "\"";

fn mailArrivedText(alloc: Allocator, senders: MailSenders, read: MailRead) ![]u8 {
    const named: MailSenders = if (senders.count() == 0) .initOne(.child) else senders;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    var authors = named.iterator();
    while (authors.next()) |author| {
        try text.appendSlice(alloc, sender_sentences.get(author));
        try text.append(alloc, ' ');
    }
    const several = named.count() > 1;
    try text.appendSlice(alloc, switch (read) {
        .this_turn => if (several) reads_now_several else reads_now_one,
        .next_turn => if (several) reads_next_several else reads_next_one,
    });
    if (read == .this_turn and named.contains(.user)) {
        try text.append(alloc, ' ');
        try text.appendSlice(alloc, answer_user_first);
    }
    if (!named.contains(.child)) try text.appendSlice(alloc, " No subagent report arrived.");
    return text.toOwnedSlice(alloc);
}

fn userAnswerOwed(turn_messages: []const types.ChatMessage, held_wait_id: ?[]const u8) bool {
    var replied_since = false;
    var index = turn_messages.len;
    while (index > 0) {
        index -= 1;
        const message = turn_messages[index];
        switch (message.role) {
            .assistant => {
                if (std.mem.trim(u8, message.content orelse "", " \t\r\n").len > 0) return false;
                replied_since = true;
            },
            .tool => if (replied_since and isHeldWait(message, held_wait_id)) return false,
            .user => if (runtime_execution_memory.isUserSteering(message)) return true,
            else => {},
        }
    }
    return false;
}

fn isHeldWait(message: types.ChatMessage, held_wait_id: ?[]const u8) bool {
    const held = held_wait_id orelse return false;
    const id = message.tool_call_id orelse return false;
    if (!std.mem.eql(u8, id, held)) return false;
    return std.mem.startsWith(u8, message.content orelse "", held_wait_prefix);
}

pub const Defaults = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    conversation_language: session.ConversationLanguage,
};

pub const ChildRunner = struct {
    context: ?*anyopaque = null,
    bind_fn: ?*const fn (
        ?*anyopaque,
        *execution.TurnContext,
        *std.atomic.Value(bool),
    ) execution.ServiceError!void = null,
    run_fn: *const fn (
        ?*anyopaque,
        *execution.TurnContext,
        domain.QueuedMessage,
        domain.AdmissionSnapshot,
        *std.atomic.Value(bool),
    ) execution.ServiceError!execution.RunOutcome = unavailableChildRun,
    restart_waits_fn: ?*const fn (?*anyopaque) bool = null,
};

fn unavailableChildRun(
    _: ?*anyopaque,
    _: *execution.TurnContext,
    _: domain.QueuedMessage,
    _: domain.AdmissionSnapshot,
    _: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    return error.ProviderFailed;
}

fn quietNoteText(
    writer: *std.Io.Writer,
    command: []const u8,
    quiet_ms: u64,
    activity: quiet_notice.Activity,
) std.Io.Writer.Error!void {
    try writer.print("fx: my command `{s}` has had no output for ", .{command});
    try activity_status.writeElapsed(writer, @intCast(quiet_ms / std.time.ms_per_s));
    if (quiet_notice.activityDetail(activity)) |detail| {
        try writer.print(", {s}. Message me to check on it, or stop me.", .{detail});
    } else {
        try writer.writeAll(". It may still be working, or it may be hung. Message me to check on it, or stop me.");
    }
}

pub const ReportSink = struct {
    context: ?*anyopaque = null,
    post_fn: *const fn (?*anyopaque, *Runtime, Delivery) PostReportError!void,
    mail_waiting_fn: ?*const fn (?*anyopaque, *Runtime) bool = null,

    pub fn post(self: ReportSink, host: *Runtime, delivery: Delivery) PostReportError!void {
        return self.post_fn(self.context, host, delivery);
    }

    pub fn mailWaiting(self: ReportSink, host: *Runtime) bool {
        const waiting = self.mail_waiting_fn orelse return false;
        return waiting(self.context, host);
    }
};

pub const Delivery = union(enum) {
    report: reports.Report,
    message: reports.Message,
};

pub const PostReportError = error{ OutOfMemory, AgentGone, QueueFull, ReceiverRestarting };

pub const ProgressSink = struct {
    context: *anyopaque,
    publish_fn: *const fn (*anyopaque, types.SubagentStatus) void,

    pub fn publish(self: ProgressSink, status: types.SubagentStatus) void {
        self.publish_fn(self.context, status);
    }
};

pub const ModelOverrideResolver = struct {
    context: ?*anyopaque = null,
    resolve_fn: *const fn (
        ?*anyopaque,
        Allocator,
        []const u8,
    ) Allocator.Error!model_contract.ModelCatalogMatch,

    pub fn resolve(
        self: ModelOverrideResolver,
        alloc: Allocator,
        raw_model: []const u8,
    ) Allocator.Error!model_contract.ModelCatalogMatch {
        return self.resolve_fn(self.context, alloc, raw_model);
    }
};

pub const ApprovalCheck = struct {
    context: *anyopaque,
    check_fn: *const fn (*anyopaque, Allocator, types.ToolCall) anyerror!?[]const u8,
};

pub const UnansweredApprovalCheck = struct {
    context: *anyopaque,
    check_fn: *const fn (*anyopaque, Allocator, []const u8, types.ToolCall) anyerror!?[]const u8,
};

const unanswered_cancelled_approval_feedback = "The prompt was cancelled before this request was answered.";

const unchecked_approval_feedback = "fx could not check this request against your parent's permissions, so it was refused.";

const stopped_approval_feedback = "Your parent stopped you before answering this request. Do not retry it.";

const parent_closed_approval_feedback = "Your parent closed you before answering this request. Do not retry it.";

const user_closed_approval_feedback = "The person closed you before this request was answered. Do not retry it.";

const unanswered_approval_feedback = "Your parent ended its turn without answering, so this request was refused.";

pub const ExecuteOptions = struct {
    observer: ?*execution_observation.Observer = null,
    caller_id: []const u8,
    invocation_id: []const u8,
    parent_permission_mode: types.PermissionMode = .yolo,
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    defaults: Defaults,
    max_result_bytes: usize,
    timestamp_ms: i64,
    identity_epoch: u64 = 0,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    caller_worker: ?*worker_runtime.WorkerRuntime = null,
    turn_messages: []const types.ChatMessage = &.{},
    approval_check: ?ApprovalCheck = null,
    progress: ?ProgressSink = null,
    model_capability_resolver: ?model_capabilities.Resolver = null,
    model_override_resolver: ?ModelOverrideResolver = null,
};

pub const ManagedExecutionResult = struct {
    pending: bool = false,
    success: bool,
    body: []u8,
    final_status: ?types.SubagentStatus = null,
    started: bool = false,
};

pub const Runtime = struct {
    alloc: Allocator,
    children: *child_state.V2Children,
    root_id: []u8,
    host_authority: authority.HostResolver,
    child_runner: ChildRunner,
    report_sink: ?ReportSink = null,
    approvals: approval_registry.Registry,
    authority_resolver: authority.Resolver,
    profile_cache: ?authority.ProfileCache = null,
    managed: managed_owner.Owner,
    admission_mutex: std.Io.Mutex = .init,
    pending: std.ArrayList(Pending) = .empty,
    busy: std.ArrayList([]u8) = .empty,
    quiet_changed: std.Io.Condition = .init,
    closing_changed: std.Io.Condition = .init,
    work_calls: std.ArrayList(WorkCall) = .empty,
    user_dropped: std.ArrayList(UserDrop) = .empty,
    user_closed: std.ArrayList([]u8) = .empty,
    turn_works: std.ArrayList(TurnWork) = .empty,
    closing: std.ArrayList(Closing) = .empty,
    closed_unseen: std.ArrayList([]u8) = .empty,
    closed_waiting: std.atomic.Value(bool) = .init(false),
    test_batch_roster_error: if (@import("builtin").is_test) ?anyerror else void = if (@import("builtin").is_test) null else {},
    held_continues: std.ArrayList(HeldContinue) = .empty,
    continues_held: std.atomic.Value(bool) = .init(false),
    start_waits: std.ArrayList(*StartWait) = .empty,
    waiter_mutex: std.Io.Mutex = .init,
    waiter: ?*worker_runtime.WorkerRuntime = null,
    held_wait_id: ?[]u8 = null,
    owner_has_parent: bool = false,
    team_note: ?[]u8 = null,
    team_turn: u64 = 0,
    team_mutex: std.Io.Mutex = .init,
    usage_ledger: usage_ledger.Ledger = .{},

    pub fn create(
        alloc: Allocator,
        children: *child_state.V2Children,
        host_authority: authority.HostResolver,
        child_runner: ChildRunner,
    ) !*Runtime {
        const root_id = children.parent.id();
        try domain.validateId(root_id);
        const runtime = try alloc.create(Runtime);
        errdefer alloc.destroy(runtime);
        const owned_root = try alloc.dupe(u8, root_id);
        errdefer alloc.free(owned_root);
        runtime.* = .{
            .alloc = alloc,
            .children = children,
            .root_id = owned_root,
            .host_authority = host_authority,
            .child_runner = child_runner,
            .approvals = undefined,
            .authority_resolver = undefined,
            .managed = undefined,
        };
        runtime.approvals = .{
            .alloc = alloc,
        };
        runtime.profile_cache = .{ .alloc = alloc, .roots = .{ .home = io_mod.homeDir(), .workspace_root = children.workspace } };
        runtime.authority_resolver = .{
            .children = children,
            .root_id = runtime.root_id,
            .host = host_authority,
            .profiles = &runtime.profile_cache.?,
        };
        runtime.managed = runtime.managedOwnerValue();
        runtime.managed.on_end = .{ .context = runtime, .end_fn = workEnded };
        errdefer runtime.approvals.deinit();
        errdefer runtime.managed.deinit();
        try runtime.managed.recoverInterrupted();
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        self.managed.deinit();
        if (self.team_note) |note| self.alloc.free(note);
        for (self.pending.items) |*item| {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=host_closed", .{ item.child_id, item.work.id });
            item.deinit(self.alloc);
        }
        self.pending.deinit(self.alloc);
        for (self.busy.items) |id| self.alloc.free(id);
        self.busy.deinit(self.alloc);
        for (self.work_calls.items) |*call| call.deinit(self.alloc);
        self.work_calls.deinit(self.alloc);
        for (self.user_dropped.items) |drop| self.alloc.free(drop.child_id);
        self.user_dropped.deinit(self.alloc);
        for (self.user_closed.items) |name| self.alloc.free(name);
        self.user_closed.deinit(self.alloc);
        for (self.turn_works.items) |*work| work.deinit(self.alloc);
        self.turn_works.deinit(self.alloc);
        for (self.closing.items) |entry| {
            debug_trace.eventf("mailbox", "close_dropped", .{}, "child={s} reason=host_closed", .{entry.id});
            self.alloc.free(entry.id);
        }
        self.closing.deinit(self.alloc);
        for (self.closed_unseen.items) |id| self.alloc.free(id);
        self.closed_unseen.deinit(self.alloc);
        for (self.held_continues.items) |*held| {
            debug_trace.eventf("mailbox", "continue_dropped", .{}, "child={s} work_id={s} reason=host_closed", .{ held.child_id, held.work_id });
            held.deinit(self.alloc);
        }
        self.held_continues.deinit(self.alloc);
        self.start_waits.deinit(self.alloc);
        if (self.held_wait_id) |id| self.alloc.free(id);
        self.usage_ledger.deinit(self.alloc);
        self.approvals.deinit();
        if (self.profile_cache) |*cache| cache.deinit();
        self.alloc.free(self.root_id);
        const alloc = self.alloc;
        self.* = undefined;
        alloc.destroy(self);
    }

    pub fn closeTree(self: *Runtime) void {
        self.managed.closeTree();
        debug_trace.eventf("mailbox", "tree_closed", .{}, "owner={s}", .{self.ownerName()});
    }

    pub fn trackUsage(self: *Runtime) void {
        self.usage_ledger.enable();
    }

    pub fn noteChildTurnStarted(self: *Runtime, child_id: []const u8, name: ?[]const u8) Allocator.Error!void {
        try self.usage_ledger.begin(self.alloc, child_id, name);
    }

    pub fn noteChildUsage(self: *Runtime, child_id: []const u8, usage: types.Usage) void {
        self.usage_ledger.add(child_id, usage);
    }

    pub fn usageSnapshot(self: *Runtime, alloc: Allocator) Allocator.Error![]usage_ledger.Entry {
        return self.usage_ledger.snapshot(alloc);
    }

    pub fn interruptApprovalWaits(self: *Runtime) usize {
        const count = self.managed.interruptApprovalWaits();
        debug_trace.eventf("mailbox", "approval_waits_interrupted", .{}, "owner={s} count={d}", .{ self.ownerName(), count });
        return count;
    }

    pub fn rebindHost(
        self: *Runtime,
        host_context: ?*anyopaque,
        host_authority: authority.HostResolver,
    ) void {
        self.host_authority = host_authority;
        self.child_runner.context = host_context;
        if (self.report_sink) |*sink| sink.context = host_context;
        self.authority_resolver.children = self.children;
        self.authority_resolver.root_id = self.root_id;
        self.authority_resolver.host = host_authority;
        self.managed.children = self.children;
        self.managed.state_store.children = self.children;
        self.managed.services.context = self;
        self.managed.on_end = .{ .context = self, .end_fn = workEnded };
        self.managed.authority_resolver = &self.authority_resolver;
        self.managed.approvals = &self.approvals;
        self.managed.approval_note = .{ .context = self, .note_fn = noteApprovalHook };
    }

    pub fn openChildSession(self: *Runtime, child_id: []const u8) !*session_adapter.Session {
        return managed_owner.openChildForAgent(&self.managed, child_id);
    }

    pub const ChildListing = struct {
        id: []u8,
        name: []u8,
        profile: []u8,
        purpose: []u8,
        last_outcome: ?child_state.Outcome = null,
    };

    pub fn listChildren(self: *Runtime, alloc: Allocator) ![]ChildListing {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        var count: usize = 0;
        for (registry.children) |child| {
            if (self.closingIndexLocked(child.id) == null) count += 1;
        }
        const listing = try alloc.alloc(ChildListing, count);
        var filled: usize = 0;
        errdefer {
            for (listing[0..filled]) |entry| freeListed(alloc, entry);
            alloc.free(listing);
        }
        for (registry.children) |child| {
            if (self.closingIndexLocked(child.id) != null) continue;
            const id = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id);
            const name = try alloc.dupe(u8, child.agentName() orelse "");
            errdefer alloc.free(name);
            const profile = try alloc.dupe(u8, child.profile orelse profiles.main_name);
            errdefer alloc.free(profile);
            listing[filled] = .{
                .id = id,
                .name = name,
                .profile = profile,
                .purpose = try alloc.dupe(u8, child.purpose orelse ""),
                .last_outcome = child.last_outcome,
            };
            filled += 1;
        }
        return listing;
    }

    pub fn freeChildListing(alloc: Allocator, listing: []ChildListing) void {
        for (listing) |entry| freeListed(alloc, entry);
        alloc.free(listing);
    }

    fn freeListed(alloc: Allocator, entry: ChildListing) void {
        alloc.free(entry.id);
        alloc.free(entry.name);
        alloc.free(entry.profile);
        alloc.free(entry.purpose);
    }

    pub const TraceChild = struct {
        id: []u8,
        phase: child_state.Phase,
        last_outcome: ?child_state.Outcome,
        last_failure: []u8,
        closing: bool,
    };

    pub fn traceChildren(self: *Runtime, alloc: Allocator) ![]TraceChild {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        const listing = try alloc.alloc(TraceChild, registry.children.len);
        var filled: usize = 0;
        errdefer {
            for (listing[0..filled]) |entry| freeTraced(alloc, entry);
            alloc.free(listing);
        }
        for (registry.children) |child| {
            const id = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id);
            const failure = if (child.last_failure) |*diagnostic| diagnostic.view() else "";
            listing[filled] = .{
                .id = id,
                .phase = child.phase,
                .last_outcome = child.last_outcome,
                .last_failure = try alloc.dupe(u8, failure),
                .closing = self.closingIndexLocked(child.id) != null,
            };
            filled += 1;
        }
        return listing;
    }

    fn freeTraceChildren(alloc: Allocator, listing: []TraceChild) void {
        for (listing) |entry| freeTraced(alloc, entry);
        alloc.free(listing);
    }

    fn freeTraced(alloc: Allocator, entry: TraceChild) void {
        alloc.free(entry.id);
        alloc.free(entry.last_failure);
    }

    pub fn childHistory(self: *Runtime, alloc: Allocator, child_id: []const u8) ![]types.HistoryTurn {
        return self.children.parent.store.childHistory(alloc, child_id);
    }

    pub fn childTitle(self: *Runtime, alloc: Allocator, child_id: []const u8) !?[]u8 {
        return self.children.parent.store.childTitle(alloc, child_id);
    }

    pub const UserTurnAdmission = struct {
        admission: domain.AdmissionSnapshot,
        instructions: []u8,

        pub fn deinit(self: *UserTurnAdmission, alloc: Allocator) void {
            self.admission.deinit(alloc);
            alloc.free(self.instructions);
            self.* = undefined;
        }
    };

    pub fn admitUserTurn(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        permission_mode: types.PermissionMode,
    ) !UserTurnAdmission {
        const instructions = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(alloc);
            defer registry.deinit(alloc);
            const child = registry.findById(child_id) orelse return error.ChildUnavailable;
            if (child.agentName() == null) return error.OneOffChild;
            break :blk try alloc.dupe(u8, child.instructions());
        };
        errdefer alloc.free(instructions);
        var preferences = try managed_owner.readChildPreferences(&self.managed, child_id);
        defer preferences.deinit(self.managed.alloc);
        var snapshot = try self.authority_resolver.resolveForUser(alloc, child_id, permission_mode);
        defer snapshot.deinit(alloc);
        const admission = try admissionFrom(alloc, .{
            .child_id = child_id,
            .parent_id = self.managed.state_store.parent_id,
            .source_id = self.managed.state_store.parent_id,
            .preferences = managed_owner.turnPreferencesForDurable(preferences),
        }, &snapshot);
        return .{ .admission = admission, .instructions = instructions };
    }

    pub fn authorityResolver(self: *Runtime) *authority.Resolver {
        return &self.authority_resolver;
    }

    pub fn issueOperationIdentity(
        self: *Runtime,
        invocation_id: []const u8,
    ) u64 {
        _ = self;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("model");
        hash.update(&.{0});
        hash.update(invocation_id);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return std.mem.readInt(u64, digest[0..8], .little) | 1;
    }

    pub fn executeManaged(
        self: *Runtime,
        alloc: Allocator,
        request: *model_contract.Request,
        options: ExecuteOptions,
    ) !ManagedExecutionResult {
        const identity_epoch = if (options.identity_epoch != 0)
            options.identity_epoch
        else
            self.issueOperationIdentity(options.invocation_id);
        const operation_id = try operationIdAlloc(
            alloc,
            options.invocation_id,
            identity_epoch,
        );
        defer alloc.free(operation_id);
        const from_root = std.mem.eql(u8, options.caller_id, self.root_id);

        switch (request.*) {
            .wait => return self.waitForMail(alloc, options),
            .status => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.statusOf(alloc, request.status.agent);
            },
            .stop => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.stopChild(alloc, request.stop.agent);
            },
            .close => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return switch (request.close) {
                    .one => |agent| self.closeNamed(alloc, agent),
                    .many => |agents_list| self.closeMany(alloc, agents_list),
                };
            },
            .approve => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.answerApproval(alloc, request.approve.agent, .once, null, options.approval_check);
            },
            .deny => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.answerApproval(alloc, request.deny.agent, .deny, request.deny.message, null);
            },
            .message => {},
        }
        if (request.toParent()) return self.messageParent(alloc, request.message.message, options, from_root);
        if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });

        var profile_arena = std.heap.ArenaAllocator.init(alloc);
        defer profile_arena.deinit();
        var profiled = options;
        var model_override = request.override();
        var started_with: ?started_with_mod.StartedWith = null;
        if (model_override.profile) |name| {
            const profile = switch (try loadChildProfile(profile_arena.allocator(), self.profile_cache.?.roots, name)) {
                .rejected => |failure| return self.encodeManaged(alloc, failure),
                .loaded => |value| value,
            };
            if (!std.mem.eql(u8, profile.name, profiles.main_name)) started_with = started_with_mod.of(&profile);
            if (model_override.model == null) model_override.model = profile.model;
            if (model_override.effort == null) {
                if (profile.effort) |effort| profiled.defaults.effort = effort;
            }
        }
        const resolved_model: ?[]const u8 = switch (try resolveOverrideModel(alloc, model_override, profiled)) {
            .rejected => |failure| return self.encodeManaged(alloc, failure),
            .accepted => |model| model,
        };
        if (request.override().model == null) {
            if (model_override.model) |raw| profiled.defaults.model = resolved_model orelse raw;
        }
        if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
        const fingerprint = model_contract.requestFingerprint(request.*);
        if (self.managed.feedbackReplay(operation_id, fingerprint)) |replay| {
            return switch (replay) {
                .receipt => |delivery| self.encodeManaged(alloc, model_contract.feedbackResult(delivery)),
                else => self.refuse(alloc, .operation_conflict),
            };
        }
        try self.rememberCall(operation_id, options.invocation_id);
        var keep_call = false;
        defer if (!keep_call) self.forgetCall(operation_id);
        var admission_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer admission_arena.deinit();
        const admission_alloc = admission_arena.allocator();
        const agent = request.message.agent;
        admit: for (0..2) |pass| {
            var admitted = try self.admitAndStartManagedWork(admission_alloc, request.*, operation_id, profiled, resolved_model, started_with);
            defer admitted.deinit(admission_alloc);
            switch (admitted) {
                .feedback => |target| {
                    const delivery = steer: {
                        self.admission_mutex.lockUncancelable(io_mod.getIo());
                        defer self.admission_mutex.unlock(io_mod.getIo());
                        if (self.closingIndexLocked(target.child_id) != null) return self.refuse(alloc, .child_closing);
                        var turned_away = false;
                        if (!self.hasPendingLocked(target.child_id) and !self.inTurnWorkLocked(target.child_id)) {
                            var seen = self.managed.startChanges();
                            var result = try self.managed.steer(target.child_id, target.work_id, operation_id, fingerprint, request.message.message);
                            if (result == .starting) {
                                var start_wait: StartWait = .{ .child_id = target.child_id };
                                try self.start_waits.append(self.alloc, &start_wait);
                                defer self.removeStartWaitLocked(&start_wait);
                                debug_trace.eventf("mailbox", "message_waits_start", .{}, "child={s} work_id={s}", .{ target.child_id, target.work_id });
                                start_test_controls.startWaitBegins(target.child_id);
                                const limit_ms = start_test_controls.waitLimitMs();
                                const deadline = io_mod.milliTimestamp() +| @as(i64, @intCast(@min(limit_ms, std.math.maxInt(i64))));
                                const rechecks = options.cancel_flag != null or self.child_runner.restart_waits_fn != null;
                                while (result == .starting) {
                                    const now = io_mod.milliTimestamp();
                                    if (now >= deadline) {
                                        debug_trace.eventf("mailbox", "message_start_wait_expired", .{}, "child={s} work_id={s} limit_ms={d}", .{ target.child_id, target.work_id, limit_ms });
                                        result = .waiting;
                                        break;
                                    }
                                    const wait_ms = if (rechecks) @min(deadline - now, start_wait_recheck_ms) else deadline - now;
                                    self.admission_mutex.unlock(io_mod.getIo());
                                    self.managed.awaitStartChange(seen, .{ .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake } });
                                    self.admission_mutex.lockUncancelable(io_mod.getIo());
                                    seen = self.managed.startChanges();
                                    if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
                                    if (start_wait.closed or self.closingIndexLocked(target.child_id) != null) return self.refuse(alloc, .child_closing);
                                    if (self.restartWaits()) return self.refuse(alloc, .child_restarting);
                                    if (self.hasPendingLocked(target.child_id) or self.inTurnWorkLocked(target.child_id)) {
                                        result = .waiting;
                                        break;
                                    }
                                    result = try self.managed.steer(target.child_id, target.work_id, operation_id, fingerprint, request.message.message);
                                }
                            }
                            switch (result) {
                                .receipt => |delivery| break :steer delivery,
                                .waiting, .stopping, .starting => turned_away = true,
                                .capacity => {
                                    var buf: [sent_result_bytes]u8 = undefined;
                                    return self.encodeManaged(alloc, .{ .ok = false, .error_code = "feedback_capacity", .result = capacityResult(&buf, agent) });
                                },
                                .restarting => return self.refuse(alloc, .child_restarting),
                                .unavailable => return self.refuse(alloc, .state_unavailable),
                                .cancelled => return self.refuse(alloc, .child_cancelled),
                                .conflict => return self.refuse(alloc, .operation_conflict),
                            }
                        }
                        if (turned_away and !self.isBusyLocked(target.child_id) and !self.inTurnWorkLocked(target.child_id)) {
                            if (pass == 0) continue :admit;
                            debug_trace.eventf("mailbox", "message_refused_unstartable", .{}, "child={s} work_id={s}", .{ target.child_id, target.work_id });
                            return self.refuse(alloc, .state_unavailable);
                        }
                        self.queuePendingLocked(target.child_id, agent, operation_id, fingerprint, request.*, profiled, resolved_model) catch |err| switch (err) {
                            error.QueueFull => return self.refuse(alloc, .{ .queue_full = .subagent }),
                            error.ReceiverRestarting => return self.refuse(alloc, .child_restarting),
                            else => |other| return other,
                        };
                        keep_call = true;
                        if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = target.child_id, .work_id = operation_id, .phase = .dispatched } });
                        var buf: [sent_result_bytes]u8 = undefined;
                        return self.encodeManaged(alloc, .{ .ok = true, .result = queuedResult(&buf, agent) });
                    };
                    debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=joined receipt={s} operation={s}", .{ target.child_id, target.work_id, @tagName(delivery), operation_id });
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{
                        .call_id = options.invocation_id,
                        .child_id = target.child_id,
                        .work_id = target.work_id,
                        .operation_id = operation_id,
                        .phase = switch (delivery) {
                            .queued => .feedback_queued,
                            .applied => .feedback_applied,
                            .not_applied => .feedback_not_applied,
                        },
                    } });
                    return self.encodeManaged(alloc, model_contract.feedbackResult(delivery));
                },
                .rejected => |failure| return self.refuse(alloc, failure.refusal),
                .ready => |ready| {
                    keep_call = true;
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = ready.child_id, .work_id = operation_id, .phase = .dispatched } });
                    var buf: [sent_result_bytes]u8 = undefined;
                    const sent = sentResult(&buf, agent, self.owner_has_parent);
                    if (!ready.created) return self.encodeManaged(alloc, .{ .ok = true, .result = sent });
                    var scratch = std.heap.ArenaAllocator.init(alloc);
                    defer scratch.deinit();
                    const idle = self.idleOthers(scratch.allocator(), ready.child_id) catch |err| unread: {
                        debug_trace.eventf("mailbox", "idle_list_unavailable", .{}, "child={s} err={s}", .{ ready.child_id, @errorName(err) });
                        break :unread &.{};
                    };
                    var answer = try self.encodeManaged(alloc, .{ .ok = true, .result = try startedResult(scratch.allocator(), sent, agent, ready.user_closed, idle) });
                    answer.started = true;
                    return answer;
                },
                .start_failed => |failed| {
                    var buf: [start_failed_result_bytes]u8 = undefined;
                    const result = if (failed.ended) startFailedResult(&buf, agent, failed.cause) else startFailedStuckResult(&buf, agent, failed.cause);
                    return self.encodeManaged(alloc, .{ .ok = false, .error_code = "start_failed", .result = result });
                },
                .completed => |completed| {
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = completed.child_id, .work_id = operation_id, .phase = .replayed } });
                    return self.encodeManaged(alloc, .{ .ok = true, .result = "This message was sent earlier, and the subagent's work on it has ended. Its report went to you then." });
                },
            }
        }
        unreachable;
    }

    const WorkCall = struct {
        work_id: []u8,
        call_id: []u8,

        fn deinit(self: *WorkCall, alloc: Allocator) void {
            alloc.free(self.work_id);
            alloc.free(self.call_id);
        }
    };

    fn rememberCall(self: *Runtime, work_id: []const u8, call_id: []const u8) !void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.work_calls.items) |call| if (std.mem.eql(u8, call.work_id, work_id)) return;
        const owned_work = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(owned_work);
        const owned_call = try self.alloc.dupe(u8, call_id);
        errdefer self.alloc.free(owned_call);
        try self.work_calls.append(self.alloc, .{ .work_id = owned_work, .call_id = owned_call });
    }

    fn forgetCall(self: *Runtime, work_id: []const u8) void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        self.forgetCallLocked(work_id);
    }

    fn forgetCallLocked(self: *Runtime, work_id: []const u8) void {
        for (self.work_calls.items, 0..) |*call, i| {
            if (!std.mem.eql(u8, call.work_id, work_id)) continue;
            call.deinit(self.alloc);
            _ = self.work_calls.swapRemove(i);
            return;
        }
    }

    fn callOf(self: *Runtime, a: Allocator, work_id: []const u8) []const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.work_calls.items) |call| {
            if (std.mem.eql(u8, call.work_id, work_id)) return a.dupe(u8, call.call_id) catch "";
        }
        return "";
    }

    const Pending = struct {
        child_id: []u8,
        agent: []u8,
        work: child_state.ActiveWork,

        fn deinit(self: *Pending, alloc: Allocator) void {
            alloc.free(self.child_id);
            alloc.free(self.agent);
            self.work.deinit(alloc);
        }
    };

    const max_pending_per_child: usize = agent_frame.queue_cap;

    fn hasPendingLocked(self: *const Runtime, child_id: []const u8) bool {
        for (self.pending.items) |item| if (std.mem.eql(u8, item.child_id, child_id)) return true;
        return false;
    }

    fn queuePendingLocked(
        self: *Runtime,
        child_id: []const u8,
        agent: []const u8,
        operation_id: []const u8,
        fingerprint: [32]u8,
        request: model_contract.Request,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
    ) !void {
        if (self.restartWaits()) return error.ReceiverRestarting;
        var waiting: usize = 0;
        for (self.pending.items) |item| {
            if (std.mem.eql(u8, item.work.id, operation_id)) return;
            if (std.mem.eql(u8, item.child_id, child_id)) waiting += 1;
        }
        if (waiting >= max_pending_per_child) return error.QueueFull;
        try self.ensureManagedChildSeed(child_id, effectiveDefaults(options.defaults, request.override(), resolved_model), true);
        var work = try makeManagedWork(self.alloc, operation_id, fingerprint, request, options);
        errdefer work.deinit(self.alloc);
        const owned_child = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned_child);
        const owned_agent = try self.alloc.dupe(u8, agent);
        errdefer self.alloc.free(owned_agent);
        try self.pending.append(self.alloc, .{ .child_id = owned_child, .agent = owned_agent, .work = work });
        self.managed.noteStartChange();
        debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=queued waiting={d}", .{ child_id, operation_id, waiting + 1 });
    }

    fn dropPendingLocked(self: *Runtime, child_id: []const u8, reason: []const u8) usize {
        var dropped: usize = 0;
        var index: usize = 0;
        while (index < self.pending.items.len) {
            if (!std.mem.eql(u8, self.pending.items[index].child_id, child_id)) {
                index += 1;
                continue;
            }
            var item = self.takePendingLocked(index);
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ child_id, item.work.id, reason });
            self.forgetCallLocked(item.work.id);
            item.deinit(self.alloc);
            dropped += 1;
        }
        return dropped;
    }

    fn isBusyLocked(self: *const Runtime, child_id: []const u8) bool {
        for (self.busy.items) |id| if (std.mem.eql(u8, id, child_id)) return true;
        return false;
    }

    fn markBusyLocked(self: *Runtime, child_id: []const u8) !void {
        if (self.isBusyLocked(child_id)) return;
        const owned = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned);
        try self.busy.append(self.alloc, owned);
    }

    fn clearBusyLocked(self: *Runtime, child_id: []const u8) void {
        for (self.busy.items, 0..) |id, index| if (std.mem.eql(u8, id, child_id)) {
            self.alloc.free(self.busy.swapRemove(index));
            self.wakeIfQuietLocked();
            return;
        };
    }

    fn takePendingLocked(self: *Runtime, index: usize) Pending {
        const item = self.pending.orderedRemove(index);
        self.wakeIfQuietLocked();
        return item;
    }

    fn quietLocked(self: *const Runtime) bool {
        return self.busy.items.len == 0 and self.pending.items.len == 0;
    }

    fn wakeIfQuietLocked(self: *Runtime) void {
        if (self.quietLocked()) self.quiet_changed.broadcast(io_mod.getIo());
    }

    fn anyWorking(self: *Runtime) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        return !self.quietLocked();
    }

    pub fn quiet(self: *Runtime) bool {
        return !self.anyWorking();
    }

    pub fn waitQuiet(self: *Runtime, timeout: std.Io.Timeout) std.Io.Condition.WaitTimeoutError!void {
        const io = io_mod.getIo();
        const deadline = timeout.toDeadline(io);
        self.admission_mutex.lockUncancelable(io);
        defer self.admission_mutex.unlock(io);
        while (!self.quietLocked()) try self.quiet_changed.waitTimeout(io, &self.admission_mutex, deadline);
    }

    pub fn startInFlight(self: *Runtime) bool {
        return self.managed.startInFlight();
    }

    pub fn hasWaitingMessage(self: *Runtime, child_id: []const u8) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        return self.hasPendingLocked(child_id);
    }

    pub fn waitingMessageAgent(self: *Runtime, buf: []u8) ?[]const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.pending.items.len == 0) return null;
        const name = self.pending.items[0].agent;
        const len = @min(name.len, buf.len);
        @memcpy(buf[0..len], name[0..len]);
        return buf[0..len];
    }

    fn mailOnTheWay(self: *Runtime) bool {
        const sink = self.report_sink orelse return false;
        return sink.mailWaiting(self);
    }

    fn nothingCanArrive(self: *Runtime, worker: *worker_runtime.WorkerRuntime) bool {
        if (self.anyWorking()) return false;
        if (self.mailOnTheWay()) return false;
        return worker.queuedPromptCount() == 0;
    }

    const handoff_recheck_ms = 50;

    fn awaitPost(self: *Runtime, worker: *worker_runtime.WorkerRuntime) ?worker_runtime.WorkerRuntime.PostWake {
        const recheck: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(handoff_recheck_ms), .clock = .awake } };
        while (self.mailOnTheWay()) {
            if (worker.waitForPostOrNudgeTimeout(recheck)) |wake| return wake;
        }
        if (self.nothingCanArrive(worker)) return null;
        end_test_controls.noteWaitBlocking();
        return worker.waitForPostOrNudge();
    }

    pub const TreeWake = enum { mail, quiet, stopped, approvals_unanswered };
    pub const cancel_poll: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

    pub fn awaitMailOrQuiet(
        self: *Runtime,
        worker: *worker_runtime.WorkerRuntime,
        cancel: ?*const std.atomic.Value(bool),
    ) TreeWake {
        self.setWaiter(worker);
        defer self.setWaiter(null);
        while (true) {
            if (cancel) |flag| if (flag.load(.seq_cst)) return .stopped;
            if (worker.queuedPromptCount() > 0) return .mail;
            if (!self.anyWorking()) return .quiet;
            if (self.approvals.allPendingNoted(self.root_id) and self.onlyApprovalWaits()) return .approvals_unanswered;
            const wake = worker.waitForPostOrNudgeTimeout(cancel_poll) orelse continue;
            switch (wake) {
                .posted => return .mail,
                .nudged, .nudged_for_restart => continue,
                .stopped => return .stopped,
            }
        }
    }

    fn onlyApprovalWaits(self: *Runtime) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.pending.items.len > 0 or self.busy.items.len == 0) return false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "approval wait check failed err={s}", .{@errorName(err)});
            return false;
        };
        for (self.busy.items) |id| {
            const child = registry.findById(id) orelse return false;
            if (child.phase != .awaiting_approval) return false;
        }
        return true;
    }

    pub fn refuseUnansweredApprovals(self: *Runtime) usize {
        const counts = self.approvals.refuseNoted(self.root_id, unanswered_approval_feedback);
        debug_trace.eventf("mailbox", "approvals_refused_unanswered", .{}, "owner={s} refused={d} gone={d}", .{ self.ownerName(), counts.accepted, counts.gone });
        return counts.accepted + counts.gone;
    }

    fn agentNameForChild(self: *Runtime, alloc: Allocator, child_id: []const u8) ![]const u8 {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        const child = registry.findById(child_id) orelse return try alloc.dupe(u8, child_id);
        return try alloc.dupe(u8, child.agentName() orelse child_id);
    }

    pub fn askUnansweredApprovals(
        self: *Runtime,
        cancel: ?*const std.atomic.Value(bool),
        check: UnansweredApprovalCheck,
    ) usize {
        var snapshot_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer snapshot_arena.deinit();
        const request_ids = self.approvals.notedRequestIds(snapshot_arena.allocator(), self.root_id) catch |err| {
            debug_trace.logf("subagent", "unanswered approval snapshot failed owner={s} err={s}", .{ self.ownerName(), @errorName(err) });
            return 0;
        };

        var answered: usize = 0;
        var gone: usize = 0;
        var cancelled = if (cancel) |flag| flag.load(.seq_cst) else false;
        for (request_ids) |request_id| {
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            var pending = (self.approvals.pendingNotedById(a, self.root_id, request_id) catch |err| {
                debug_trace.logf("subagent", "unanswered approval fetch failed owner={s} request_id={s} err={s}", .{ self.ownerName(), request_id, @errorName(err) });
                break;
            }) orelse continue;
            defer pending.deinit(a);

            const agent = self.agentNameForChild(a, pending.child_id) catch |err| blk: {
                debug_trace.logf("subagent", "unanswered approval agent lookup failed child={s} err={s}", .{ pending.child_id, @errorName(err) });
                break :blk pending.child_id;
            };

            const outcome = decideUnansweredApproval(cancel, &cancelled, check, a, agent, pending.call);

            const resolution = self.approvals.resolve(
                pending.request_id,
                pending.child_id,
                outcome.decision,
                outcome.feedback,
                io_mod.milliTimestamp(),
            ) catch |err| switch (err) {
                error.RequestNotFound => {
                    gone += 1;
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                    continue;
                },
                else => |other| {
                    debug_trace.logf("subagent", "unanswered approval resolve failed request_id={s} agent={s} err={s}", .{ pending.request_id, agent, @errorName(other) });
                    break;
                },
            };
            switch (resolution) {
                .accepted => {
                    answered += 1;
                    debug_trace.eventf("mailbox", "approvals_asked_unanswered", .{}, "owner={s} agent={s} decision={s} reason={s}", .{ self.ownerName(), agent, @tagName(outcome.decision), outcome.reason_tag });
                },
                .rejected => {
                    gone += 1;
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
                },
            }
        }
        return answered + gone;
    }

    const UnansweredDecision = struct {
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
        reason_tag: []const u8,
    };

    fn decideUnansweredApproval(
        cancel: ?*const std.atomic.Value(bool),
        cancelled: *bool,
        check: UnansweredApprovalCheck,
        arena: Allocator,
        agent: []const u8,
        call: types.ToolCall,
    ) UnansweredDecision {
        if (cancel) |flag| if (flag.load(.seq_cst)) {
            cancelled.* = true;
        };
        if (cancelled.*) {
            return .{ .decision = .deny, .feedback = unanswered_cancelled_approval_feedback, .reason_tag = "cancelled" };
        }
        var reason_tag: []const u8 = "allow";
        const denial = check.check_fn(check.context, arena, agent, call) catch |err| blk: {
            if (err == error.Cancelled or (if (cancel) |flag| flag.load(.seq_cst) else false)) {
                cancelled.* = true;
                reason_tag = "cancelled";
                break :blk unanswered_cancelled_approval_feedback;
            }
            debug_trace.logf("subagent", "unanswered approval check failed agent={s} err={s}", .{ agent, @errorName(err) });
            reason_tag = "check_error";
            break :blk unchecked_approval_feedback;
        };
        if (cancel) |flag| if (flag.load(.seq_cst)) {
            cancelled.* = true;
        };
        if (cancelled.*) {
            return .{ .decision = .deny, .feedback = unanswered_cancelled_approval_feedback, .reason_tag = "cancelled" };
        }
        if (denial) |why| {
            return .{ .decision = .deny, .feedback = why, .reason_tag = if (std.mem.eql(u8, reason_tag, "allow")) "deny" else reason_tag };
        }
        return .{ .decision = .once, .feedback = null, .reason_tag = reason_tag };
    }

    fn ownerName(self: *const Runtime) []const u8 {
        return if (self.owner_has_parent) self.root_id else "main";
    }

    fn holdForUserAnswer(self: *Runtime, options: ExecuteOptions) Allocator.Error!bool {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        if (!userAnswerOwed(options.turn_messages, self.held_wait_id)) return false;
        const id = try self.alloc.dupe(u8, options.invocation_id);
        if (self.held_wait_id) |old| self.alloc.free(old);
        self.held_wait_id = id;
        return true;
    }

    fn setWaiter(self: *Runtime, worker: ?*worker_runtime.WorkerRuntime) void {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        self.waiter = worker;
    }

    fn nudgeWaiter(self: *Runtime) void {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        if (self.waiter) |worker| worker.nudgeWaiter();
    }

    fn workEnded(raw: *anyopaque, end: managed_owner.WorkEnd) bool {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        var posted = self.deliverEnd(end);
        if (end_test_controls.settleArmed()) end_test_controls.holdBeforeSettle(end.child_id);
        const next = self.settleEnd(end, &posted);
        if (!posted) self.nudgeWaiter();
        return next;
    }

    fn settleEnd(self: *Runtime, first: managed_owner.WorkEnd, posted: *bool) bool {
        var end = first;
        while (true) {
            var drops: LeftoverDrops = .{};
            const dropped = switch (self.settleEndOnce(end, posted, &drops)) {
                .idle => return false,
                .next => return true,
                .leftovers_dropped => {
                    if (self.reportDroppedLeftovers(end, drops)) posted.* = true;
                    end.leftovers = &.{};
                    continue;
                },
                .again => {
                    end.leftovers = &.{};
                    continue;
                },
                .dropped => |failed| failed,
            };
            defer dropped.deinit(self.alloc);
            if (self.reportFailedStart(end.child_id, dropped)) posted.* = true;
            end.leftovers = &.{};
        }
    }

    fn settleEndOnce(self: *Runtime, end: managed_owner.WorkEnd, posted: *bool, drops: *LeftoverDrops) SlotNext {
        var ended = (blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            if (self.endClosingWorkLocked(end)) break :blk null;
            self.forgetCallLocked(end.work_id);
            self.queueLeftoversLocked(end, drops);
            if (drops.any()) return .leftovers_dropped;
            switch (self.openWaitingTurnWorkLocked(end.child_id)) {
                .none => return self.nextOrIdleLocked(end.child_id),
                .opened => {
                    self.managed.markEnding(end.child_id);
                    return .idle;
                },
                .ended => |work| break :blk work,
            }
        }) orelse return self.settleClosing(end.child_id, posted);
        defer ended.deinit(self.alloc);
        const reply = ended.ended.?.reply;
        if (self.finishTurnWork(ended, ended.ended.?.outcome, reply)) posted.* = true;
        if (end_test_controls.inSettleArmed()) end_test_controls.holdInSettle(end.child_id);
        return .again;
    }

    fn settleClosing(self: *Runtime, child_id: []const u8, posted: *bool) SlotNext {
        if (self.deliverClosingDrop(child_id)) posted.* = true;
        _ = self.settleClose(child_id);
        return .idle;
    }

    const SlotNext = union(enum) {
        idle,
        next,
        dropped: FailedStart,
        leftovers_dropped,
        again,
    };

    const LeftoverDrops = struct {
        mask: u64 = 0,
        beyond: usize = 0,
        lost: usize = 0,
        err: anyerror = error.OutOfMemory,

        const mask_bits = @bitSizeOf(u64);
        comptime {
            if (managed_owner.max_unread_feedback > mask_bits) @compileError("the leftover mask cannot hold every unread message the owner allows");
        }

        fn note(self: *LeftoverDrops, index: usize, err: anyerror) void {
            if (index >= mask_bits) {
                self.beyond += 1;
                return;
            }
            if (self.mask == 0) self.err = err;
            self.mask |= @as(u64, 1) << @intCast(index);
        }
        fn any(self: LeftoverDrops) bool {
            return self.mask != 0 or self.beyond != 0 or self.lost != 0;
        }
        fn has(self: LeftoverDrops, index: usize) bool {
            return index < mask_bits and (self.mask >> @intCast(index)) & 1 == 1;
        }
    };

    fn nextOrIdleLocked(self: *Runtime, child_id: []const u8) SlotNext {
        switch (self.startNextPendingLocked(child_id)) {
            .saved => |messages| {
                self.managed.markNext(child_id, messages);
                return .next;
            },
            .dropped => |dropped| return .{ .dropped = dropped },
            .none => {
                self.clearBusyLocked(child_id);
                self.managed.markEnding(child_id);
                return .idle;
            },
        }
    }

    fn queueLeftoversLocked(self: *Runtime, end: managed_owner.WorkEnd, drops: *LeftoverDrops) void {
        drops.lost = self.managed.takeLostLeftovers(end.child_id);
        if (end.leftovers.len == 0) return;
        if (!self.managed.handOverLeftovers(end.child_id)) {
            for (end.leftovers) |work| {
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=stopped", .{ end.child_id, work.id });
            }
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const name = self.childName(scratch.allocator(), end.child_id) catch |err| {
            var dropped: usize = 0;
            for (end.leftovers, 0..) |work, index| {
                const queued = for (self.pending.items) |item| {
                    if (std.mem.eql(u8, item.work.id, work.id)) break true;
                } else false;
                if (queued) continue;
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ end.child_id, work.id, @errorName(err) });
                drops.note(index, err);
                dropped += 1;
            }
            if (dropped > 0) debug_trace.logf("mailbox", "leftovers dropped child={s} count={d} err={s}", .{ end.child_id, dropped, @errorName(err) });
            return;
        };
        var at: usize = self.pending.items.len;
        for (self.pending.items, 0..) |item, index| if (std.mem.eql(u8, item.child_id, end.child_id)) {
            at = index;
            break;
        };
        for (end.leftovers, 0..) |work, index| {
            const queued = for (self.pending.items) |item| {
                if (std.mem.eql(u8, item.work.id, work.id)) break true;
            } else false;
            if (queued) continue;
            const inserted: anyerror!void = if (start_test_controls.leftoverInsertFails(index)) error.OutOfMemory else self.insertPendingLocked(at, end.child_id, name, work);
            inserted catch |err| {
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ end.child_id, work.id, @errorName(err) });
                drops.note(index, err);
                continue;
            };
            at += 1;
            debug_trace.eventf("mailbox", "handed_back", .{}, "child={s} work_id={s}", .{ end.child_id, work.id });
        }
    }

    fn insertPendingLocked(self: *Runtime, at: usize, child_id: []const u8, agent: []const u8, work: child_state.ActiveWork) !void {
        var copy = try work.clone(self.alloc);
        errdefer copy.deinit(self.alloc);
        const owned_child = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned_child);
        const owned_agent = try self.alloc.dupe(u8, agent);
        errdefer self.alloc.free(owned_agent);
        try self.pending.insert(self.alloc, at, .{ .child_id = owned_child, .agent = owned_agent, .work = copy });
        self.managed.noteStartChange();
    }

    const UserDrop = struct { child_id: []u8, count: usize, closed: bool = false };

    pub fn noteQuitting(self: *Runtime) void {
        self.managed.noteQuitting();
    }

    pub fn userStopped(self: *Runtime, child_id: []const u8, from_queue: usize) void {
        self.managed.noteUserStop(child_id);
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.findTurnWorkLocked(child_id)) |index| self.turn_works.items[index].stopped_by = .user;
        const dropped = self.dropPendingLocked(child_id, "stopped_by_user") + from_queue;
        debug_trace.eventf("mailbox", "stop", .{}, "target={s} by=user running={} dropped={d}", .{ child_id, self.isBusyLocked(child_id), dropped });
        self.noteUserDropLocked(child_id, dropped, false);
    }

    fn noteUserDropLocked(self: *Runtime, child_id: []const u8, dropped: usize, closed: bool) void {
        if (dropped == 0) return;
        for (self.user_dropped.items) |*drop| {
            if (!std.mem.eql(u8, drop.child_id, child_id)) continue;
            drop.count += dropped;
            drop.closed = drop.closed or closed;
            return;
        }
        const owned = self.alloc.dupe(u8, child_id) catch return self.logLostDrop(child_id, dropped);
        self.user_dropped.append(self.alloc, .{ .child_id = owned, .count = dropped, .closed = closed }) catch {
            self.alloc.free(owned);
            return self.logLostDrop(child_id, dropped);
        };
    }

    fn noteUserClosedLocked(self: *Runtime, name: []const u8) void {
        for (self.user_closed.items) |known| if (std.mem.eql(u8, known, name)) return;
        noted: {
            self.user_closed.ensureUnusedCapacity(self.alloc, 1) catch break :noted;
            self.user_closed.appendAssumeCapacity(self.alloc.dupe(u8, name) catch break :noted);
            return;
        }
        debug_trace.logf("mailbox", "user close not noted agent={s} reason=out_of_memory", .{name});
    }

    fn forgetUserClosedLocked(self: *Runtime, name: []const u8) bool {
        for (self.user_closed.items, 0..) |known, index| {
            if (!std.mem.eql(u8, known, name)) continue;
            self.alloc.free(self.user_closed.swapRemove(index));
            return true;
        }
        return false;
    }

    fn logLostDrop(_: *Runtime, child_id: []const u8, dropped: usize) void {
        debug_trace.logf("mailbox", "stop notice lost child={s} dropped={d} reason=out_of_memory", .{ child_id, dropped });
    }

    fn takeUserDropped(self: *Runtime, child_id: []const u8) Dropped {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.user_dropped.items, 0..) |drop, index| {
            if (!std.mem.eql(u8, drop.child_id, child_id)) continue;
            _ = self.user_dropped.swapRemove(index);
            self.alloc.free(drop.child_id);
            return .{ .count = drop.count, .closed = drop.closed };
        }
        return .{};
    }

    const Dropped = struct { count: usize = 0, closed: bool = false };

    fn deliverEnd(self: *Runtime, end: managed_owner.WorkEnd) bool {
        debug_trace.eventf("mailbox", "child_end", .{}, "child={s} work_id={s} outcome={s} report={}", .{ end.child_id, end.work_id, @tagName(end.outcome), end.report_owed });
        var dropped = self.takeUserDropped(end.child_id);
        dropped.count += end.dropped_by_user;
        if (end.dropped_by_user > 0 and end.closed_by_user) dropped.closed = true;
        if (end.report_owed) return self.postReportWith(end, dropped);
        if (dropped.count > 0) return self.postDropNotice(end.child_id, dropped);
        return false;
    }

    fn postDropNotice(self: *Runtime, child_id: []const u8, dropped: Dropped) bool {
        const posted = self.postReportWith(.{ .child_id = child_id, .work_id = "", .outcome = .cancelled, .report_owed = false }, dropped);
        if (!posted) debug_trace.logf("mailbox", "drop notice not delivered child={s} dropped={d} closed={}: nothing took it", .{ child_id, dropped.count, dropped.closed });
        return posted;
    }

    fn deliverClosingDrop(self: *Runtime, child_id: []const u8) bool {
        {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            if (self.closingIndexLocked(child_id) == null) return false;
        }
        const dropped = self.takeUserDropped(child_id);
        if (dropped.count == 0) return false;
        return self.postDropNotice(child_id, dropped);
    }

    pub fn continueYieldedWorks(self: *Runtime) void {
        if (comptime host_target.is_wasm) return;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());

        var initial = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            break :blk self.managed.state_store.load(a) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "reason=state_load err={s}", .{@errorName(err)});
                return;
            };
        };
        defer initial.deinit(a);

        for (initial.children) |child| {
            const candidate = yieldedContinuationCandidate(child, self.closingIndexLocked(child.id) != null);
            if (candidate == .skip) continue;
            const yielded = self.children.parent.store.childTurnYielded(a, child.id) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=log_read err={s}", .{ child.id, child.last_work_id.?, @errorName(err) });
                continue;
            };
            if (!yielded) continue;
            if (candidate == .no_saved_admission) {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=no_saved_admission", .{ child.id, child.last_work_id.? });
                continue;
            }
            self.continueOneYieldedChildLocked(a, child);
        }
    }

    fn continueOneYieldedChildLocked(self: *Runtime, a: Allocator, child: child_state.Child) void {
        const old_work_id = child.last_work_id orelse return;
        const admission = child.last_admission orelse return;
        const agent = child.agentName() orelse return;

        const seed = session_store.generateSessionId(a) catch |err| {
            debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=work_id err={s}", .{ child.id, old_work_id, @errorName(err) });
            return;
        };
        const new_work_id = operationIdAlloc(a, seed, self.issueOperationIdentity(seed)) catch |err| {
            debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=work_id err={s}", .{ child.id, old_work_id, @errorName(err) });
            return;
        };
        const active: child_state.ActiveWork = .{
            .id = new_work_id,
            .request_fingerprint = child.last_request_fingerprint orelse @splat(0),
            .message = @constCast(""),
            .root_user_intent_context = admission.root_user_intent_context,
            .root_user_messages = admission.root_user_messages,
            .root_user_evidence_complete = admission.root_user_evidence_complete,
            .permission_mode = admission.permission_mode,
            .created_at_ms = io_mod.milliTimestamp(),
            .started_by = admission.started_by,
            .replaces = old_work_id,
        };

        {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = self.managed.state_store.load(self.alloc) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=state_load err={s}", .{ child.id, old_work_id, @errorName(err) });
                return;
            };
            defer registry.deinit(self.alloc);
            const current = registry.findById(child.id) orelse return;
            if (yieldedContinuationCandidate(current.*, self.closingIndexLocked(child.id) != null) != .ready) return;
            _ = registry.startPersistentWork(self.alloc, agent, null, active) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=start_work err={s}", .{ child.id, old_work_id, @errorName(err) });
                return;
            };
            self.managed.state_store.save(self.alloc, registry) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=state_save err={s}", .{ child.id, old_work_id, @errorName(err) });
                return;
            };
        }

        self.holdContinueLocked(child.id, old_work_id, new_work_id) catch |err| {
            if (self.endUnstartedContinue(child.id, new_work_id, err)) |end| end.deinit(self.alloc);
            return;
        };
        debug_trace.eventf("mailbox", "continue_held", .{}, "child={s} old_work_id={s} work_id={s}", .{ child.id, old_work_id, new_work_id });
    }

    fn holdContinueLocked(self: *Runtime, child_id: []const u8, old_work_id: []const u8, work_id: []const u8) !void {
        const child_copy = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(child_copy);
        const old_copy = try self.alloc.dupe(u8, old_work_id);
        errdefer self.alloc.free(old_copy);
        const work_copy = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(work_copy);
        try self.held_continues.ensureUnusedCapacity(self.alloc, 1);
        self.markBusyLocked(child_id) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=busy", .{ child_id, work_id, @errorName(err) });
            return err;
        };
        self.held_continues.appendAssumeCapacity(.{ .child_id = child_copy, .old_work_id = old_copy, .work_id = work_copy });
        self.continues_held.store(true, .release);
    }

    pub fn startHeldContinues(self: *Runtime) void {
        if (!self.continues_held.load(.acquire)) return;
        var failed: std.ArrayList(FailedContinue) = .empty;
        defer failed.deinit(self.alloc);
        self.startHeldContinuesLocked(&failed);
        for (failed.items) |*item| {
            defer item.deinit(self.alloc);
            _ = self.reportFailedStart(item.held.child_id, item.start);
        }
    }

    fn startHeldContinuesLocked(self: *Runtime, failed: *std.ArrayList(FailedContinue)) void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        failed.ensureTotalCapacity(self.alloc, self.held_continues.items.len) catch |err| {
            debug_trace.eventf("mailbox", "continue_reports_deferred", .{}, "count={d} err={s} reason=no_room", .{ self.held_continues.items.len, @errorName(err) });
        };
        for (self.held_continues.items) |*held| {
            _ = self.managed.startContinue(held.child_id) catch |err| {
                debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=spawn", .{ held.child_id, held.work_id, @errorName(err) });
                self.clearBusyLocked(held.child_id);
                const end = self.endUnstartedContinue(held.child_id, held.work_id, err) orelse {
                    held.deinit(self.alloc);
                    continue;
                };
                if (failed.items.len == failed.capacity) {
                    debug_trace.eventf("mailbox", "continue_report_deferred", .{}, "child={s} work_id={s} reason=no_room", .{ held.child_id, held.work_id });
                    end.deinit(self.alloc);
                    held.deinit(self.alloc);
                    continue;
                }
                failed.appendAssumeCapacity(.{ .held = held.*, .start = .{
                    .work_id = end.work_id,
                    .report_owed = end.report_owed,
                    .end = end.end,
                    .err = err,
                    .messages = 0,
                    .saved = true,
                } });
                continue;
            };
            debug_trace.eventf("mailbox", "continue_yielded", .{}, "child={s} old_work_id={s} work_id={s} reason=continue_yielded", .{ held.child_id, held.old_work_id, held.work_id });
            held.deinit(self.alloc);
        }
        self.held_continues.clearRetainingCapacity();
        self.continues_held.store(false, .release);
    }

    const FailedContinue = struct {
        held: HeldContinue,
        start: FailedStart,

        fn deinit(self: *FailedContinue, alloc: Allocator) void {
            self.start.deinit(alloc);
            self.held.deinit(alloc);
        }
    };

    fn endUnstartedContinue(self: *Runtime, child_id: []const u8, work_id: []const u8, err: anyerror) ?managed_owner.Owner.UnstartedEnd {
        const end = self.managed.endUnstarted(child_id, work_id, err, true, 0);
        debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} work_id={s} error={s} ended={}", .{ child_id, work_id, @errorName(err), end != null });
        return end;
    }

    pub fn resumeReports(self: *Runtime, parent: *session_adapter.Session) void {
        self.tellUnread(parent);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const lines = (parent.pendingReportLines(a) catch |err| {
            debug_trace.eventf("mailbox", "resume_reports_failed", .{}, "session={s} err={s}", .{ parent.id(), @errorName(err) });
            return;
        }) orelse return;
        const pending = reports.pendingReports(a, lines) catch |err| {
            debug_trace.eventf("mailbox", "resume_reports_failed", .{}, "session={s} err={s}", .{ parent.id(), @errorName(err) });
            return;
        };
        for (pending) |item| {
            debug_trace.eventf("mailbox", "report_resumed", .{}, "session={s} child={s} work_id={s} outcome={s}", .{ parent.id(), item.child_id, item.work_id, @tagName(item.outcome) });
            self.postReport(.{ .child_id = item.child_id, .work_id = item.work_id, .outcome = item.outcome, .failure = item.failure, .report_owed = true, .end = item.end });
        }
    }

    fn tellUnread(self: *Runtime, parent: *session_adapter.Session) void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const unread = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            break :blk self.managed.state_store.takeUnread(a) catch |err| {
                debug_trace.logf("subagent", "unread notice skipped reason=state_load err={s}", .{@errorName(err)});
                return;
            };
        };
        if (unread.len == 0) return;
        const notice = parent.store.notice orelse {
            debug_trace.logf("subagent", "unread notice not shown children={d}: the host shows no session notices", .{unread.len});
            return;
        };
        const named = namedUnreadCount(unread.len);
        for (unread[0..named]) |child| {
            const text = unreadNotice(a, child) catch {
                debug_trace.logf("subagent", "unread notice not shown child={s} reason=out_of_memory", .{child.id});
                continue;
            };
            notice.emit(notice.context, text);
            debug_trace.logf("subagent", "unread notice shown child={s}", .{child.id});
        }
        const rest = unread.len - named;
        if (rest == 0) return;
        const text = unreadRestNotice(a, rest) catch {
            debug_trace.logf("subagent", "unread notice not shown children={d} reason=out_of_memory", .{rest});
            return;
        };
        notice.emit(notice.context, text);
        debug_trace.logf("subagent", "unread notice counted children={d}", .{rest});
    }

    fn postReport(self: *Runtime, end: managed_owner.WorkEnd) void {
        _ = self.postReportWith(end, .{});
    }

    fn postReportWith(self: *Runtime, end: managed_owner.WorkEnd, dropped: Dropped) bool {
        const sink = self.report_sink orelse {
            debug_trace.eventf("mailbox", "report_held", .{}, "child={s} work_id={s} reason=no_sink", .{ end.child_id, end.work_id });
            return false;
        };
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const notice = end.work_id.len == 0 and end.startFailure() == null;
        const facts: IdleFacts = if (notice) .{} else self.idleFactsAfterEnd(a, end);
        var reported = end;
        reported.start_held = end.start_held or facts.holds_work;
        const output = if (notice)
            (a.print("The user {s} it, and {d} of your messages waiting for it were dropped.", .{
                if (dropped.closed) "closed" else "stopped",
                dropped.count,
            }) catch "")
        else
            self.reportOutput(a, reported) catch (if (end.startFailure() != null) start_failed_report_fallback else "");
        const agent = self.childName(a, end.child_id) catch |err| blk: {
            debug_trace.logf("mailbox", "child name unavailable child={s} err={s}", .{ end.child_id, @errorName(err) });
            break :blk end.child_id;
        };
        const idle = !notice and facts.idle();
        sink.post(self, .{ .report = .{
            .agent = agent,
            .child_id = end.child_id,
            .work_id = end.work_id,
            .call_id = if (notice) "" else self.callOf(a, end.work_id),
            .outcome = end.outcome,
            .output = output,
            .dropped = dropped.count,
            .end = end.end,
            .idle = idle,
        } }) catch |err| {
            debug_trace.eventf("mailbox", "report_held", .{}, "child={s} work_id={s} reason={s} notice={}", .{ end.child_id, end.work_id, @errorName(err), notice });
            return false;
        };
        if (notice) {
            debug_trace.eventf("mailbox", "notice_queued", .{}, "to={s} from={s} dropped={d}", .{ self.ownerName(), end.child_id, dropped.count });
        } else {
            debug_trace.eventf("mailbox", "report_queued", .{}, "to={s} from={s} work={s} dropped={d} started_by={s} cause={s} idle={}", .{
                self.ownerName(),
                end.child_id,
                end.work_id,
                dropped.count,
                @tagName(end.end.started_by),
                if (end.end.cause) |cause| @tagName(cause) else "none",
                idle,
            });
        }
        return true;
    }

    fn idleFactsAfterEnd(self: *Runtime, a: Allocator, end: managed_owner.WorkEnd) IdleFacts {
        const facts: IdleFacts = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            var facts: IdleFacts = .{
                .leftovers = end.leftovers.len > 0,
                .user_closed = if (end.end.cause) |cause| cause == .user_close else false,
                .closing = self.closingIndexLocked(end.child_id) != null,
                .waiting = self.hasPendingLocked(end.child_id),
                .turn_waiting = self.inTurnWorkLocked(end.child_id),
                .unusable = if (end.failure) |*failure| std.mem.startsWith(u8, failure.view(), managed_owner.profile_unavailable_code) else false,
            };
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            facts.open = if (self.managed.state_store.load(a)) |loaded| open: {
                var registry = loaded;
                const child = registry.findById(end.child_id) orelse break :open false;
                facts.holds_work = end.startFailure() != null and child.active != null;
                break :open true;
            } else |err| unread: {
                debug_trace.eventf("mailbox", "idle_unknown", .{}, "child={s} work_id={s} err={s}", .{ end.child_id, end.work_id, @errorName(err) });
                break :unread false;
            };
            break :blk facts;
        };
        return facts;
    }

    fn reportOutput(self: *Runtime, a: Allocator, end: managed_owner.WorkEnd) ![]const u8 {
        if (end.startFailure()) |cause| return startFailedReport(a, startCauseText(cause), end.startMessages(), end.start_held);
        const saved = if (end.reply) |reply|
            reply
        else
            self.managedResultText(a, end.child_id, end.work_id) catch null;
        const text = if (saved) |value| (if (value.len > 0) value else null) else null;
        const output = switch (end.outcome) {
            .completed => return text orelse "The subagent ended its turn without a reply.",
            .lost => return lost_result,
            .failed => try formatFailedResult(a, if (end.failure) |*failure| failure.view() else null, text),
            .cancelled => try withPartial(a, cancelledSentence(end.end.cause), text),
            .interrupted => try withPartial(a, "fx stopped before it finished.", text),
        };
        const changed = (self.changedFiles(a, end.child_id, end.work_id) catch |err| unread: {
            debug_trace.eventf("mailbox", "report_files_unavailable", .{}, "child={s} work_id={s} err={s}", .{ end.child_id, end.work_id, @errorName(err) });
            break :unread null;
        }) orelse return output;
        return a.print("{s}\n\nFiles it changed before it ended: {s}", .{ output, changed });
    }

    fn changedFiles(self: *Runtime, a: Allocator, child_id: []const u8, work_id: []const u8) !?[]const u8 {
        const history = try self.children.parent.store.childHistory(a, child_id);
        return listChangedFiles(a, switch (turnForWork(history, work_id) orelse return null) {
            .assistant => |value| value.execution.files,
            .interrupted => |value| value.execution.files,
            .compacted_summary => return null,
        });
    }

    fn childName(self: *Runtime, a: Allocator, child_id: []const u8) ![]const u8 {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(a);
        if (registry.findById(child_id)) |child| return a.dupe(u8, child.agentName() orelse child_id);
        return (try self.managed.state_store.closedName(a, child_id)) orelse child_id;
    }

    const NextStart = union(enum) {
        none,
        saved: usize,
        dropped: FailedStart,
    };

    fn startNextPendingLocked(self: *Runtime, child_id: []const u8) NextStart {
        const index = for (self.pending.items, 0..) |item, i| {
            if (std.mem.eql(u8, item.child_id, child_id)) break i;
        } else return .none;
        var item = self.takePendingLocked(index);
        defer item.deinit(self.alloc);
        const messages = 1 + self.absorbPendingLocked(&item, index);
        if (start_test_controls.nextWorkFails()) return self.dropStart(&item, error.OutOfMemory, messages);
        self.saveNextWorkLocked(&item) catch |err| return self.dropStart(&item, err, messages);
        debug_trace.eventf("mailbox", "next_turn", .{}, "child={s} work_id={s}", .{ child_id, item.work.id });
        return .{ .saved = messages };
    }

    fn saveNextWorkLocked(self: *Runtime, item: *const Pending) !void {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        _ = try registry.startPersistentWork(self.alloc, item.agent, null, item.work);
        try self.managed.state_store.save(self.alloc, registry);
    }

    fn absorbPendingLocked(self: *Runtime, head: *Pending, from: usize) usize {
        var index = from;
        var joined_count: usize = 0;
        while (index < self.pending.items.len) {
            const next = &self.pending.items[index];
            if (!std.mem.eql(u8, next.child_id, head.child_id)) {
                index += 1;
                continue;
            }
            const joined = std.mem.concat(self.alloc, u8, &.{ head.work.message, "\n\n", next.work.message }) catch {
                debug_trace.logf("mailbox", "absorb skipped child={s} work_id={s} reason=out_of_memory", .{ head.child_id, next.work.id });
                return joined_count;
            };
            self.alloc.free(head.work.message);
            head.work.message = joined;
            std.mem.swap([]u8, &head.work.root_user_intent_context, &next.work.root_user_intent_context);
            std.mem.swap([][]u8, &head.work.root_user_messages, &next.work.root_user_messages);
            std.mem.swap(bool, &head.work.root_user_evidence_complete, &next.work.root_user_evidence_complete);
            debug_trace.eventf("mailbox", "absorbed", .{}, "child={s} work_id={s} into={s}", .{ head.child_id, next.work.id, head.work.id });
            var absorbed = self.takePendingLocked(index);
            self.forgetCallLocked(absorbed.work.id);
            absorbed.deinit(self.alloc);
            joined_count += 1;
        }
        return joined_count;
    }

    fn inTurnWorkLocked(self: *const Runtime, child_id: []const u8) bool {
        return self.findTurnWorkLocked(child_id) != null;
    }

    fn findTurnWorkLocked(self: *const Runtime, child_id: []const u8) ?usize {
        for (self.turn_works.items, 0..) |work, index| if (std.mem.eql(u8, work.child_id, child_id)) return index;
        return null;
    }

    const TurnWork = struct {
        child_id: []u8,
        work_id: []u8,
        started_by: reports.StartedBy,
        worker: ?*worker_runtime.WorkerRuntime,
        opened: bool,
        stopped_by: enum { none, parent, user } = .none,
        ended: ?struct { outcome: child_state.Outcome, reply: []u8 } = null,

        fn deinit(self: *TurnWork, alloc: Allocator) void {
            alloc.free(self.child_id);
            alloc.free(self.work_id);
            if (self.ended) |ended| alloc.free(ended.reply);
        }
    };

    pub fn beginUserWork(self: *Runtime, alloc: Allocator, child_id: []const u8, worker: ?*worker_runtime.WorkerRuntime) ?[]u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.isBusyLocked(child_id) or self.closingIndexLocked(child_id) != null) return null;
        return self.openTurnWorkLocked(alloc, child_id, .user, worker, true) catch |err| {
            debug_trace.eventf("mailbox", "user_work_failed", .{}, "child={s} err={s}", .{ child_id, @errorName(err) });
            return null;
        };
    }

    pub fn beginTurnWork(self: *Runtime, alloc: Allocator, child_id: []const u8, started_by: reports.StartedBy, worker: ?*worker_runtime.WorkerRuntime) ?[]u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.inTurnWorkLocked(child_id) or self.closingIndexLocked(child_id) != null) return null;
        return self.openTurnWorkLocked(alloc, child_id, started_by, worker, !self.isBusyLocked(child_id)) catch |err| {
            debug_trace.eventf("mailbox", "turn_work_failed", .{}, "child={s} err={s}", .{ child_id, @errorName(err) });
            return null;
        };
    }

    pub fn turnStartedBy(self: *Runtime, child_id: []const u8) ?reports.StartedBy {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const index = self.findTurnWorkLocked(child_id) orelse return null;
        return self.turn_works.items[index].started_by;
    }

    fn openTurnWorkLocked(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        started_by: reports.StartedBy,
        worker: ?*worker_runtime.WorkerRuntime,
        open_now: bool,
    ) ![]u8 {
        const suffix = try session_store.generateSessionId(self.alloc);
        defer self.alloc.free(suffix);
        const work_id = try alloc.print("{s}:{s}", .{ if (started_by == .user) "fxuser" else "fxwake", suffix });
        errdefer alloc.free(work_id);
        var work: TurnWork = .{
            .child_id = try self.alloc.dupe(u8, child_id),
            .work_id = undefined,
            .started_by = started_by,
            .worker = worker,
            .opened = open_now,
        };
        errdefer self.alloc.free(work.child_id);
        work.work_id = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(work.work_id);
        try self.turn_works.append(self.alloc, work);
        self.managed.noteStartChange();
        errdefer _ = self.turn_works.pop();
        const was_busy = self.isBusyLocked(child_id);
        try self.markBusyLocked(child_id);
        errdefer if (!was_busy) self.clearBusyLocked(child_id);
        if (open_now) try self.startTurnWorkInLog(child_id, work_id, started_by);
        debug_trace.eventfDynamic("mailbox", if (started_by == .user) "user_work" else "turn_work", .{}, "child={s} work_id={s} started_by={s} opened={}", .{ child_id, work_id, @tagName(started_by), open_now });
        return work_id;
    }

    fn startTurnWorkInLog(self: *Runtime, child_id: []const u8, work_id: []const u8, started_by: reports.StartedBy) !void {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        const agent = child.agentName() orelse return error.OneOffChild;
        _ = try registry.startPersistentWork(self.alloc, agent, null, .{
            .id = @constCast(work_id),
            .message = @constCast(""),
            .created_at_ms = io_mod.milliTimestamp(),
            .started_by = started_by,
        });
        try self.managed.state_store.save(self.alloc, registry);
    }

    fn openWaitingTurnWorkLocked(self: *Runtime, child_id: []const u8) union(enum) { none, opened, ended: TurnWork } {
        const index = self.findTurnWorkLocked(child_id) orelse return .none;
        const work = &self.turn_works.items[index];
        if (work.opened) return .none;
        self.startTurnWorkInLog(child_id, work.work_id, work.started_by) catch |err| {
            debug_trace.eventf("mailbox", "turn_work_failed", .{}, "child={s} work_id={s} err={s}", .{ child_id, work.work_id, @errorName(err) });
            var dropped = self.turn_works.swapRemove(index);
            dropped.deinit(self.alloc);
            return .none;
        };
        work.opened = true;
        debug_trace.eventf("mailbox", "turn_work_opened", .{}, "child={s} work_id={s}", .{ child_id, work.work_id });
        if (work.ended == null) return .opened;
        return .{ .ended = self.turn_works.swapRemove(index) };
    }

    pub fn endUserWork(self: *Runtime, child_id: []const u8, work_id: []const u8, outcome: child_state.Outcome, reply: []const u8) void {
        var work = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const index = self.findTurnWorkLocked(child_id) orelse return;
            const item = &self.turn_works.items[index];
            if (!std.mem.eql(u8, item.work_id, work_id)) return;
            if (!item.opened) {
                const owned = self.alloc.dupe(u8, reply) catch "";
                item.ended = .{ .outcome = outcome, .reply = @constCast(owned) };
                debug_trace.eventf("mailbox", "turn_work_ended_early", .{}, "child={s} work_id={s} outcome={s}", .{ child_id, work_id, @tagName(outcome) });
                return;
            }
            break :blk self.turn_works.swapRemove(index);
        };
        defer work.deinit(self.alloc);
        var posted = self.finishTurnWork(work, outcome, reply);
        if (end_test_controls.settleArmed()) end_test_controls.holdBeforeSettle(child_id);
        defer self.settleCloseThenNudge(child_id, !posted);
        while (self.startPendingAfterTurn(child_id)) |failed| {
            defer failed.deinit(self.alloc);
            start_test_controls.failedStartEnded(child_id);
            _ = self.reportFailedStart(child_id, failed);
        }
        if (self.deliverClosingDrop(child_id)) posted = true;
    }

    fn settleCloseThenNudge(self: *Runtime, child_id: []const u8, nudge: bool) void {
        end_test_controls.holdBeforeCloseSettle(child_id);
        if (self.settleCloseFor(child_id, nudge) == .left) return;
        if (nudge) self.nudgeWaiter();
    }

    const FailedStart = struct {
        work_id: []u8,
        report_owed: bool,
        end: child_state.EndFacts,
        err: anyerror,
        messages: usize,
        saved: bool,

        fn deinit(self: FailedStart, alloc: Allocator) void {
            alloc.free(self.work_id);
        }
    };

    fn reportFailedStart(self: *Runtime, child_id: []const u8, failed: FailedStart) bool {
        const posted = self.deliverEnd(.{
            .child_id = child_id,
            .work_id = failed.work_id,
            .outcome = .failed,
            .failure = execution.failureDiagnosticValue(managed_owner.start_failed_code, @errorName(failed.err)),
            .report_owed = failed.report_owed,
            .end = endWithUnrun(failed.end, failed.messages),
            .start_held = failed.err == error.ChildBusy,
        });
        if (!posted or !failed.report_owed) debug_trace.logf("mailbox", "failed start not reported child={s} work_id={s} messages={d} error={s} owed={} saved={}: its messages never ran", .{ child_id, failed.work_id, failed.messages, @errorName(failed.err), failed.report_owed, failed.saved });
        self.forgetCall(failed.work_id);
        return posted;
    }

    fn reportDroppedLeftovers(self: *Runtime, end: managed_owner.WorkEnd, drops: LeftoverDrops) bool {
        var posted = false;
        const owed = !self.managed.treeClosed();
        for (end.leftovers, 0..) |work, index| {
            if (!drops.has(index)) continue;
            if (self.reportFailedStart(end.child_id, .{
                .work_id = work.id,
                .report_owed = owed,
                .end = .{ .started_by = .parent },
                .err = drops.err,
                .messages = 1,
                .saved = false,
            })) posted = true;
        }
        if (drops.lost > 0 and self.reportFailedStart(end.child_id, .{
            .work_id = &.{},
            .report_owed = owed,
            .end = .{ .started_by = .parent },
            .err = error.OutOfMemory,
            .messages = drops.lost,
            .saved = false,
        })) posted = true;
        if (drops.beyond > 0) debug_trace.logf("mailbox", "leftovers dropped unreported child={s} count={d}: they could not be queued again and never ran", .{ end.child_id, drops.beyond });
        return posted;
    }

    fn startPendingAfterTurn(self: *Runtime, child_id: []const u8) ?FailedStart {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.closingIndexLocked(child_id) != null) {
            _ = self.dropPendingLocked(child_id, "closed");
            self.clearBusyLocked(child_id);
            return null;
        }
        const messages = switch (self.startNextPendingLocked(child_id)) {
            .none => {
                self.clearBusyLocked(child_id);
                return null;
            },
            .dropped => |dropped| return dropped,
            .saved => |count| count,
        };
        _ = self.managed.start(child_id, messages) catch |err| {
            debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} error={s} messages={d}", .{ child_id, @errorName(err), messages });
            const ended = self.managed.endUnstarted(child_id, null, err, true, messages) orelse {
                debug_trace.logf("mailbox", "waiting message lost child={s} messages={d} error={s}: its start failed and the failure could not be recorded", .{ child_id, messages, @errorName(err) });
                self.clearBusyLocked(child_id);
                return null;
            };
            return .{ .work_id = ended.work_id, .report_owed = ended.report_owed, .end = ended.end, .err = err, .messages = messages, .saved = true };
        };
        return null;
    }

    fn finishTurnWork(self: *Runtime, work: TurnWork, outcome: child_state.Outcome, reply: []const u8) bool {
        const finished = self.managed.finishTurnWork(work.child_id, work.work_id, outcome, work.started_by, switch (work.stopped_by) {
            .none => .none,
            .parent => .parent,
            .user => .user,
        });
        return self.deliverEnd(.{
            .child_id = work.child_id,
            .work_id = work.work_id,
            .outcome = outcome,
            .report_owed = finished.report_owed,
            .reply = reply,
            .end = finished.end,
        });
    }

    fn dropStart(self: *Runtime, item: *Pending, err: anyerror, messages: usize) NextStart {
        debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s} messages={d}", .{ item.child_id, item.work.id, @errorName(err), messages });
        const work_id = item.work.id;
        item.work.id = &.{};
        return .{ .dropped = .{
            .work_id = work_id,
            .report_owed = !self.managed.treeClosed(),
            .end = .{ .started_by = item.work.started_by },
            .err = err,
            .messages = messages,
            .saved = false,
        } };
    }

    fn waitForMail(self: *Runtime, alloc: Allocator, options: ExecuteOptions) !ManagedExecutionResult {
        const worker = options.caller_worker orelse return self.refuse(alloc, .wait_unavailable);
        if (try self.holdForUserAnswer(options)) {
            debug_trace.eventf("mailbox", "wait_skipped", .{}, "agent={s} reason=user_answer_owed", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = answer_owed });
        }
        self.setWaiter(worker);
        defer self.setWaiter(null);
        if (self.nothingCanArrive(worker)) {
            debug_trace.eventf("mailbox", "wait_skipped", .{}, "agent={s} reason=quiet", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = nothing_can_arrive });
        }
        var roster_arena = std.heap.ArenaAllocator.init(alloc);
        defer roster_arena.deinit();
        const waited_for = try self.roster(roster_arena.allocator(), true);
        debug_trace.eventf("mailbox", "wait_begin", .{}, "agent={s}", .{self.ownerName()});
        const wake = self.awaitPost(worker) orelse {
            debug_trace.eventf("mailbox", "wait_end", .{}, "agent={s} reason=quiet", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = nothing_can_arrive, .subagents = waited_for });
        };
        const read: MailRead = if (wake == .posted and worker.queuedMailJoinsTurn()) .this_turn else .next_turn;
        const senders: MailSenders = if (wake == .posted) worker.queuedAuthors() else .empty;
        debug_trace.eventf("mailbox", "wait_end", .{}, "agent={s} reason={s} said={s} user={} parent={} child={}", .{
            self.ownerName(),
            @tagName(wake),
            if (read == .this_turn) "follows" else "next",
            senders.contains(.user),
            senders.contains(.parent),
            senders.contains(.child),
        });
        return switch (wake) {
            .posted => self.encodeManaged(alloc, .{
                .ok = true,
                .result = try mailArrivedText(roster_arena.allocator(), senders, read),
                .subagents = waited_for,
            }),
            .nudged => self.encodeManaged(alloc, .{ .ok = true, .result = nudgedWaitResult(false), .subagents = waited_for }),
            .nudged_for_restart => self.encodeManaged(alloc, .{ .ok = true, .result = nudgedWaitResult(true), .subagents = waited_for }),
            .stopped => error.Cancelled,
        };
    }

    pub fn rosterNames(self: *Runtime, alloc: Allocator, working_only: bool) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const names = try self.roster(arena.allocator(), working_only);
        if (names.len == 0) return null;
        return try std.mem.join(alloc, ", ", names);
    }

    fn roster(self: *Runtime, alloc: Allocator, working_only: bool) ![]const []const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        return self.rosterOf(alloc, registry, working_only);
    }

    fn rosterOf(self: *Runtime, alloc: Allocator, registry: child_state.Registry, working_only: bool) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            if (working_only and !self.isBusyLocked(child.id)) continue;
            try names.append(alloc, name);
        }
        return names.items;
    }

    const NoteKind = enum { kept, fresh };

    fn refuseNotOpen(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const open = try self.roster(scratch.allocator(), false);
        return self.refuse(alloc, .{ .child_unavailable = .{ .not_open = .{ .agent = agent, .open = open } } });
    }

    const ChildState = enum {
        awaiting_approval,
        awaiting_answer,
        working,
        interrupted,
        finished,
        idle,
        refusing,

        fn label(self: ChildState) []const u8 {
            return switch (self) {
                .awaiting_approval => "waiting for an approval",
                .awaiting_answer => "waiting for the user's answer",
                .working => "working",
                .interrupted => "interrupted",
                .finished => "finished",
                .idle => "idle",
                .refusing => "refuses messages until fx restarts",
            };
        }

        fn noteLabel(self: ChildState, kind: NoteKind) []const u8 {
            return switch (kind) {
                .fresh => self.label(),
                .kept => switch (self) {
                    inline .awaiting_approval, .awaiting_answer => |state| comptime state.label() ++ " when this turn started",
                    .working, .interrupted, .finished, .idle, .refusing => self.label(),
                },
            };
        }
    };

    fn userWaitsLocked(self: *Runtime, alloc: Allocator) ![]const managed_owner.Owner.UserWaiting {
        var waits: std.ArrayList(managed_owner.Owner.UserWaiting) = .empty;
        for (self.turn_works.items) |work| {
            const worker = work.worker orelse continue;
            const waiting_for = worker.userWait() orelse continue;
            try waits.append(alloc, .{ .child_id = work.child_id, .wait = waiting_for });
        }
        try waits.appendSlice(alloc, try self.managed.userWaits(alloc));
        return waits.items;
    }

    fn childStateLocked(self: *const Runtime, child: child_state.Child, waits: []const managed_owner.Owner.UserWaiting) ChildState {
        const open = child.phase == .running or child.phase == .awaiting_approval;
        if (open and !self.isBusyLocked(child.id) and !self.inTurnWorkLocked(child.id)) return .refusing;
        if (child.phase == .awaiting_approval) return .awaiting_approval;
        if (self.isBusyLocked(child.id)) {
            for (waits) |entry| if (std.mem.eql(u8, entry.child_id, child.id)) return switch (entry.wait) {
                .approval => .awaiting_approval,
                .question => .awaiting_answer,
            };
            return .working;
        }
        return switch (child.phase) {
            .interrupted => .interrupted,
            .finished => .finished,
            else => .idle,
        };
    }

    const max_named_idle: usize = 8;

    fn idleOthers(self: *Runtime, alloc: Allocator, except_child_id: []const u8) ![]const IdleEntry {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        var entries: std.ArrayList(IdleEntry) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (std.mem.eql(u8, child.id, except_child_id)) continue;
            if (self.closingIndexLocked(child.id) != null or self.hasPendingLocked(child.id)) continue;
            if (self.childStateLocked(child, &.{}) != .idle) continue;
            try entries.append(alloc, .{ .name = name, .purpose = child.purpose });
        }
        return entries.items;
    }

    const max_team_listed: usize = 20;

    pub fn teamNote(self: *Runtime, alloc: Allocator, turn_id: u64) Allocator.Error!?[]u8 {
        if (turn_id != 0) {
            self.team_mutex.lockUncancelable(io_mod.getIo());
            defer self.team_mutex.unlock(io_mod.getIo());
            if (self.team_turn == turn_id) return if (self.team_note) |note| try alloc.dupe(u8, note) else null;
        }
        const started = io_mod.nanoTimestamp();
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const kind: NoteKind = if (turn_id == 0) .fresh else .kept;
        const built = self.buildTeamNote(scratch.allocator(), kind) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.eventf("subagent", "team_note_unavailable", .{}, "agent={s} turn={d} err={s}", .{ self.ownerName(), turn_id, @errorName(err) });
                return null;
            },
        };
        debug_trace.eventf("subagent", "team_note", .{}, "agent={s} turn={d} listed={d} more={d} bytes={d} build_us={d}", .{
            self.ownerName(),                 turn_id,                                           built.listed, built.more,
            if (built.note) |n| n.len else 0, @divTrunc(io_mod.nanoTimestamp() - started, 1000),
        });
        if (turn_id != 0) {
            const kept = if (built.note) |note| try self.alloc.dupe(u8, note) else null;
            self.team_mutex.lockUncancelable(io_mod.getIo());
            defer self.team_mutex.unlock(io_mod.getIo());
            if (self.team_note) |old| self.alloc.free(old);
            self.team_note = kept;
            self.team_turn = turn_id;
        }
        return if (built.note) |note| try alloc.dupe(u8, note) else null;
    }

    const BuiltTeam = struct { note: ?[]const u8, listed: usize, more: usize };

    fn buildTeamNote(self: *Runtime, alloc: Allocator, kind: NoteKind) !BuiltTeam {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const waits = try self.userWaitsLocked(alloc);
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        var rows: std.ArrayList(TeamRow) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            try rows.append(alloc, .{
                .name = name,
                .state = self.childStateLocked(child, waits).noteLabel(kind),
                .outcome = if (child.last_outcome) |outcome| @tagName(outcome) else null,
                .purpose = child.purpose,
            });
        }
        if (rows.items.len == 0) return .{ .note = null, .listed = 0, .more = 0 };
        const listed = @min(rows.items.len, max_team_listed);
        return .{ .note = try teamNoteText(alloc, rows.items, max_team_listed), .listed = listed, .more = rows.items.len - listed };
    }

    fn statusOf(self: *Runtime, alloc: Allocator, agent: ?[]const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        var listed: usize = 0;
        var open: std.ArrayList([]const u8) = .empty;
        const calls = try self.managed.currentCalls(a);
        const now_ms = io_mod.milliTimestamp();
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const waits = try self.userWaitsLocked(a);
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(a);
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            if (agent) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            if (agent == null) try open.append(a, name);
            var waiting: usize = 0;
            for (self.pending.items) |item| {
                if (std.mem.eql(u8, item.child_id, child.id)) waiting += 1;
            }
            if (listed > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
            out.writer.print("{s}: {s}", .{ name, self.childStateLocked(child, waits).label() }) catch return error.OutOfMemory;
            if (self.isBusyLocked(child.id)) for (calls) |entry| {
                if (!std.mem.eql(u8, entry.child_id, child.id)) continue;
                out.writer.print(", in {s} for ", .{entry.call.label()}) catch return error.OutOfMemory;
                activity_status.writeElapsed(&out.writer, @intCast(entry.call.runningMs(now_ms) / std.time.ms_per_s)) catch return error.OutOfMemory;
                break;
            };
            if (waiting > 0) out.writer.print(", {d} waiting message{s}", .{ waiting, if (waiting == 1) "" else "s" }) catch return error.OutOfMemory;
            if (child.last_outcome) |outcome| out.writer.print(", last work {s}", .{@tagName(outcome)}) catch return error.OutOfMemory;
            out.writer.print(", reports {s}", .{@tagName(child.report_rule)}) catch return error.OutOfMemory;
            if (child.purpose) |purpose| out.writer.print(". For: {s}", .{purpose}) catch return error.OutOfMemory;
            listed += 1;
        }
        for (self.user_closed.items) |name| {
            if (agent) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            if (registry.findPersistent(name) != null) continue;
            if (listed > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
            out.writer.print("{s}: closed by the user; a message to it starts a new one with no history", .{name}) catch return error.OutOfMemory;
            listed += 1;
        }
        if (agent) |wanted| if (listed == 0) {
            const open_now = try self.rosterOf(a, registry, false);
            return self.refuse(alloc, .{ .child_unavailable = .{ .not_open = .{ .agent = wanted, .open = open_now } } });
        };
        if (listed == 0) out.writer.writeAll("No subagents yet.") catch return error.OutOfMemory;
        return self.encodeManaged(alloc, .{ .ok = true, .result = out.written(), .subagents = if (agent == null) open.items else null });
    }

    fn stopChild(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        const dropped, const stopped = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const waiting = self.dropPendingLocked(child_id, "stopped");
            const unread = self.managed.stop(child_id);
            end_test_controls.holdInStop(child_id);
            if (unread) |count| break :blk .{ waiting + count, true };
            break :blk .{ waiting + self.managed.takeDropped(child_id), self.stopTurnWorkLocked(child_id) };
        };
        self.refuseAfterCancel(child_id, stopped_approval_feedback);
        debug_trace.eventf("mailbox", "stop", .{}, "target={s} by=parent running={} dropped={d}", .{ child_id, stopped, dropped });
        const dropped_text = switch (dropped) {
            0 => "",
            1 => "the message waiting for it was dropped",
            else => try a.print("the {d} messages waiting for it were dropped", .{dropped}),
        };
        const text = if (stopped)
            try a.print("Stopped {s}: its turn ended{s}{s}.", .{ agent, if (dropped > 0) ", and " else "", dropped_text })
        else
            try a.print("{s} was not working{s}{s}.", .{ agent, if (dropped > 0) "; " else "", dropped_text });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    fn answerApproval(
        self: *Runtime,
        alloc: Allocator,
        agent: []const u8,
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
        approval_check: ?ApprovalCheck,
    ) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        var pending = (try self.approvals.firstPendingForChild(a, child_id)) orelse
            return self.encodeManaged(alloc, .{
                .ok = true,
                .result = try a.print("{s} has no approval request waiting.", .{agent}),
            });
        defer pending.deinit(a);
        const label = pending.request.view().label;
        var unchecked = approval_check == null;
        var denial: ?[]const u8 = null;
        if (decision != .deny) {
            if (approval_check) |check| {
                denial = check.check_fn(check.context, a, pending.call) catch |err| blk: {
                    debug_trace.logf("subagent", "approval check failed agent={s} err={s}", .{ agent, @errorName(err) });
                    unchecked = true;
                    break :blk null;
                };
            }
        }
        if (decision != .deny and (unchecked or denial != null)) {
            const reason = denial orelse unchecked_approval_feedback;
            const resolution = self.approvals.resolve(
                pending.request_id,
                pending.child_id,
                .deny,
                reason,
                io_mod.milliTimestamp(),
            ) catch |err| switch (err) {
                error.RequestNotFound => {
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                    return self.encodeManaged(alloc, .{
                        .ok = true,
                        .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                    });
                },
                else => |other| {
                    debug_trace.logf("subagent", "approval answer failed agent={s} err={s}", .{ agent, @errorName(other) });
                    return self.encodeManaged(alloc, .{
                        .ok = false,
                        .error_code = "approval_not_answered",
                        .result = try a.print("fx could not answer {s}'s approval request: {s}. Call status, then try again.", .{ agent, @errorName(other) }),
                    });
                },
            };
            if (resolution == .rejected) {
                debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
                return self.encodeManaged(alloc, .{
                    .ok = true,
                    .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                });
            }
            const text = if (denial) |why|
                try a.print("Refused {s}'s request: {s}. Your permissions did not allow it: {s}", .{ agent, label, why })
            else
                try a.print("Refused {s}'s request: {s}. fx cannot check it against your permissions here.", .{ agent, label });
            return self.encodeManaged(alloc, .{ .ok = true, .result = text });
        }
        const resolution = self.approvals.resolve(
            pending.request_id,
            pending.child_id,
            decision,
            feedback,
            io_mod.milliTimestamp(),
        ) catch |err| switch (err) {
            error.RequestNotFound => {
                debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                return self.encodeManaged(alloc, .{
                    .ok = true,
                    .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                });
            },
            else => |other| {
                debug_trace.logf("subagent", "approval answer failed agent={s} err={s}", .{ agent, @errorName(other) });
                return self.encodeManaged(alloc, .{
                    .ok = false,
                    .error_code = "approval_not_answered",
                    .result = try a.print("fx could not answer {s}'s approval request: {s}. Call status, then try again.", .{ agent, @errorName(other) }),
                });
            },
        };
        if (resolution == .rejected) {
            debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
            return self.encodeManaged(alloc, .{
                .ok = true,
                .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
            });
        }
        const text = if (decision == .deny)
            try a.print("Refused {s}'s request: {s}.", .{ agent, label })
        else
            try a.print("Allowed {s}'s request: {s}.", .{ agent, label });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    fn refuseAfterCancel(self: *Runtime, child_id: []const u8, feedback: []const u8) void {
        _ = self.approvals.refuseChild(child_id, feedback);
    }

    fn stopTurnWorkLocked(self: *Runtime, child_id: []const u8) bool {
        const index = self.findTurnWorkLocked(child_id) orelse return false;
        const work = &self.turn_works.items[index];
        work.stopped_by = .parent;
        if (work.worker) |worker| worker.requestTurnCancel();
        return true;
    }

    pub const CloseBy = enum { parent, user };

    pub const Closed = struct { stopped: bool, dropped: usize };

    pub fn closeChild(self: *Runtime, child_id: []const u8, by: CloseBy) !?Closed {
        var name_buf: [domain.max_agent_name_bytes]u8 = undefined;
        const name: ?[]const u8 = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(self.alloc);
            defer registry.deinit(self.alloc);
            const child = registry.findById(child_id) orelse return null;
            const value = child.agentName() orelse break :blk null;
            @memcpy(name_buf[0..value.len], value);
            break :blk name_buf[0..value.len];
        };
        const result: Closed, const settle_now = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            if (self.closingIndexLocked(child_id) != null) break :blk .{ .{ .stopped = false, .dropped = 0 }, false };
            const owned = try self.alloc.dupe(u8, child_id);
            errdefer self.alloc.free(owned);
            const unseen = try self.alloc.dupe(u8, child_id);
            errdefer self.alloc.free(unseen);
            try self.closing.ensureUnusedCapacity(self.alloc, 1);
            try self.closed_unseen.ensureUnusedCapacity(self.alloc, 1);
            const dropped = self.dropPendingLocked(child_id, "closed");
            for (self.start_waits.items) |wait| {
                if (std.mem.eql(u8, wait.child_id, child_id)) wait.closed = true;
            }
            var unread: usize = 0;
            var ended_turn = false;
            const stopped = switch (by) {
                .parent => if (self.managed.stop(child_id)) |count| ended: {
                    unread = count;
                    ended_turn = true;
                    break :ended true;
                } else false,
                .user => user: {
                    ended_turn = self.managed.closeByUser(child_id);
                    break :user ended_turn;
                },
            } or self.stopTurnWorkLocked(child_id);
            if (by == .parent) end_test_controls.holdInStop(child_id);
            if (!ended_turn) unread += self.managed.takeDropped(child_id);
            if (by == .user) {
                self.noteUserDropLocked(child_id, dropped + unread, true);
                if (name) |value| self.noteUserClosedLocked(value);
            }
            self.closing.appendAssumeCapacity(.{ .id = owned });
            self.managed.noteStartChange();
            self.closed_unseen.appendAssumeCapacity(unseen);
            self.closed_waiting.store(true, .release);
            debug_trace.eventf("mailbox", "close", .{}, "target={s} by={s} running={} dropped={d}", .{ child_id, @tagName(by), stopped, dropped + unread });
            break :blk .{ .{ .stopped = stopped, .dropped = dropped + unread }, !self.isBusyLocked(child_id) and !self.inTurnWorkLocked(child_id) };
        };
        self.refuseAfterCancel(child_id, if (by == .user) user_closed_approval_feedback else parent_closed_approval_feedback);
        if (settle_now and !self.settleClose(child_id)) return error.CloseNotSaved;
        return result;
    }

    fn closeNamed(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        const closed = (self.closeChild(child_id, .parent) catch |err| switch (err) {
            error.CloseNotSaved => return self.encodeManaged(alloc, .{
                .ok = false,
                .error_code = "close_not_saved",
                .result = try a.print("The close of {s} couldn't be saved, so it is still open.", .{agent}),
            }),
            else => return err,
        }) orelse return self.refuseNotOpen(alloc, agent);
        const dropped_text = switch (closed.dropped) {
            0 => "",
            1 => " The message waiting for it was dropped.",
            else => try a.print(" The {d} messages waiting for it were dropped.", .{closed.dropped}),
        };
        const text = try a.print("Closed {s}{s}.{s} A later message to {s} starts a new one.", .{
            agent,
            if (closed.stopped) ", ending its turn" else "",
            dropped_text,
            agent,
        });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    const CloseChildFn = *const fn (*Runtime, []const u8, CloseBy) anyerror!?Closed;

    const BatchCloseState = struct {
        closed_count: usize = 0,
        lines_written: usize = 0,
        any_not_open: bool = false,
        any_not_saved: bool = false,
        first_err: ?anyerror = null,
    };

    fn callCloseChild(self: *Runtime, child_id: []const u8, by: CloseBy) anyerror!?Closed {
        return self.closeChild(child_id, by);
    }

    fn recordBatchCloseError(
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        agent: []const u8,
        child_id: ?[]const u8,
        err: anyerror,
    ) Allocator.Error!void {
        if (state.first_err == null) state.first_err = err;
        debug_trace.logf(
            "mailbox",
            "close failed child={s} agent={s} err={s}",
            .{ child_id orelse "unknown", agent, @errorName(err) },
        );
        writer.print("The close of {s} failed, so it is still open.\n", .{agent}) catch return error.OutOfMemory;
        state.lines_written += 1;
    }

    fn recordBatchNotOpen(
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        agent: []const u8,
    ) !void {
        writer.print("No open subagent is named \"{s}\".\n", .{agent}) catch return error.OutOfMemory;
        state.lines_written += 1;
        state.any_not_open = true;
    }

    fn closeManyAgent(
        self: *Runtime,
        a: Allocator,
        agent: []const u8,
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        close_fn: CloseChildFn,
    ) !void {
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        };
        const id = child_id orelse {
            try recordBatchNotOpen(writer, state, agent);
            return;
        };
        const closed_opt = close_fn(self, id, .parent) catch |err| switch (err) {
            error.CloseNotSaved => {
                writer.print("The close of {s} couldn't be saved, so it is still open.\n", .{agent}) catch return error.OutOfMemory;
                state.lines_written += 1;
                state.any_not_saved = true;
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => return recordBatchCloseError(writer, state, agent, id, err),
        };
        const closed = closed_opt orelse {
            try recordBatchNotOpen(writer, state, agent);
            return;
        };
        const dropped_text = switch (closed.dropped) {
            0 => "",
            1 => " The message waiting for it was dropped.",
            else => a.print(" The {d} messages waiting for it were dropped.", .{closed.dropped}) catch "",
        };
        state.closed_count += 1;
        writer.print("Closed {s}{s}.{s}\n", .{
            agent,
            if (closed.stopped) ", ending its turn" else "",
            dropped_text,
        }) catch return error.OutOfMemory;
        state.lines_written += 1;
    }

    fn closeMany(self: *Runtime, alloc: Allocator, agents_list: []const []const u8) !ManagedExecutionResult {
        return self.closeManyWith(alloc, agents_list, callCloseChild);
    }

    fn batchRoster(self: *Runtime, alloc: Allocator) ![]const []const u8 {
        if (comptime @import("builtin").is_test) {
            if (self.test_batch_roster_error) |err| return err;
        }
        return self.roster(alloc, false);
    }

    fn closeManyWith(
        self: *Runtime,
        alloc: Allocator,
        agents_list: []const []const u8,
        close_fn: CloseChildFn,
    ) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();

        var out: std.Io.Writer.Allocating = .init(a);
        var state: BatchCloseState = .{};

        for (agents_list) |agent| {
            const closed_before = state.closed_count;
            self.closeManyAgent(a, agent, &out.writer, &state, close_fn) catch |err| {
                if (state.closed_count > closed_before) return error.OutOfMemory;
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try recordBatchCloseError(&out.writer, &state, agent, null, err);
            };
        }

        if (state.lines_written == 0) {
            return state.first_err orelse error.Unexpected;
        }

        if (state.any_not_open) {
            if (self.batchRoster(a)) |open| {
                refusal.writeOpenRoster(&out.writer, open) catch return error.OutOfMemory;
                out.writer.writeByte('\n') catch return error.OutOfMemory;
            } else |err| {
                if (state.closed_count == 0) return err;
                debug_trace.logf("mailbox", "batch close roster skipped err={s}", .{@errorName(err)});
            }
        }
        out.writer.writeAll("A later message to a closed name starts a new one.") catch return error.OutOfMemory;

        if (state.closed_count > 0) {
            return self.encodeManaged(alloc, .{ .ok = true, .result = out.written() });
        }
        const err_code: []const u8 = if (state.any_not_saved)
            "close_not_saved"
        else if (!state.any_not_open and state.first_err != null)
            @tagName(std.meta.Tag(refusal.Refusal).host_failure)
        else
            @tagName(std.meta.Tag(refusal.Refusal).child_unavailable);
        return self.encodeManaged(alloc, .{
            .ok = false,
            .error_code = err_code,
            .result = out.written(),
        });
    }

    pub fn hasClosed(self: *const Runtime) bool {
        return self.closed_waiting.load(.acquire);
    }

    pub fn takeClosed(self: *Runtime, alloc: Allocator) ![][]u8 {
        if (!self.closed_waiting.load(.acquire)) return &.{};
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const ids = try alloc.alloc([]u8, self.closed_unseen.items.len);
        var moved: usize = 0;
        errdefer {
            for (ids[0..moved]) |id| alloc.free(id);
            alloc.free(ids);
        }
        for (self.closed_unseen.items) |id| {
            ids[moved] = try alloc.dupe(u8, id);
            moved += 1;
        }
        for (self.closed_unseen.items) |id| self.alloc.free(id);
        self.closed_unseen.clearRetainingCapacity();
        self.closed_waiting.store(false, .release);
        return ids;
    }

    fn removeStartWaitLocked(self: *Runtime, wait: *StartWait) void {
        for (self.start_waits.items, 0..) |item, index| {
            if (item != wait) continue;
            _ = self.start_waits.swapRemove(index);
            return;
        }
    }

    fn closingIndexLocked(self: *const Runtime, child_id: []const u8) ?usize {
        for (self.closing.items, 0..) |entry, index| if (std.mem.eql(u8, entry.id, child_id)) return index;
        return null;
    }

    fn endClosingWorkLocked(self: *Runtime, end: managed_owner.WorkEnd) bool {
        if (self.closingIndexLocked(end.child_id) == null) return false;
        self.forgetCallLocked(end.work_id);
        _ = self.dropPendingLocked(end.child_id, "closed");
        if (self.findTurnWorkLocked(end.child_id)) |index| if (!self.turn_works.items[index].opened) {
            var waiting = self.turn_works.swapRemove(index);
            debug_trace.eventf("mailbox", "turn_work_dropped", .{}, "child={s} work_id={s} reason=closed", .{ end.child_id, waiting.work_id });
            waiting.deinit(self.alloc);
        };
        self.clearBusyLocked(end.child_id);
        self.managed.markEnding(end.child_id);
        return true;
    }

    fn settleClose(self: *Runtime, child_id: []const u8) bool {
        return self.settleCloseFor(child_id, false) != .failed;
    }

    const Settled = enum {
        settled,
        failed,
        left,
    };

    fn settleCloseFor(self: *Runtime, child_id: []const u8, nudge_owed: bool) Settled {
        const work_id = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const index = self.closingIndexLocked(child_id) orelse return .settled;
            const entry = &self.closing.items[index];
            if (entry.settling) {
                if (nudge_owed) entry.nudge_after = true;
                return .left;
            }
            if (self.isBusyLocked(child_id) or self.inTurnWorkLocked(child_id)) return .settled;
            const id = self.alloc.print(close_work_prefix ++ "{s}", .{entry.id}) catch |err| {
                _ = self.finishCloseLocked(child_id, err);
                return .failed;
            };
            entry.settling = true;
            self.closing_changed.broadcast(io_mod.getIo());
            break :blk id;
        };
        defer self.alloc.free(work_id);
        const owned = work_id[close_work_prefix.len..];
        close_test_controls.holdWrite(owned);
        const failure: ?anyerror = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            if (close_test_controls.failedWrite()) |err| break :blk err;
            self.managed.state_store.close(owned, work_id) catch |err| break :blk err;
            break :blk null;
        };
        self.finishClose(owned, failure);
        if (failure != null) return .failed;
        debug_trace.eventf("mailbox", "closed", .{}, "child={s}", .{owned});
        self.managed.forgetFeedback(owned);
        return .settled;
    }

    fn finishClose(self: *Runtime, child_id: []const u8, failure: ?anyerror) void {
        const nudge_after = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            break :blk self.finishCloseLocked(child_id, failure);
        };
        if (nudge_after) self.nudgeWaiter();
    }

    fn finishCloseLocked(self: *Runtime, child_id: []const u8, failure: ?anyerror) bool {
        if (failure) |err| debug_trace.logf("mailbox", "close not written child={s} err={s}", .{ child_id, @errorName(err) });
        var nudge_after = false;
        if (self.closingIndexLocked(child_id)) |index| {
            const removed = self.closing.swapRemove(index);
            self.closing_changed.broadcast(io_mod.getIo());
            nudge_after = removed.nudge_after;
            self.alloc.free(removed.id);
        }
        if (failure == null) return nudge_after;
        for (self.closed_unseen.items, 0..) |id, index| {
            if (!std.mem.eql(u8, id, child_id)) continue;
            self.alloc.free(self.closed_unseen.orderedRemove(index));
            break;
        }
        if (self.closed_unseen.items.len == 0) self.closed_waiting.store(false, .release);
        return nudge_after;
    }

    fn messageParent(self: *Runtime, alloc: Allocator, text: []const u8, options: ExecuteOptions, from_root: bool) !ManagedExecutionResult {
        if (from_root and !self.owner_has_parent) return self.refuse(alloc, .{ .no_parent = .none });
        const sink = self.report_sink orelse return self.refuse(alloc, .{ .no_parent = .unreachable_now });
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const agent = if (from_root) "" else self.childName(arena.allocator(), options.caller_id) catch |err| blk: {
            debug_trace.logf("mailbox", "child name unavailable child={s} err={s}", .{ options.caller_id, @errorName(err) });
            break :blk options.caller_id;
        };
        const typed: []const []const u8 = if (options.caller_worker) |worker|
            worker.typedThisTurn(arena.allocator()) catch |err| blk: {
                debug_trace.logf("mailbox", "typed lines unavailable from={s} err={s}", .{ options.caller_id, @errorName(err) });
                break :blk &.{};
            }
        else
            &.{};
        sink.post(self, .{ .message = .{
            .to = if (from_root) .owners_parent else .owner,
            .agent = agent,
            .child_id = options.caller_id,
            .text = text,
            .user_typed = typed,
        } }) catch |err| return self.refuse(alloc, switch (err) {
            error.QueueFull => .{ .queue_full = .parent },
            error.ReceiverRestarting => .{ .no_parent = .restarting },
            else => .{ .no_parent = .unreachable_now },
        });
        debug_trace.eventf("mailbox", "post", .{}, "from={s} to={s} typed={d}", .{ options.caller_id, if (from_root) "owners_parent" else self.ownerName(), typed.len });
        return self.encodeManaged(alloc, .{ .ok = true, .result = "Sent to your parent. It arrives as your message, never as the user's." });
    }

    pub fn noteChildWaiting(self: *Runtime, child_id: []const u8, name: []const u8, reason: []const u8, resend: bool) void {
        const sink = self.report_sink orelse return debug_trace.logf("mailbox", "waiting note dropped child={s} reason=no_parent", .{child_id});
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const text = waitingNoteText(arena.allocator(), reason, resend) catch |err|
            return debug_trace.logf("mailbox", "waiting note lost child={s} err={s}", .{ child_id, @errorName(err) });
        postNote(self, sink, child_id, name, text, "waiting");
    }

    pub fn noteChildNeedsUser(self: *Runtime, child_id: []const u8, name: []const u8, reason: []const u8) void {
        const sink = self.report_sink orelse return debug_trace.logf("mailbox", "needs_user note dropped child={s} reason=no_parent", .{child_id});
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const text = needsUserNoteText(arena.allocator(), reason) catch |err|
            return debug_trace.logf("mailbox", "needs_user note lost child={s} err={s}", .{ child_id, @errorName(err) });
        postNote(self, sink, child_id, name, text, "needs_user");
    }

    pub fn withdrawAnsweredApproval(self: *Runtime, child_id: []const u8) usize {
        return self.approvals.withdrawChild(child_id);
    }

    pub fn noteChildApproval(self: *Runtime, child_id: []const u8, name: []const u8, label: []const u8) bool {
        if (!self.childListed(child_id)) {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=closed", .{child_id});
            return false;
        }
        const sink = self.report_sink orelse {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=no_parent", .{child_id});
            return false;
        };
        var stored: [live_metrics.max_label_bytes]u8 = undefined;
        const action = stored[0..live_metrics.storeLabel(&stored, label)];
        var buffer: [live_metrics.max_label_bytes + 384]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("fx: I wait for your approval to run: {s}. Answer with the subagent tool, action \"approve\" or \"deny\" and agent \"{s}\"; deny's message tells me why. Ask the user first only when the action is risky or you cannot judge it.", .{ action, name }) catch {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=too_long", .{child_id});
            return false;
        };
        sink.post(self, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = writer.buffered() } }) catch |err| {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason={s}", .{ child_id, @errorName(err) });
            return false;
        };
        debug_trace.eventf("mailbox", "approval_note_posted", .{}, "child={s}", .{child_id});
        return true;
    }

    pub fn noteChildQuiet(self: *Runtime, child_id: []const u8, name: []const u8, crossing: types.QuietCrossing) void {
        if (!self.childOpen(child_id)) return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=closed quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        const sink = self.report_sink orelse return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=no_parent quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        var label: [live_metrics.max_label_bytes]u8 = undefined;
        const command = label[0..live_metrics.storeLabel(&label, crossing.command)];
        var buffer: [live_metrics.max_label_bytes + 256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        quietNoteText(&writer, command, crossing.quiet_ms, crossing.activity) catch
            return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=too_long quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        sink.post(self, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = writer.buffered() } }) catch |err|
            return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason={s} quiet_ms={d}", .{ child_id, @errorName(err), crossing.quiet_ms });
        debug_trace.eventf("mailbox", "quiet_note_posted", .{}, "child={s} quiet_ms={d}", .{ child_id, crossing.quiet_ms });
    }

    fn childListed(self: *Runtime, child_id: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "approval note check failed child={s} err={s}", .{ child_id, @errorName(err) });
            return false;
        };
        for (registry.children) |child| if (std.mem.eql(u8, child.id, child_id)) return true;
        return false;
    }

    fn childOpen(self: *Runtime, child_id: []const u8) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.closingIndexLocked(child_id) != null) return false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "quiet note check failed child={s} err={s}", .{ child_id, @errorName(err) });
            return false;
        };
        for (registry.children) |child| if (std.mem.eql(u8, child.id, child_id)) return true;
        return false;
    }

    pub fn noteChildCall(self: *Runtime, child_id: []const u8, call_id: []const u8, label: ?[]const u8) void {
        self.managed.noteCall(child_id, call_id, label, io_mod.milliTimestamp());
    }

    const ChildProfile = union(enum) {
        loaded: profiles.Profile,
        rejected: model_contract.Result,
    };

    fn loadChildProfile(arena: Allocator, cache_roots: authority.ProfileCache.LoadRoots, name: []const u8) !ChildProfile {
        const roots = try profiles.Roots.init(arena, cache_roots.home, cache_roots.workspace_root);
        var failure: ?[]const u8 = null;
        const profile = profiles.load(arena, roots, name, &failure) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .rejected = .{ .ok = false, .error_code = "profile_unavailable", .result = failure } },
        };
        debug_trace.eventf("profile", "profile_admitted", .{}, "name={s} source={s} mode={s}", .{
            profile.name,
            @tagName(profile.source),
            if (profile.permission_mode) |mode| @tagName(mode) else "inherit",
        });
        return .{ .loaded = profile };
    }

    const OverrideModelResolution = union(enum) {
        accepted: ?[]const u8,
        rejected: model_contract.Result,
    };

    fn resolveOverrideModel(
        alloc: Allocator,
        override: model_contract.Override,
        options: ExecuteOptions,
    ) !OverrideModelResolution {
        const raw_model = override.model orelse return .{ .accepted = null };
        const resolver = options.model_override_resolver orelse {
            debug_trace.logf("subagent", "model override resolution skipped raw={s} reason=no_resolver", .{raw_model});
            return .{ .accepted = null };
        };
        switch (try resolver.resolve(alloc, raw_model)) {
            .no_catalog => {
                debug_trace.logf("subagent", "model override resolution skipped raw={s} reason=no_catalog", .{raw_model});
                return .{ .accepted = null };
            },
            .matched => |id| {
                if (!std.mem.eql(u8, id, raw_model)) {
                    debug_trace.logf(
                        "subagent",
                        "model override resolved raw={s} resolved={s}",
                        .{ raw_model, id },
                    );
                }
                return .{ .accepted = id };
            },
            .ambiguous => |candidates| {
                debug_trace.logf(
                    "subagent",
                    "model override rejected raw={s} code=ambiguous_model candidates={d}",
                    .{ raw_model, candidates.len },
                );
                return .{ .rejected = .{
                    .ok = false,
                    .error_code = "ambiguous_model",
                    .result = try modelOverrideFailureMessage(alloc, .ambiguous, raw_model, candidates),
                } };
            },
            .unknown => |candidates| {
                debug_trace.logf(
                    "subagent",
                    "model override rejected raw={s} code=unknown_model candidates={d}",
                    .{ raw_model, candidates.len },
                );
                return .{ .rejected = .{
                    .ok = false,
                    .error_code = "unknown_model",
                    .result = try modelOverrideFailureMessage(alloc, .unknown, raw_model, candidates),
                } };
            },
        }
    }

    fn managedOwnerValue(self: *Runtime) managed_owner.Owner {
        return .{
            .alloc = self.alloc,
            .children = self.children,
            .state_store = self.childStateStore(),
            .services = .{
                .context = self,
                .bind_fn = if (self.child_runner.bind_fn != null) bindChild else null,
                .capture_fn = captureAdmission,
                .run_fn = runChild,
            },
            .authority_resolver = &self.authority_resolver,
            .approvals = &self.approvals,
            .approval_note = .{ .context = self, .note_fn = noteApprovalHook },
        };
    }

    fn childStateStore(self: *Runtime) child_state.Store {
        return .{ .children = self.children, .parent_id = self.root_id };
    }

    const ManagedAdmission = union(enum) {
        ready: struct { child_id: []u8, created: bool = false, user_closed: bool = false },
        feedback: struct { child_id: []u8, work_id: []u8 },
        completed: struct {
            child_id: []u8,
            observation: managed_owner.Observation,
        },
        rejected: struct {
            child_id: ?[]u8 = null,
            refusal: refusal.Refusal,
        },
        start_failed: struct { child_id: []u8, cause: []const u8, ended: bool },

        fn deinit(self: *ManagedAdmission, alloc: Allocator) void {
            switch (self.*) {
                .ready => |ready| alloc.free(ready.child_id),
                .start_failed => |failed| alloc.free(failed.child_id),
                .feedback => |value| {
                    alloc.free(value.child_id);
                    alloc.free(value.work_id);
                },
                .completed => |completed| alloc.free(completed.child_id),
                .rejected => |failure| if (failure.child_id) |child_id| {
                    alloc.free(child_id);
                },
            }
            self.* = undefined;
        }
    };

    fn startSavedWorkLocked(self: *Runtime, child_id: []const u8, work_id: []const u8) ?anyerror {
        self.markBusyLocked(child_id) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=busy", .{ child_id, work_id, @errorName(err) });
            return err;
        };
        _ = self.managed.start(child_id, if (self.managed.hostsTurns()) 1 else 0) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=spawn", .{ child_id, work_id, @errorName(err) });
            self.clearBusyLocked(child_id);
            return err;
        };
        return null;
    }

    fn admitAndStartManagedWork(
        self: *Runtime,
        alloc: Allocator,
        request: model_contract.Request,
        operation_id: []const u8,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
        started_with: ?started_with_mod.StartedWith,
    ) !ManagedAdmission {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
        var admitted = try self.admitManagedWork(alloc, request, operation_id, options, resolved_model, started_with);
        errdefer admitted.deinit(alloc);
        if (admitted == .ready) {
            const child_id = admitted.ready.child_id;
            if (self.startSavedWorkLocked(child_id, operation_id)) |err| {
                const ended = if (self.managed.endUnstarted(child_id, operation_id, err, false, 1)) |end| done: {
                    end.deinit(self.alloc);
                    break :done true;
                } else false;
                debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} work_id={s} error={s} ended={}", .{ child_id, operation_id, @errorName(err), ended });
                admitted = .{ .start_failed = .{ .child_id = child_id, .cause = startCauseText(@errorName(err)), .ended = ended } };
                return admitted;
            }
            if (admitted.ready.created) {
                debug_trace.eventf("mailbox", "launch", .{}, "child={s} work_id={s}", .{ child_id, operation_id });
                if (request.agentName()) |name| admitted.ready.user_closed = self.forgetUserClosedLocked(name);
            } else debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=next_turn", .{ child_id, operation_id });
        }
        return admitted;
    }

    fn restartWaits(self: *const Runtime) bool {
        const ask = self.child_runner.restart_waits_fn orelse return false;
        return ask(self.child_runner.context);
    }

    fn admitManagedWork(
        self: *Runtime,
        alloc: Allocator,
        request: model_contract.Request,
        operation_id: []const u8,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
        started_with: ?started_with_mod.StartedWith,
    ) !ManagedAdmission {
        const fingerprint = model_contract.requestFingerprint(request);
        const defaults = effectiveDefaults(options.defaults, request.override(), resolved_model);
        debug_trace.logf(
            "subagent",
            "admission requested operation={s} action={s} agent={s} override={s}",
            .{
                operation_id,
                @tagName(request.action()),
                request.agentName() orelse "none",
                if (request.override().present()) "yes" else "no",
            },
        );
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        if (registry.findByOperation(operation_id)) |existing| {
            const observed = child_state.Registry.operationFingerprint(
                existing.*,
                operation_id,
            ) orelse return managedAdmissionRejected(
                alloc,
                existing.id,
                .operation_conflict,
            );
            if (!std.mem.eql(u8, &observed, &fingerprint)) {
                debug_trace.logf(
                    "subagent",
                    "admission rejected operation={s} child_id={s} code=operation_conflict",
                    .{ operation_id, existing.id },
                );
                return managedAdmissionRejected(
                    alloc,
                    existing.id,
                    .operation_conflict,
                );
            }
            try self.ensureManagedChildSeed(existing.id, defaults, true);
            if (existing.last_work_id) |work_id| {
                if (std.mem.eql(u8, work_id, operation_id)) return .{ .completed = .{
                    .child_id = try alloc.dupe(u8, existing.id),
                    .observation = .{
                        .phase = existing.phase,
                        .outcome = existing.last_outcome,
                        .failure = existing.last_failure,
                    },
                } };
            }
            return managedAdmissionReady(alloc, existing.id, false);
        }

        var active = try makeManagedWork(
            alloc,
            operation_id,
            fingerprint,
            request,
            options,
        );
        defer active.deinit(alloc);
        switch (request) {
            .wait, .status, .stop, .close, .approve, .deny => unreachable,
            .message => |message| {
                if (self.restartWaits()) {
                    const existing = if (registry.findPersistent(message.agent)) |child| child.id else null;
                    debug_trace.logf(
                        "subagent",
                        "admission rejected operation={s} child_id={s} agent={s} code=child_restarting reason=upgrade_restart",
                        .{ operation_id, existing orelse "", message.agent },
                    );
                    return managedAdmissionRejected(alloc, existing, .child_restarting);
                }
                if (registry.findPersistent(message.agent)) |child| {
                    if (self.closingIndexLocked(child.id) != null) return managedAdmissionRejected(alloc, child.id, .child_closing);
                    const override = request.override();
                    if (override.present() and !try self.overrideMatchesChild(child.*, override, resolved_model)) {
                        debug_trace.logf(
                            "subagent",
                            "admission rejected operation={s} child_id={s} agent={s} code=override_after_create",
                            .{ operation_id, child.id, message.agent },
                        );
                        return managedAdmissionRejected(
                            alloc,
                            child.id,
                            .override_after_create,
                        );
                    }
                    const phase: child_state.Phase = if (self.isBusyLocked(child.id)) .running else child.phase;
                    const plan = model_contract.plan(request, .{ .kind = .persistent, .phase = phase });
                    if (plan != .reject) if (message.report) |rule| {
                        try registry.setReportRule(child.id, rule);
                        try self.managed.state_store.save(alloc, registry);
                    };
                    switch (plan) {
                        .steer_persistent => {
                            const id = try alloc.dupe(u8, child.id);
                            errdefer alloc.free(id);
                            const work_id = if (child.active) |active_work| active_work.id else "";
                            return .{ .feedback = .{ .child_id = id, .work_id = try alloc.dupe(u8, work_id) } };
                        },
                        .reject => |code| return managedAdmissionRejected(alloc, child.id, refusal.fromReject(code)),
                        .continue_persistent => {},
                        .create_persistent => unreachable,
                    }
                    const started = try registry.startPersistentWork(
                        alloc,
                        message.agent,
                        message.instructions,
                        active,
                    );
                    try self.ensureManagedChildSeed(started.id, defaults, true);
                    var ready = try managedAdmissionReady(alloc, started.id, false);
                    errdefer ready.deinit(alloc);
                    try self.managed.state_store.save(alloc, registry);
                    return ready;
                }
                const child_id = try session_store.generateSessionId(alloc);
                defer alloc.free(child_id);
                registry.appendPersistent(
                    alloc,
                    child_id,
                    message.agent,
                    message.instructions orelse "",
                    active,
                ) catch |err| switch (err) {
                    error.CapacityExceeded => {
                        debug_trace.logf("subagent", "create refused agent={s}: open subagents at the limit", .{message.agent});
                        return managedAdmissionRejected(alloc, null, .{ .host_failure = .subagent_limit });
                    },
                    else => return err,
                };
                try registry.setProfile(alloc, child_id, request.override().profile orelse profiles.main_name);
                if (started_with) |started| if (request.override().profile) |name| try recordStartedWith(alloc, &registry, child_id, name, started);
                if (try child_state.purposeOf(alloc, message.instructions, message.message)) |purpose| {
                    defer alloc.free(purpose);
                    try registry.setPurpose(alloc, child_id, purpose);
                }
                if (message.report) |rule| try registry.setReportRule(child_id, rule);
                try self.ensureManagedChildSeed(child_id, defaults, false);
                debug_trace.logf(
                    "subagent",
                    "child session reserved child_id={s} work_id={s} provider={s} model={s} effort={s} fast_mode={} ultrafast_mode={}",
                    .{ child_id, active.id, @tagName(defaults.provider), defaults.model, defaults.effort.label(), defaults.fast_mode, defaults.ultrafast_mode },
                );
                var ready = try managedAdmissionReady(
                    alloc,
                    registry.children[registry.children.len - 1].id,
                    true,
                );
                errdefer ready.deinit(alloc);
                try self.managed.state_store.save(alloc, registry);
                return ready;
            },
        }
    }

    fn recordStartedWith(alloc: Allocator, registry: *child_state.Registry, child_id: []const u8, profile_name: []const u8, started: started_with_mod.StartedWith) !void {
        const encoded = try started_with_mod.encode(alloc, started);
        defer alloc.free(encoded);
        if (!started_with_mod.fits(encoded)) {
            debug_trace.logf("subagent", "saved profile skipped child={s} profile={s} bytes={d} limit={d}; its profile is read by name", .{ child_id, profile_name, encoded.len, started_with_mod.max_bytes });
            return;
        }
        try registry.setStartedWith(alloc, child_id, started);
    }

    fn ensureManagedChildSeed(
        self: *Runtime,
        child_id: []const u8,
        defaults: Defaults,
        keep_existing: bool,
    ) !void {
        try self.children.setSeed(child_id, .{
            .preferences = .{
                .provider = defaults.provider,
                .model = @constCast(defaults.model),
                .effort = defaults.effort,
                .fast_mode = defaults.fast_mode,
                .ultrafast_mode = defaults.ultrafast_mode,
            },
            .language = defaults.conversation_language,
        }, keep_existing);
    }

    fn managedResultText(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
    ) !?[]u8 {
        const history = self.children.parent.store.childHistory(alloc, child_id) catch return null;
        defer types.freeHistoryTurnSlice(alloc, history);
        const text = assistantTextForWork(history, work_id) orelse return null;
        return @as(?[]u8, try alloc.dupe(u8, text));
    }

    fn overrideMatchesChild(
        self: *Runtime,
        child: child_state.Child,
        override: model_contract.Override,
        resolved_model: ?[]const u8,
    ) !bool {
        if (override.profile) |requested_profile| {
            const current_profile = child.profile orelse profiles.main_name;
            if (!std.mem.eql(u8, requested_profile, current_profile)) return false;
        }
        if (override.model == null and override.effort == null) return true;
        var current = try managed_owner.readChildPreferences(&self.managed, child.id);
        defer current.deinit(self.managed.alloc);
        if (override.model) |requested_model| {
            const effective_model = resolved_model orelse requested_model;
            if (!std.mem.eql(u8, effective_model, current.model)) return false;
        }
        if (override.effort) |requested_effort| {
            if (!requested_effort.eql(current.effort)) return false;
        }
        return true;
    }

    fn encodeManaged(
        self: *Runtime,
        alloc: Allocator,
        result: model_contract.Result,
    ) !ManagedExecutionResult {
        _ = self;
        return .{
            .success = result.ok,
            .pending = result.pending,
            .body = try model_contract.encodeResultAlloc(alloc, result),
        };
    }

    fn refuse(self: *Runtime, alloc: Allocator, why: refusal.Refusal) !ManagedExecutionResult {
        _ = self;
        return .{ .success = false, .body = try why.body(alloc) };
    }
};

fn operationIdAlloc(
    alloc: Allocator,
    invocation_id: []const u8,
    epoch: u64,
) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(invocation_id, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return alloc.print("fxop:2:m:{d}:{s}", .{ epoch, &hex });
}

const HoldError = error{
    OutOfMemory,
    Timeout,
    ReleaseDidNotWake,
    ReleaseBroken,
};

fn heldRunFailed(err: HoldError) error{ProviderFailed} {
    const state = switch (err) {
        error.OutOfMemory => "out of memory",
        error.Timeout => "neither the release nor the cancel came in time",
        error.ReleaseDidNotWake => "the release was set but did not wake the run, so the fixture's release is broken; every later held run fails at once",
        error.ReleaseBroken => "it failed at once, because an earlier held run's release did not wake it (see the first failure)",
    };
    std.debug.print("MailboxFixture: a held run ended without its release or its cancel: {s}\n", .{state});
    return error.ProviderFailed;
}

var release_wake_missed: std.atomic.Value(bool) = .init(false);

fn reportReleaseBroken(held: usize) void {
    std.debug.print("MailboxFixture: the release did not wake {d} held run(s), so the fixture's release is broken; every later held run fails at once\n", .{held});
}

fn holdForTest(go: *std.Io.Event, hold: []const u8) void {
    if (release_wake_missed.load(.seq_cst)) return;
    go.waitTimeout(io_mod.getIo(), test_hold_limit) catch {
        std.debug.print("{s}: the test did not let the held slot go in time\n", .{hold});
    };
}

const FixtureRelease = struct {
    event: std.Io.Event = .unset,
    mutex: std.Io.Mutex = .init,
    holding: std.ArrayList(*worker_runtime.WorkerRuntime) = .empty,
    left: std.Io.Condition = .init,

    fn deinit(self: *FixtureRelease) void {
        self.holding.deinit(std.testing.allocator);
    }

    fn set(self: *FixtureRelease, io: std.Io) void {
        self.event.set(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.holding.items) |worker| {
            worker.worker_mutex.lockUncancelable(io);
            defer worker.worker_mutex.unlock(io);
            worker.worker_cond.broadcast(io);
        }
        const deadline = test_wait_limit.toDeadline(io);
        while (self.holding.items.len > 0) {
            self.left.waitTimeout(io, &self.mutex, deadline) catch {
                if (!release_wake_missed.swap(true, .seq_cst)) reportReleaseBroken(self.holding.items.len);
                return;
            };
        }
    }

    fn reset(self: *FixtureRelease) void {
        self.event.reset();
    }

    fn waitTimeout(self: *FixtureRelease, io: std.Io, timeout: std.Io.Timeout) !void {
        return self.event.waitTimeout(io, timeout);
    }

    fn awaitOrCancel(self: *FixtureRelease, worker: *worker_runtime.WorkerRuntime, cancel: *const std.atomic.Value(bool)) HoldError!void {
        if (release_wake_missed.load(.seq_cst)) return error.ReleaseBroken;
        const io = io_mod.getIo();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            try self.holding.append(std.testing.allocator, worker);
        }
        defer {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            for (self.holding.items, 0..) |held, index| if (held == worker) {
                _ = self.holding.swapRemove(index);
                break;
            };
            self.left.broadcast(io);
        }
        const deadline = test_hold_limit.toDeadline(io);
        worker.worker_mutex.lockUncancelable(io);
        defer worker.worker_mutex.unlock(io);
        while (!self.event.isSet() and !cancel.load(.seq_cst)) {
            worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch {
                if (!self.event.isSet()) return error.Timeout;
                release_wake_missed.store(true, .seq_cst);
                return error.ReleaseDidNotWake;
            };
        }
    }
};

const MailboxFixture = struct {
    hold: bool = false,
    steerable: bool = false,
    fail_first: bool = false,
    refuses_for_restart: bool = false,
    refuses_once_cancelled: bool = false,
    refusing: std.Io.Event = .unset,
    refused_after_cancel: std.atomic.Value(bool) = .init(false),
    start_fails: bool = false,
    start_failing: std.Io.Event = .unset,
    linger: bool = false,
    linger_timed_out: std.atomic.Value(bool) = .init(false),
    empty_reply: bool = false,
    refuse_reports: bool = false,
    asks: enum { nothing, permission, question, parent_approval } = .nothing,
    approval_answered: std.Io.Event = .unset,
    approval_answered_cancelled: std.atomic.Value(bool) = .init(false),
    hosted: ?*worker_runtime.WorkerRuntime = null,
    restart_phase: ?*worker_runtime.RestartPhase = null,
    yield_after_next_ask: std.atomic.Value(bool) = .init(false),
    bind_fails: std.atomic.Value(bool) = .init(false),
    bind_honors_cancel: bool = false,
    release: FixtureRelease = .{},
    runs: std.atomic.Value(usize) = .init(0),
    runs_mutex: std.Io.Mutex = .init,
    runs_changed: std.Io.Condition = .init,
    cancelled_at_start: std.atomic.Value(usize) = .init(0),
    begun: std.atomic.Value(usize) = .init(0),
    mutex: std.Io.Mutex = .init,
    began_contents: std.ArrayList([]u8) = .empty,
    began_continues_yielded: std.ArrayList(bool) = .empty,
    reports: std.ArrayList([]u8) = .empty,
    ends: std.ArrayList(child_state.EndFacts) = .empty,
    idles: std.ArrayList(bool) = .empty,
    worker: ?*worker_runtime.WorkerRuntime = null,

    fn deinit(self: *MailboxFixture) void {
        for (self.began_contents.items) |content| std.testing.allocator.free(content);
        self.began_contents.deinit(std.testing.allocator);
        self.began_continues_yielded.deinit(std.testing.allocator);
        for (self.reports.items) |line| std.testing.allocator.free(line);
        self.reports.deinit(std.testing.allocator);
        self.ends.deinit(std.testing.allocator);
        self.idles.deinit(std.testing.allocator);
        self.release.deinit();
    }

    fn noteRun(self: *MailboxFixture) usize {
        const io = io_mod.getIo();
        self.runs_mutex.lockUncancelable(io);
        defer self.runs_mutex.unlock(io);
        const number = self.runs.fetchAdd(1, .seq_cst) + 1;
        self.runs_changed.broadcast(io);
        return number;
    }

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn restartWaits(raw: ?*anyopaque) bool {
        const self: *MailboxFixture = @ptrCast(@alignCast(raw.?));
        const phase = self.restart_phase orelse return false;
        const waits = phase.waits();
        if (self.yield_after_next_ask.swap(false, .seq_cst)) {
            phase.ask();
            if (self.hosted) |hosted| hosted.noteRestartAsked();
        }
        return waits;
    }

    fn bind(raw: ?*anyopaque, turn: *execution.TurnContext, cancel: *std.atomic.Value(bool)) execution.ServiceError!void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (self.bind_honors_cancel and cancel.load(.seq_cst)) return error.Cancelled;
        if (self.bind_fails.load(.seq_cst)) return error.ProviderFailed;
        turn.hosted_worker = self.hosted orelse return error.ProviderFailed;
    }

    fn ask(self: *MailboxFixture, turn: *execution.TurnContext, content: []const u8, cancel: *std.atomic.Value(bool)) void {
        const alloc = std.testing.allocator;
        const worker = turn.workerRuntime();
        if (!std.mem.startsWith(u8, content, "ask")) return;
        switch (self.asks) {
            .nothing => {},
            .parent_approval => {
                var response = turn.permissionPrompter().request(alloc, .{ .label = "Run it?" }, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, null, null) catch return;
                response.deinit();
                self.approval_answered_cancelled.store(cancel.load(.seq_cst), .seq_cst);
                self.approval_answered.set(io_mod.getIo());
            },
            .permission => {
                var response = worker.requestPermissionBlocking(alloc, .{ .label = "Run it?" }) catch return;
                response.deinit();
            },
            .question => {
                const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
                const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &options }};
                const answers = worker.requestQuestionBatchAnswerBlocking(alloc, &entries) catch return;
                for (answers orelse return) |answer| alloc.free(answer);
                alloc.free(answers.?);
            },
        }
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (fixture_run_hook) |hook| hook();
        if (cancel.load(.seq_cst)) _ = self.cancelled_at_start.fetchAdd(1, .seq_cst);
        if (turn.isHosted() and !turn.hostedTurnBegins()) return error.Cancelled;
        if (self.refuses_for_restart) {
            if (self.refuses_once_cancelled) {
                self.refusing.set(io_mod.getIo());
                _ = turn.workerRuntime().waitForPostOrNudgeTimeout(test_hold_limit);
                self.refused_after_cancel.store(cancel.load(.seq_cst), .seq_cst);
            }
            return error.ReceiverRestarting;
        }
        if (self.start_fails) {
            self.start_failing.set(io_mod.getIo());
            _ = turn.workerRuntime().waitForPostOrNudgeTimeout(test_hold_limit);
            return error.ProviderFailed;
        }
        if (turn.isHosted()) turn.hostedTurnTaken();
        const worker = turn.workerRuntime();
        const turn_id = self.runs.load(.seq_cst) + 1;
        const processing = worker.beginDirectProcessing(turn_id);
        defer if (processing) worker.finishProcessing();
        if (processing) {
            _ = self.begun.fetchAdd(1, .seq_cst);
            self.noteBegan(message.content, message.continues_yielded);
        }
        if (processing and !self.steerable) {
            var boundary = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer boundary.deinit();
            _ = worker.takeSteeringBoundaryInto(std.testing.allocator, boundary.allocator(), turn_id, .finalizing) catch return error.ProviderFailed;
        }
        const run_number = self.noteRun();
        self.ask(turn, message.content, cancel);
        if (self.hold) self.release.awaitOrCancel(worker, cancel) catch |err| return heldRunFailed(err);
        if (self.linger and cancel.load(.seq_cst)) {
            self.release.waitTimeout(io_mod.getIo(), test_hold_limit) catch {
                self.linger_timed_out.store(true, .seq_cst);
                return error.ProviderFailed;
            };
        }
        if (cancel.load(.seq_cst)) return error.Cancelled;
        if (self.fail_first and run_number == 1) return error.ProviderFailed;
        if (turn.isHosted()) return .completed;
        const reply = if (self.empty_reply)
            std.testing.allocator.dupe(u8, "") catch return error.ProviderFailed
        else
            std.testing.allocator.print("DONE {s}", .{message.content}) catch return error.ProviderFailed;
        defer std.testing.allocator.free(reply);
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = if (message.continues_yielded) @constCast("work") else message.content },
            .assistant = reply,
        } }) catch return error.ProviderFailed;
        return .completed;
    }

    fn noteBegan(self: *MailboxFixture, content: []const u8, continues_yielded: bool) void {
        const copy = std.testing.allocator.dupe(u8, content) catch return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.began_contents.append(std.testing.allocator, copy) catch {
            std.testing.allocator.free(copy);
            return;
        };
        self.began_continues_yielded.append(std.testing.allocator, continues_yielded) catch @panic("test fixture out of memory");
    }

    fn post(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        const report = switch (delivery) {
            .report => |value| value,
            .message => return,
        };
        if (self.refuse_reports) return error.AgentGone;
        const line = if (report.dropped > 0)
            try std.testing.allocator.print("{s} {s} {s} {s} {s} dropped={d}", .{ report.agent, report.call_id, report.work_id, @tagName(report.outcome), report.output, report.dropped })
        else
            try std.testing.allocator.print("{s} {s} {s} {s} {s}", .{ report.agent, report.call_id, report.work_id, @tagName(report.outcome), report.output });
        errdefer std.testing.allocator.free(line);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.ends.ensureUnusedCapacity(std.testing.allocator, 1);
        try self.idles.ensureUnusedCapacity(std.testing.allocator, 1);
        try self.reports.append(std.testing.allocator, line);
        self.ends.appendAssumeCapacity(report.end);
        self.idles.appendAssumeCapacity(report.idle);
        if (self.worker) |worker| {
            worker.postMail(std.testing.allocator, .{
                .prompt = try std.testing.allocator.dupe(u8, line),
                .images = &.{},
                .model = &.{},
                .api_key = &.{},
                .permission_mode = .ask,
                .history = &.{},
                .grants = &.{},
                .author = .child,
            }) catch return error.AgentGone;
        }
    }

    fn reportCount(self: *MailboxFixture) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.reports.items.len;
    }
};

fn hostedMailboxRuntime(alloc: Allocator, fixture: *MailboxFixture, parent: *child_state.TestParent) !*Runtime {
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = fixture, .bind_fn = MailboxFixture.bind, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    runtime.report_sink = .{ .context = fixture, .post_fn = MailboxFixture.post };
    return runtime;
}

fn mailboxRuntime(alloc: Allocator, fixture: *MailboxFixture, parent: *child_state.TestParent) !*Runtime {
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = fixture, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    runtime.report_sink = .{ .context = fixture, .post_fn = MailboxFixture.post };
    return runtime;
}

fn callTool(runtime: *Runtime, arena: Allocator, input: model_contract.RequestInput, invocation_id: []const u8, worker: ?*worker_runtime.WorkerRuntime) ![]const u8 {
    return (try callToolResult(runtime, arena, input, invocation_id, worker)).body;
}

fn callToolResult(runtime: *Runtime, arena: Allocator, input: model_contract.RequestInput, invocation_id: []const u8, worker: ?*worker_runtime.WorkerRuntime) !ManagedExecutionResult {
    var request = try model_contract.validateRequest(std.testing.allocator, input);
    defer request.deinit(std.testing.allocator);
    return runtime.executeManaged(arena, &request, .{
        .caller_id = runtime.root_id,
        .invocation_id = invocation_id,
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .caller_worker = worker,
    });
}

fn nudgedWaitResult(restarting: bool) []const u8 {
    return if (restarting)
        "An upgrade restart ended this wait early. If fx restarts now, subagents pause and resume after it; if the restart is put off, they keep working. Their reports still arrive either way; wait again to read them."
    else
        "A subagent's turn ended without a report. Call status to see where things stand, or wait again.";
}

fn waitForRuns(fixture: *MailboxFixture, count: usize) !void {
    const io = io_mod.getIo();
    const deadline = test_wait_limit.toDeadline(io);
    fixture.runs_mutex.lockUncancelable(io);
    defer fixture.runs_mutex.unlock(io);
    while (fixture.runs.load(.seq_cst) < count) {
        fixture.runs_changed.waitTimeout(io, &fixture.runs_mutex, deadline) catch {
            std.debug.print("waitForRuns: {d} runs did not start in time\n", .{count});
            return error.Timeout;
        };
    }
}

pub const test_wait_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

const test_hold_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

const TestThread = struct {
    thread: ?std.Thread,
    release: Release,

    const Release = struct {
        context: *anyopaque = undefined,
        run: *const fn (*anyopaque) void = noRelease,

        const none: Release = .{};

        fn noRelease(_: *anyopaque) void {}

        fn call(comptime release: fn () void) Release {
            return .{ .run = struct {
                fn run(_: *anyopaque) void {
                    release();
                }
            }.run };
        }

        fn with(context: anytype, comptime release: fn (@TypeOf(context)) void) Release {
            return .{ .context = @ptrCast(@constCast(context)), .run = struct {
                fn run(raw: *anyopaque) void {
                    release(@ptrCast(@alignCast(raw)));
                }
            }.run };
        }

        fn event(go: *std.Io.Event) Release {
            return with(go, setEvent);
        }

        fn setEvent(go: *std.Io.Event) void {
            go.set(io_mod.getIo());
        }
    };

    fn start(release: Release, comptime function: anytype, args: anytype) std.Thread.SpawnError!TestThread {
        return .{ .thread = try std.Thread.spawn(.{}, function, args), .release = release };
    }

    fn join(self: *TestThread) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn end(self: *TestThread) void {
        if (self.thread == null) return;
        self.release.run(self.release.context);
        self.join();
    }
};

const StartWaitSeen = struct {
    waited_ms: i64 = 0,
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn answer(self: *const StartWaitSeen) []const u8 {
        return self.buf[0..self.len];
    }
};

fn reviewerId(runtime: *Runtime, arena: Allocator) ![]const u8 {
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(arena);
    return try arena.dupe(u8, registry.findPersistent("reviewer").?.id);
}

const CloseHold = struct {
    var settles = std.atomic.Value(u32).init(0);
    var reached: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm(write_error: ?anyerror) void {
        settles.store(0, .seq_cst);
        reached = .unset;
        go = .unset;
        close_test_controls.test_write_error = write_error;
        close_test_controls.test_hold = hold;
    }

    fn disarm() void {
        close_test_controls.test_hold = null;
        close_test_controls.test_write_error = null;
        go.set(io_mod.getIo());
    }

    fn hold(_: []const u8) void {
        if (settles.fetchAdd(1, .seq_cst) != 0) return;
        reached.set(io_mod.getIo());
        go.waitUncancelable(io_mod.getIo());
    }
};

const ClosingSubagent = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    fixture: MailboxFixture,
    runtime: *Runtime,
    child_id: []const u8,
    abandoned: bool = false,

    fn init(self: *ClosingSubagent, alloc: Allocator, write_error: ?anyerror) !void {
        self.* = .{ .arena_state = .init(alloc), .parent = undefined, .fixture = .{ .hold = true }, .runtime = undefined, .child_id = undefined };
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        const arena = self.arena_state.allocator();
        _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        try waitForRuns(&self.fixture, 1);
        self.child_id = try reviewerId(self.runtime, arena);
        CloseHold.arm(write_error);
        errdefer CloseHold.disarm();
        _ = try callTool(self.runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-2", null);
        if (!testing_event.setInTime(&CloseHold.reached)) return error.Timeout;
    }

    fn deinit(self: *ClosingSubagent) void {
        CloseHold.disarm();
        if (!self.abandoned) {
            self.runtime.deinit();
            self.fixture.deinit();
            self.parent.deinit();
        }
        self.arena_state.deinit();
    }

    fn letCloseGo(self: *ClosingSubagent) !void {
        CloseHold.go.set(io_mod.getIo());
        try waitUntilClosed(self.runtime, self.child_id);
    }
};

const MessageToClosing = struct {
    runtime: *Runtime,
    answer: ?[]u8 = null,
    returned: std.Io.Event = .unset,

    fn run(self: *MessageToClosing) void {
        defer self.returned.set(io_mod.getIo());
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const body = callTool(self.runtime, arena_state.allocator(), .{ .message = .{ .agent = "reviewer", .message = "after the close" } }, "call-3", null) catch |err| {
            self.answer = std.testing.allocator.print("error {s}", .{@errorName(err)}) catch null;
            return;
        };
        self.answer = std.testing.allocator.dupe(u8, body) catch null;
    }
};

const FaultAllocator = struct {
    backing: Allocator,
    thread: std.Thread.Id,
    len: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    count: usize = 0,
    fired: bool = false,

    fn allocator(self: *FaultAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FaultAllocator = @ptrCast(@alignCast(raw));
        if (std.Thread.getCurrentId() == self.thread and (self.len == 0 or len == self.len)) {
            const index = self.count;
            self.count += 1;
            if (index == self.fail_at) {
                self.fired = true;
                return null;
            }
        }
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FaultAllocator = @ptrCast(@alignCast(raw));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

const FaultedHost = struct {
    runtime: ?*Runtime,
    fault: FaultAllocator,

    fn install(self: *FaultedHost, runtime: *Runtime) void {
        self.* = .{
            .runtime = runtime,
            .fault = .{ .backing = std.testing.allocator, .thread = std.Thread.getCurrentId() },
        };
        runtime.alloc = self.fault.allocator();
        runtime.managed.alloc = self.fault.allocator();
    }

    fn installChildren(self: *FaultedHost, runtime: *Runtime) void {
        self.* = .{
            .runtime = runtime,
            .fault = .{ .backing = std.testing.allocator, .thread = std.Thread.getCurrentId() },
        };
        runtime.children.alloc = self.fault.allocator();
    }

    fn arm(self: *FaultedHost, fail_at: usize) void {
        self.fault.count = 0;
        self.fault.fired = false;
        self.fault.fail_at = fail_at;
    }

    fn disarm(self: *FaultedHost) void {
        self.fault.fail_at = std.math.maxInt(usize);
    }

    fn deinit(self: *FaultedHost) void {
        if (self.runtime) |runtime| runtime.deinit();
        self.runtime = null;
    }
};

const PublishHold = struct {
    var holds = std.atomic.Value(u32).init(0);
    var reached: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm() void {
        holds.store(0, .seq_cst);
        reached = .unset;
        go = .unset;
        publish_test_controls.test_hold = hold;
    }

    fn release() void {
        go.set(io_mod.getIo());
    }

    fn clear() void {
        publish_test_controls.test_hold = null;
    }

    fn hold(_: []const u8) void {
        if (holds.fetchAdd(1, .seq_cst) != 0) return;
        reached.set(io_mod.getIo());
        holdForTest(&go, "PublishHold");
    }
};

const EndedSubagent = struct {
    alloc: Allocator,
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted_worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    child_id: []const u8,

    fn init(self: *EndedSubagent, alloc: Allocator, next_waits: bool, hosted: bool) !void {
        self.* = .{
            .alloc = alloc,
            .arena_state = .init(alloc),
            .parent = undefined,
            .hosted_worker = .{},
            .fixture = .{ .hold = next_waits, .hosted = if (hosted) &self.hosted_worker else null },
            .runtime = undefined,
            .child_id = undefined,
        };
        errdefer self.arena_state.deinit();
        errdefer self.hosted_worker.deinit(alloc);
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        PublishHold.arm();
        errdefer PublishHold.clear();
        self.runtime = if (hosted)
            try hostedMailboxRuntime(alloc, &self.fixture, &self.parent)
        else
            try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        errdefer PublishHold.release();
        const arena = self.arena_state.allocator();
        _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        if (next_waits) {
            try waitForRuns(&self.fixture, 1);
            _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
            self.fixture.release.set(io_mod.getIo());
        }
        if (!testing_event.setInTime(&PublishHold.reached)) return error.Timeout;
        self.child_id = try reviewerId(self.runtime, arena);
        if (!next_waits) try waitUntilQuiet(self.runtime);
    }

    fn deinit(self: *EndedSubagent) void {
        PublishHold.release();
        self.runtime.deinit();
        PublishHold.clear();
        self.fixture.deinit();
        self.hosted_worker.deinit(self.alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn registryHolds(self: *EndedSubagent) !bool {
        var registry = try self.runtime.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        return registry.findById(self.child_id) != null;
    }
};

const HandOffSink = struct {
    worker: *worker_runtime.WorkerRuntime,
    held: std.atomic.Value(bool) = .init(false),
    posted: std.Io.Event = .unset,

    fn post(raw: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {
        const self: *HandOffSink = @ptrCast(@alignCast(raw.?));
        self.held.store(true, .seq_cst);
        self.posted.set(io_mod.getIo());
    }

    fn waiting(raw: ?*anyopaque, _: *Runtime) bool {
        const self: *HandOffSink = @ptrCast(@alignCast(raw.?));
        return self.held.load(.seq_cst);
    }

    fn handOver(self: *HandOffSink, delay_ms: u64, drop: bool) void {
        io_mod.sleep(delay_ms * std.time.ns_per_ms);
        defer self.held.store(false, .seq_cst);
        if (drop) return;
        const text = std.testing.allocator.dupe(u8, "reviewer report") catch return;
        self.worker.postMail(std.testing.allocator, .{
            .prompt = text,
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = .auto,
            .history = &.{},
            .grants = &.{},
            .author = .child,
            .mail = .report,
        }) catch std.testing.allocator.free(text);
    }
};

const SettleGap = struct {
    var entered: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm() void {
        entered = .unset;
        go = .unset;
        end_test_controls.test_settle_hold = hold;
    }

    fn disarm() void {
        end_test_controls.test_settle_hold = null;
    }

    fn armInSettle() void {
        entered = .unset;
        go = .unset;
        end_test_controls.test_in_settle_hold = hold;
    }

    fn disarmInSettle() void {
        end_test_controls.test_in_settle_hold = null;
    }

    fn hold(_: []const u8) void {
        entered.set(io_mod.getIo());
        go.waitUncancelable(io_mod.getIo());
    }
};

const GapTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init(self: *GapTrace, alloc: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        defer alloc.free(root);
        self.path = try std.Io.Dir.path.join(alloc, &.{ root, "gap.log" });
        errdefer alloc.free(self.path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, self.path, "mailbox");
    }

    fn deinit(self: *GapTrace, alloc: Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }

    fn has(self: *const GapTrace, needle: []const u8) bool {
        var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{}) catch return false;
        defer file.close(io_mod.getIo());
        var buf: [64 * 1024]u8 = undefined;
        const n = file.readPositionalAll(io_mod.getIo(), &buf, 0) catch return false;
        return std.mem.find(u8, buf[0..n], needle) != null;
    }
};

const GapFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    armed: bool,

    const Options = struct {
        hold: bool = false,
        refuse_reports: bool = false,
        armed: bool = true,
    };

    fn init(self: *GapFixture, options: Options) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.worker = .{};
        errdefer self.worker.deinit(alloc);
        self.fixture = .{ .hold = options.hold, .worker = &self.worker, .refuse_reports = options.refuse_reports };
        errdefer self.fixture.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        self.armed = false;
        if (options.armed) self.arm();
    }

    fn deinit(self: *GapFixture) void {
        const alloc = std.testing.allocator;
        SettleGap.go.set(io_mod.getIo());
        if (self.armed) SettleGap.disarm();
        self.runtime.deinit();
        self.fixture.deinit();
        self.worker.deinit(alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arm(self: *GapFixture) void {
        SettleGap.arm();
        self.armed = true;
    }

    fn arena(self: *GapFixture) Allocator {
        return self.arena_state.allocator();
    }

    fn call(self: *GapFixture, input: model_contract.RequestInput, invocation_id: []const u8) ![]const u8 {
        return callTool(self.runtime, self.arena(), input, invocation_id, null);
    }

    fn finishFirstWork(self: *GapFixture) ![]const u8 {
        _ = try self.call(.{ .message = .{ .agent = "reviewer", .message = "go" } }, "call-1");
        try waitUntilQuiet(self.runtime);
        const first = self.worker.takeQueuedPrompt(std.testing.allocator).?;
        worker_runtime.freeQueuedPrompt(std.testing.allocator, first);
        return reviewerId(self.runtime, self.arena());
    }

    const BeganTurn = struct { child_id: []const u8, turn: []u8 };

    fn beginTurnWhileFirstWorkRuns(self: *GapFixture) !BeganTurn {
        _ = try self.call(.{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1");
        try waitForRuns(&self.fixture, 1);
        const child_id = try reviewerId(self.runtime, self.arena());
        const turn = self.runtime.beginTurnWork(std.testing.allocator, child_id, .user, null).?;
        return .{ .child_id = child_id, .turn = turn };
    }
};

const WaitBlocking = struct {
    var blocked: std.Io.Event = .unset;

    fn arm() void {
        blocked = .unset;
        end_test_controls.test_wait_blocking = note;
    }

    fn disarm() void {
        end_test_controls.test_wait_blocking = null;
    }

    fn note() void {
        blocked.set(io_mod.getIo());
    }
};

const GapWait = struct {
    runtime: *Runtime,
    worker: *worker_runtime.WorkerRuntime,
    child_id: ?[]const u8 = null,
    listed_at_return: bool = false,
    body: ?[]u8 = null,
    done: std.Io.Event = .unset,
    thread: std.Thread = undefined,

    fn run(self: *GapWait) void {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        if (callTool(self.runtime, arena_state.allocator(), .wait, "gap-wait", self.worker)) |text| {
            self.body = std.testing.allocator.dupe(u8, text) catch null;
        } else |_| {}
        if (self.child_id) |id| self.listed_at_return = registryLists(self.runtime, id);
        self.done.set(io_mod.getIo());
    }

    fn start(self: *GapWait) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn startBlocked(self: *GapWait) !void {
        WaitBlocking.arm();
        errdefer WaitBlocking.disarm();
        try self.start();
        WaitBlocking.blocked.waitTimeout(io_mod.getIo(), test_wait_limit) catch {
            self.worker.requestCancel();
            self.thread.join();
            WaitBlocking.disarm();
            std.debug.print("wait never blocked\n", .{});
            return error.WaitNeverBlocked;
        };
        WaitBlocking.disarm();
    }

    fn finish(self: *GapWait) ![]u8 {
        self.done.waitTimeout(io_mod.getIo(), test_wait_limit) catch {
            self.worker.requestCancel();
            self.thread.join();
            std.debug.print("wait stayed blocked after the end settled\n", .{});
            return error.WaitBlockedWhileNothingWorks;
        };
        self.thread.join();
        return self.body orelse error.WaitFailed;
    }
};

fn registryLists(runtime: *Runtime, child_id: []const u8) bool {
    var registry = runtime.managed.state_store.load(std.testing.allocator) catch return true;
    defer registry.deinit(std.testing.allocator);
    return registry.findById(child_id) != null;
}

fn waitRanOut(comptime err: anytype, state: []const u8) @TypeOf(err) {
    std.debug.print("{s}: no signal said that {s} within test_wait_limit\n", .{ @errorName(err), state });
    return err;
}

pub fn waitUntilQuiet(runtime: *Runtime) !void {
    runtime.waitQuiet(test_wait_limit) catch |err| {
        std.debug.print("the subagent host did not go quiet in time\n", .{});
        return err;
    };
}

fn waitUntilClosed(runtime: *Runtime, child_id: []const u8) !void {
    const store = runtime.managed.state_store;
    const deadline = test_wait_limit.toDeadline(io_mod.getIo());
    var lock = store.acquireLock();
    defer lock.release();
    while (true) {
        var registry = try store.load(std.testing.allocator);
        const held = registry.findById(child_id) != null;
        registry.deinit(std.testing.allocator);
        if (!held) return;
        store.waitForChange(deadline) catch return waitRanOut(error.RegistryNeverDroppedTheChild, "the registry dropped the child");
    }
}

const HostedAskHost = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,

    fn init(self: *HostedAskHost, asks: @FieldType(MailboxFixture, "asks")) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.hosted = .{};
        errdefer self.hosted.deinit(alloc);
        self.fixture = .{ .asks = asks, .hosted = &self.hosted };
        errdefer self.fixture.deinit();
        self.runtime = try hostedMailboxRuntime(alloc, &self.fixture, &self.parent);
    }

    fn arena(self: *HostedAskHost) Allocator {
        return self.arena_state.allocator();
    }

    fn deinit(self: *HostedAskHost) void {
        self.hosted.requestStop();
        self.runtime.deinit();
        self.fixture.deinit();
        self.hosted.deinit(std.testing.allocator);
        self.parent.deinit();
        self.arena_state.deinit();
    }
};

fn formatFailedResult(alloc: Allocator, failure: ?[]const u8, partial: ?[]const u8) ![]u8 {
    const reason = failure orelse "failure reason unavailable";
    const text = partial orelse "";
    return alloc.print("Subagent failed: {s}. Earlier tool calls may have completed; their effects are not rolled back.{s}{s}", .{
        reason,
        if (text.len > 0) "\n\nPartial result:\n" else "",
        text,
    });
}

const start_wait_recheck_ms = 50;

const HeldContinue = struct {
    child_id: []u8,
    old_work_id: []u8,
    work_id: []u8,

    fn deinit(self: *HeldContinue, alloc: Allocator) void {
        alloc.free(self.child_id);
        alloc.free(self.old_work_id);
        alloc.free(self.work_id);
    }
};

const Closing = struct {
    id: []u8,
    settling: bool = false,
    nudge_after: bool = false,
};

const close_work_prefix = "fxclose:";

const StartWait = struct {
    child_id: []const u8,
    closed: bool = false,
};
const sent_result_bytes = 256 + domain.max_agent_name_bytes;

fn sentResult(buf: []u8, agent: []const u8, owner_has_parent: bool) []const u8 {
    if (owner_has_parent) return std.mem.print(buf, "Sent to {s}, which works on it now. Its report arrives on its own when the work ends; keep working or end your turn.", .{agent}) catch "Sent.";
    return std.mem.print(buf, "Sent to {s}, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report starts your next turn when the work ends.", .{agent}) catch "Sent.";
}

const start_failed_result_bytes = 512 + domain.max_agent_name_bytes;

fn startCauseText(name: []const u8) []const u8 {
    const causes = [_]struct { []const u8, []const u8 }{
        .{ @errorName(error.ThreadSpawnFailed), "fx could not start a thread for it" },
        .{ @errorName(error.OutOfMemory), "fx ran out of memory" },
        .{ @errorName(error.OwnerClosed), "fx is closing" },
        .{ @errorName(error.ChildBusy), "its record still holds an earlier work" },
        .{ @errorName(error.ReceiverRestarting), "fx is restarting for an upgrade" },
    };
    for (causes) |cause| if (std.mem.eql(u8, name, cause[0])) return cause[1];
    return name;
}

fn endWithUnrun(end: child_state.EndFacts, messages: usize) child_state.EndFacts {
    var with = end;
    with.unrun_messages = messages;
    return with;
}

fn startFailedResult(buf: []u8, agent: []const u8, cause: []const u8) []const u8 {
    return std.mem.print(buf, "{s} did not start: {s}. Your message did not run. {s} is idle, so send the message again if it is still needed.", .{ agent, cause, agent }) catch "The subagent did not start, and your message did not run. It is idle, so send the message again if it is still needed.";
}

const start_failed_stuck_fallback = "The subagent did not start, and your message did not run. It refuses messages until fx restarts, and a close of it cannot be saved either. Send the work to a subagent with another name, and tell the user that the subagent needs an fx restart.";

fn startFailedStuckResult(buf: []u8, agent: []const u8, cause: []const u8) []const u8 {
    return std.mem.print(buf, "{s} did not start: {s}. Your message did not run, and fx could not reset {s}: it refuses messages until fx restarts, and a close of it cannot be saved either. Send the work to a subagent with another name, and tell the user that {s} needs an fx restart.", .{ agent, cause, agent, agent }) catch start_failed_stuck_fallback;
}

fn startFailedReport(a: Allocator, cause: []const u8, messages: usize, held: bool) ![]const u8 {
    if (messages == 0) {
        if (held) return a.print("The subagent could not continue the turn that the upgrade restart stopped: {s}. Call status before you send it a message to go on.", .{cause});
        return a.print("The subagent could not continue the turn that the upgrade restart stopped: {s}. Send it a message to go on.", .{cause});
    }
    if (messages > 1) {
        if (held) return a.print("The subagent could not start the work your {d} messages made: {s}. They never ran. Call status before you send them again.", .{ messages, cause });
        return a.print("The subagent could not start the work your {d} messages made: {s}. They never ran. Send them again if they are still needed.", .{ messages, cause });
    }
    if (held) return a.print("The subagent could not start the work your message made: {s}. It never ran. Call status before you send the message again.", .{cause});
    return a.print("The subagent could not start the work your message made: {s}. It never ran. Send the message again if it is still needed.", .{cause});
}

const start_failed_report_fallback = "The subagent could not start the work you sent it. It never ran. Call status before you send it again.";

const max_unread_notices = 5;

fn namedUnreadCount(count: usize) usize {
    return if (count <= max_unread_notices) count else max_unread_notices - 1;
}

fn unreadRestNotice(alloc: Allocator, count: usize) Allocator.Error![]u8 {
    return alloc.print("fx can't read what this session's log saved for {d} more of its subagents, so it left them out too. Their own logs are still saved.", .{count});
}

fn unreadNotice(alloc: Allocator, child: child_state.Unread) Allocator.Error![]u8 {
    if (child.agent) |name| return alloc.print("fx can't read what this session's log saved for its subagent {s} ({s}), so it left that subagent out. That subagent's own log is still saved.", .{ name, child.id });
    return alloc.print("fx can't read what this session's log saved for one of its subagents ({s}), so it left that subagent out. That subagent's own log is still saved.", .{child.id});
}

const IdleFacts = struct {
    leftovers: bool = false,
    user_closed: bool = false,
    closing: bool = false,
    waiting: bool = false,
    turn_waiting: bool = false,
    open: bool = false,
    unusable: bool = false,
    holds_work: bool = false,

    fn idle(self: IdleFacts) bool {
        return self.open and !self.leftovers and !self.user_closed and !self.closing and !self.waiting and !self.turn_waiting and !self.unusable and !self.holds_work;
    }
};

const IdleEntry = struct {
    name: []const u8,
    purpose: ?[]const u8 = null,
};

const manage_guidance =
    "Give related work to the one whose context fits instead of a new name. Keep or close each as its work requires, and ask the user when you cannot tell.";

fn startedResult(alloc: Allocator, sent: []const u8, agent: []const u8, user_closed: bool, idle: []const IdleEntry) ![]const u8 {
    if (!user_closed and idle.len == 0) return alloc.dupe(u8, sent);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeStarted(&out.writer, sent, agent, user_closed, idle) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeStarted(writer: *std.Io.Writer, sent: []const u8, agent: []const u8, user_closed: bool, idle: []const IdleEntry) std.Io.Writer.Error!void {
    if (user_closed) {
        try writer.print("{s} The user closed the earlier {s}, so this one starts with no history.", .{ sent, agent });
    } else {
        try writer.print("{s} {s} is new and starts with no history.", .{ sent, agent });
    }
    if (idle.len == 0) return;
    try writer.writeAll(" Idle subagents, each with its own context:");
    const named = @min(idle.len, Runtime.max_named_idle);
    for (idle[0..named]) |entry| {
        try writer.print("\n- {s}", .{entry.name});
        if (entry.purpose) |purpose| try writer.print(": {s}", .{purpose});
    }
    if (idle.len > named) try writer.print("\n- and {d} more", .{idle.len - named});
    try writer.print("\n{s}", .{manage_guidance});
}

const TeamRow = struct {
    name: []const u8,
    state: []const u8,
    outcome: ?[]const u8 = null,
    purpose: ?[]const u8 = null,
};

const team_head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
const team_guidance =
    "Manage them with judgment, as a lead manages a team: give related work to an idle one that already has the context, keep one while related work is likely to follow, and close one whose work is done when nothing ahead needs its context. When you cannot tell which ones the user still needs, ask the user at a natural point, such as when your list grows or the task ends, with your suggestion for each. Do not close one only to shorten this list.";

fn teamNoteText(alloc: Allocator, rows: []const TeamRow, max_listed: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeTeam(&out.writer, rows, max_listed) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeTeam(writer: *std.Io.Writer, rows: []const TeamRow, max_listed: usize) std.Io.Writer.Error!void {
    try writer.writeAll(team_head);
    const listed = @min(rows.len, max_listed);
    for (rows[0..listed]) |row| {
        try writer.print("\n- {s}: {s}", .{ row.name, row.state });
        if (row.outcome) |outcome| try writer.print(", last work {s}", .{outcome});
        try writer.writeByte('.');
        if (row.purpose) |purpose| try writer.print(" For: {s}", .{purpose});
    }
    if (rows.len > listed) try writer.print("\n- and {d} more; status lists every one.", .{rows.len - listed});
    try writer.print("\n{s}", .{team_guidance});
}

fn capacityResult(buf: []u8, agent: []const u8) []const u8 {
    return std.mem.print(buf, "{s} already has {d} unread messages from you. Its next step reads them; send this one again after that, or wait for its report.", .{ agent, managed_owner.max_unread_feedback }) catch "The subagent already has too many unread messages from you.";
}

fn queuedResult(buf: []u8, agent: []const u8) []const u8 {
    return std.mem.print(buf, "{s} is busy, so the message waits and starts its next turn. Its report arrives on its own.", .{agent}) catch "Queued.";
}

fn cancelledSentence(cause: ?child_state.Cause) []const u8 {
    const known = cause orelse return "Its turn was cancelled before it finished.";
    return switch (known) {
        .user_stop => "The user stopped its turn before it finished.",
        .fx_quit => "fx quit before it finished.",
        .user_close => "The user closed it before it finished. A later message to its name starts a new one.",
    };
}

fn withPartial(a: Allocator, note: []const u8, partial: ?[]const u8) ![]const u8 {
    const text = partial orelse return note;
    return a.print("{s}\n\nWhat it had written:\n{s}", .{ note, text });
}

const lost_result = "fx stopped before this message reached the subagent, so it never ran. Send it again if it is still needed.";

fn managedAdmissionReady(
    alloc: Allocator,
    child_id: []const u8,
    created: bool,
) !Runtime.ManagedAdmission {
    return .{ .ready = .{ .child_id = try alloc.dupe(u8, child_id), .created = created } };
}

fn managedAdmissionRejected(
    alloc: Allocator,
    child_id: ?[]const u8,
    why: refusal.Refusal,
) !Runtime.ManagedAdmission {
    return .{ .rejected = .{
        .child_id = if (child_id) |value| try alloc.dupe(u8, value) else null,
        .refusal = why,
    } };
}

fn makeManagedWork(
    alloc: Allocator,
    operation_id: []const u8,
    request_fingerprint: [32]u8,
    request: model_contract.Request,
    options: ExecuteOptions,
) !child_state.ActiveWork {
    const message = request.message.message;
    const id = try alloc.dupe(u8, operation_id);
    errdefer alloc.free(id);
    const owned_message = try alloc.dupe(u8, message);
    errdefer alloc.free(owned_message);
    const root_context = if (options.root_user_intent_context.len == 0)
        &.{}
    else
        try alloc.dupe(u8, options.root_user_intent_context);
    errdefer if (root_context.len > 0) alloc.free(root_context);
    return .{
        .id = id,
        .request_fingerprint = request_fingerprint,
        .message = owned_message,
        .root_user_intent_context = @constCast(root_context),
        .root_user_messages = try cloneStrings(alloc, options.root_user_messages),
        .root_user_evidence_complete = options.root_user_evidence_complete,
        .permission_mode = options.parent_permission_mode,
        .created_at_ms = options.timestamp_ms,
    };
}

fn assistantTextForWork(
    history: []const types.HistoryTurn,
    work_id: []const u8,
) ?[]const u8 {
    return switch (turnForWork(history, work_id) orelse return null) {
        .assistant => |value| value.assistant,
        .interrupted => |value| value.assistant orelse "",
        .compacted_summary => null,
    };
}

fn turnForWork(history: []const types.HistoryTurn, work_id: []const u8) ?types.HistoryTurn {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const candidate_work_id = session.historyTurnWorkId(history[index]) orelse continue;
        if (std.mem.eql(u8, candidate_work_id, work_id)) return history[index];
    }
    return null;
}

fn listChangedFiles(a: Allocator, files: []const types.FileEvidence) !?[]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        if (file.status != .success or !execution_memory.isMutationFileAction(file.action)) continue;
        for (paths.items) |known| {
            if (std.mem.eql(u8, known, file.path)) break;
        } else try paths.append(a, file.path);
    }
    if (paths.items.len == 0) return null;
    return try std.mem.join(a, ", ", paths.items);
}

fn modelOverrideFailureMessage(
    alloc: Allocator,
    comptime kind: enum { ambiguous, unknown },
    raw_model: []const u8,
    candidates: []const []const u8,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeModelOverrideFailureMessage(&out.writer, kind, raw_model, candidates) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeModelOverrideFailureMessage(
    writer: *std.Io.Writer,
    comptime kind: anytype,
    raw_model: []const u8,
    candidates: []const []const u8,
) std.Io.Writer.Error!void {
    switch (kind) {
        .ambiguous => {
            try writer.print("model override '{s}' matches multiple catalog models: ", .{raw_model});
            for (candidates, 0..) |candidate, index| {
                if (index > 0) try writer.writeAll(", ");
                try writer.writeAll(candidate);
            }
            try writer.writeAll(". Retry with an exact catalog model ID from `fx models ls --json`.");
        },
        .unknown => {
            try writer.print("unknown model override '{s}'", .{raw_model});
            if (candidates.len > 0) {
                try writer.writeAll(". Closest catalog matches: ");
                for (candidates, 0..) |candidate, index| {
                    if (index > 0) try writer.writeAll(", ");
                    try writer.writeAll(candidate);
                }
                try writer.writeByte('.');
            } else {
                try writer.writeAll("; no catalog model names match it.");
            }
            try writer.writeAll(" Run `fx models ls --json` to list the exact IDs, or omit model to inherit the parent's model.");
        },
    }
}

fn effectiveDefaults(
    defaults: Defaults,
    override: model_contract.Override,
    resolved_model: ?[]const u8,
) Defaults {
    var resolved = defaults;
    if (override.model) |model| resolved.model = resolved_model orelse model;
    if (override.effort) |effort| resolved.effort = effort;
    return resolved;
}

fn captureAdmission(
    raw: ?*anyopaque,
    alloc: Allocator,
    request: execution.CaptureRequest,
) execution.ServiceError!domain.AdmissionSnapshot {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    var snapshot = self.authority_resolver.resolve(alloc, request.child_id) catch
        return error.AdmissionFailed;
    defer snapshot.deinit(alloc);
    return admissionFrom(alloc, request, &snapshot);
}

fn admissionFrom(
    alloc: Allocator,
    request: execution.CaptureRequest,
    snapshot: *const authority.Snapshot,
) execution.ServiceError!domain.AdmissionSnapshot {
    return domain.captureAdmission(alloc, .{
        .parent_id = request.parent_id,
        .source_id = request.source_id,
        .model = request.preferences.model,
        .provider = request.preferences.provider,
        .effort = request.preferences.effort,
        .ultrafast_mode = request.preferences.ultrafast_mode,
        .permission_mode = snapshot.permission_mode,
        .tool_names = snapshot.tools,
        .rules = snapshot.rules,
        .grants = snapshot.grants,
        .permission_state = snapshot.permission_state,
        .integration_names = snapshot.integrations,
        .mcp_view = snapshot.mcp_view,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.AdmissionFailed,
    };
}

fn noteApprovalHook(raw: *anyopaque, child_id: []const u8, name: []const u8, label: []const u8) bool {
    const self: *Runtime = @ptrCast(@alignCast(raw));
    return self.noteChildApproval(child_id, name, label);
}

fn bindChild(
    raw: ?*anyopaque,
    turn: *execution.TurnContext,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!void {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    const bind_fn = self.child_runner.bind_fn orelse return;
    return bind_fn(self.child_runner.context, turn, cancel);
}

fn runChild(
    raw: ?*anyopaque,
    turn: *execution.TurnContext,
    message: domain.QueuedMessage,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    return self.child_runner.run_fn(
        self.child_runner.context,
        turn,
        message,
        admission,
        cancel,
    );
}

const YieldedCandidate = enum {
    skip,
    no_saved_admission,
    ready,
};

fn yieldedContinuationCandidate(child: child_state.Child, closing: bool) YieldedCandidate {
    if (closing) return .skip;
    if (child.kind != .persistent) return .skip;
    switch (child.phase) {
        .idle, .interrupted => {},
        .running, .awaiting_approval, .finished => return .skip,
    }
    if (child.active != null) return .skip;
    const outcome = child.last_outcome orelse return .skip;
    if (outcome != .cancelled and outcome != .interrupted) return .skip;
    if (child.last_work_id == null) return .skip;
    if (child.last_admission == null) return .no_saved_admission;
    return .ready;
}

fn cloneStrings(
    alloc: Allocator,
    source: []const []const u8,
) ![][]u8 {
    const result = try alloc.alloc([]u8, source.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |value| alloc.free(value);
        alloc.free(result);
    }
    for (source) |value| {
        result[built] = try alloc.dupe(u8, value);
        built += 1;
    }
    return result;
}

pub const ModePolicy = union(enum) {
    full,
    active: struct {
        registry: mode_registry.Registry,
        id: []const u8,
    },

    fn allows(
        self: ModePolicy,
        tool_set: tool_set_contract.ToolSet,
        tool_name: []const u8,
    ) bool {
        return switch (self) {
            .full => true,
            .active => |active| active.registry.toolAllowed(
                tool_set,
                active.id,
                tool_name,
            ),
        };
    }
};

pub const CapabilityPolicy = struct {
    tool_set: tool_set_contract.ToolSet,
    mode: ModePolicy,
};

pub fn captureHostAuthorityWithMcpView(
    alloc: Allocator,
    policy: CapabilityPolicy,
    integration_names: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_state: session_permission_state.State,
    mcp_view: ?*const mcp_access.View,
) !authority.HostAuthority {
    var tool_names: std.ArrayList([]const u8) = .empty;
    defer tool_names.deinit(alloc);
    for (policy.tool_set.registry.tools) |registered_tool| {
        if (!policy.mode.allows(policy.tool_set, registered_tool.name)) continue;
        if (permissions.rulesDenyAllTargetsForTool(rules, registered_tool.name)) continue;
        try tool_names.append(alloc, registered_tool.name);
    }
    if (toolbox_core.isAdvertised(tool_names.items)) for (toolbox_core.replaced) |name| {
        if (permissions.rulesDenyAllTargetsForTool(rules, name)) continue;
        try tool_names.append(alloc, name);
    };
    return authority.HostAuthority.captureWithPermissionStateAndMcpView(
        alloc,
        tool_names.items,
        integration_names,
        rules,
        grants,
        permission_state,
        mcp_view,
    );
}

const StopFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    fixture: MailboxFixture,
    runtime: *Runtime,
    torn_down: bool = false,

    fn init(self: *StopFixture, options: MailboxFixture) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.fixture = options;
        errdefer self.fixture.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        self.torn_down = false;
    }

    fn deinit(self: *StopFixture) void {
        if (!self.torn_down) self.runtime.deinit();
        self.fixture.deinit();
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *StopFixture) Allocator {
        return self.arena_state.allocator();
    }
};

const TestHold = struct {
    held: std.Io.Event = .unset,
    go: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),

    fn reset(self: *TestHold) void {
        self.held = .unset;
        self.go = .unset;
        self.calls.store(0, .seq_cst);
    }

    fn once(self: *TestHold) void {
        if (self.calls.fetchAdd(1, .seq_cst) != 0) return;
        self.held.set(io_mod.getIo());
        holdForTest(&self.go, "TestHold");
    }

    fn release(self: *TestHold) void {
        self.go.set(io_mod.getIo());
    }

    fn waitHeld(self: *TestHold) !void {
        self.held.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.Timeout;
    }
};

fn HeldAt(comptime Controls: type, comptime field: []const u8) type {
    return struct {
        var hold = TestHold{};

        fn at(_: []const u8) void {
            hold.once();
        }

        fn arm() void {
            hold.reset();
            @field(Controls, field) = at;
        }

        fn clear() void {
            @field(Controls, field) = null;
        }

        fn release() void {
            hold.release();
        }

        fn waitHeld() !void {
            try hold.waitHeld();
        }
    };
}

const HeldStart = HeldAt(start_test_controls, "test_hold");

fn HeldRun(comptime recorded: bool) type {
    return struct {
        var hold = TestHold{};

        fn at(_: []const u8, now_recorded: bool) void {
            if (now_recorded == recorded) hold.once();
        }

        fn arm() void {
            hold.reset();
            end_test_controls.test_hold_run = at;
        }

        fn clear() void {
            end_test_controls.test_hold_run = null;
        }

        fn release() void {
            hold.release();
        }

        fn waitHeld() !void {
            try hold.waitHeld();
        }
    };
}

const HeldRecorded = HeldRun(true);

fn waitForSlotEnd(runtime: *Runtime, child_id: []const u8) !void {
    _ = runtime.managed.wait(child_id, .{ .clock = .awake, .raw = .fromSeconds(30) }) catch |err| {
        if (err != error.ChildUnavailable) return err;
    };
    try std.testing.expect(!runtime.managed.hasRunningChild(child_id));
}

const Leftovers = struct {
    fn endFirstWorkUnread(runtime: *Runtime, fixture: *MailboxFixture, arena: Allocator) !void {
        _ = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        try waitForRuns(fixture, 1);
        const joined = try callTool(runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "also this" } }, "call-2", null);
        try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
        fixture.release.set(io_mod.getIo());
    }

    const start_wait_limit_ms: u64 = 200;
    const dropped_stop = "Stopped reviewer: its turn ended, and the message waiting for it was dropped.";
    const dropped_not_working = "reviewer was not working; the message waiting for it was dropped.";
};

const InStopCount = struct {
    entered: std.atomic.Value(u32) = .init(0),
    timed_out: std.atomic.Value(u32) = .init(0),

    fn reset(self: *InStopCount) void {
        self.entered.store(0, .seq_cst);
        self.timed_out.store(0, .seq_cst);
    }

    fn note(self: *InStopCount, waited: anyerror!void, what: []const u8) void {
        waited catch {
            _ = self.timed_out.fetchAdd(1, .seq_cst);
            std.debug.print("a stop's hook waited 10 s and {s}\n", .{what});
            return;
        };
        _ = self.entered.fetchAdd(1, .seq_cst);
    }

    fn expectEntered(self: *InStopCount, expected: u32) !void {
        try std.testing.expectEqual(@as(u32, 0), self.timed_out.load(.seq_cst));
        try std.testing.expectEqual(expected, self.entered.load(.seq_cst));
    }
};

const EndInStop = struct {
    var before = TestHold{};
    var after = TestHold{};
    var count = InStopCount{};

    fn heldAt(_: []const u8, recorded: bool) void {
        if (recorded) after.once() else before.once();
    }

    fn inStop(_: []const u8) void {
        before.release();
        count.note(after.waitHeld(), "the slot's end was not recorded");
    }

    fn arm() void {
        before.reset();
        after.reset();
        count.reset();
        end_test_controls.test_hold_run = heldAt;
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        end_test_controls.test_hold_run = null;
        end_test_controls.test_hold_stop = null;
    }

    fn release() void {
        before.release();
        after.release();
    }
};

const AttachInStop = struct {
    var count = InStopCount{};

    fn inStop(_: []const u8) void {
        HeldStart.release();
        count.note(AttachedHold.first.waitHeld(), "the work's worker did not attach");
    }

    fn arm() void {
        count.reset();
        HeldStart.arm();
        AttachedHold.arm(0);
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        HeldStart.clear();
        fixture_run_hook = null;
        end_test_controls.test_hold_stop = null;
    }

    fn release() void {
        HeldStart.release();
        AttachedHold.release();
    }
};

const EndedInStop = struct {
    var count = InStopCount{};

    fn inStop(_: []const u8) void {
        PublishHeldTwice.first.release();
        count.note(HeldRecorded.waitHeld(), "the work's end was not recorded");
    }

    fn arm() void {
        count.reset();
        HeldRecorded.arm();
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        end_test_controls.test_hold_run = null;
        end_test_controls.test_hold_stop = null;
    }
};

const Actor = enum { parent_stop, parent_close, user_close, user_stop };

const Plan = struct {
    first: Actor,
    second: ?Actor = null,

    fn hasParent(self: Plan) bool {
        return self.first == .parent_stop or self.first == .parent_close or
            self.second == Actor.parent_stop or self.second == Actor.parent_close;
    }

    fn reachesStopHook(self: Plan) bool {
        if (self.first == .user_close and self.second == Actor.parent_close) return false;
        return self.hasParent();
    }
};

const Scenario = enum {
    running_unread,
    returned_clean,
    returned_kept,
    returned_failed,
    returned_cancelled,
    recorded_clean,
    recorded_kept,
    recorded_waiting,
    recorded_failed,
    recorded_cancelled,
    gap_idle,
    gap_after_failed,
    gap_after_cancelled,
    next_one,
    next_two,
    next_one_failed,
    next_two_failed,
    next_one_cancelled,
    next_two_cancelled,
    starting_one,
    starting_two,
    two_works_unread,
    recorded_kept_failed_first,
    gap_next_failed_first,
    attached_not_begun,
    next_attached_not_begun,

    fn hosted(self: Scenario) bool {
        return switch (self) {
            .running_unread,
            .returned_failed,
            .returned_cancelled,
            .recorded_failed,
            .recorded_cancelled,
            .gap_after_failed,
            .gap_after_cancelled,
            .next_one_failed,
            .next_two_failed,
            .next_one_cancelled,
            .next_two_cancelled,
            => true,
            else => false,
        };
    }

    fn holdsInStop(self: Scenario) bool {
        return switch (self) {
            .returned_kept, .starting_one, .next_one_failed => true,
            else => false,
        };
    }

    fn inStopPaths(self: Scenario) []const bool {
        return switch (self) {
            .starting_one => &.{false},
            .next_one_failed => &.{true},
            else => &.{ false, true },
        };
    }

    fn holdsFirstWork(self: Scenario) bool {
        return switch (self) {
            .returned_clean, .recorded_clean, .gap_idle, .starting_one, .starting_two, .attached_not_begun => false,
            else => true,
        };
    }

    fn steerable(self: Scenario) bool {
        return switch (self) {
            .running_unread, .returned_kept, .recorded_kept, .two_works_unread, .recorded_kept_failed_first => true,
            else => false,
        };
    }

    fn units(self: Scenario) []const AccountUnit {
        return switch (self) {
            .returned_clean, .recorded_clean, .gap_idle, .attached_not_begun => &.{unit_first},
            .running_unread, .returned_kept, .recorded_kept, .recorded_kept_failed_first => &.{ unit_first, unit_unread },
            .next_two, .next_two_failed, .next_two_cancelled, .starting_two => &.{ unit_first, unit_joined },
            .two_works_unread => &.{ unit_first, unit_unread, unit_later, unit_again },
            else => &.{ unit_first, unit_second },
        };
    }
};

const AccountUnit = struct { tokens: []const []const u8, call: []const u8 };
const unit_first = AccountUnit{ .tokens = &.{"first"}, .call = "call-1" };
const unit_second = AccountUnit{ .tokens = &.{"second"}, .call = "call-2" };
const unit_joined = AccountUnit{ .tokens = &.{ "second", "third" }, .call = "call-2" };
const unit_unread = AccountUnit{ .tokens = &.{"also this"}, .call = "call-2" };
const unit_later = AccountUnit{ .tokens = &.{"later"}, .call = "call-4" };
const unit_again = AccountUnit{ .tokens = &.{"again"}, .call = "call-5" };

fn HeldRunTwice(comptime recorded: bool) type {
    return struct {
        var first = TestHold{};
        var second = TestHold{};
        var calls = std.atomic.Value(u32).init(0);

        fn at(_: []const u8, now_recorded: bool) void {
            if (now_recorded != recorded) return;
            switch (calls.fetchAdd(1, .seq_cst)) {
                0 => first.once(),
                1 => second.once(),
                else => {},
            }
        }

        fn arm() void {
            first.reset();
            second.reset();
            calls.store(0, .seq_cst);
            end_test_controls.test_hold_run = at;
        }

        fn release() void {
            first.release();
            second.release();
        }
    };
}

const RunHeld = HeldRunTwice(false);
const RecordedHeld = HeldRunTwice(true);

const AttachedHold = struct {
    var first = TestHold{};
    var calls = std.atomic.Value(u32).init(0);
    var armed_for: u32 = 0;

    fn at() void {
        if (calls.fetchAdd(1, .seq_cst) == armed_for) first.once();
    }

    fn arm(run_index: u32) void {
        first.reset();
        calls.store(0, .seq_cst);
        armed_for = run_index;
        fixture_run_hook = at;
    }

    fn release() void {
        first.release();
    }
};

var fixture_run_hook: ?*const fn () void = null;

const PublishHeldTwice = struct {
    var first = TestHold{};
    var second = TestHold{};
    var calls = std.atomic.Value(u32).init(0);

    fn at(_: []const u8) void {
        switch (calls.fetchAdd(1, .seq_cst)) {
            0 => first.once(),
            1 => second.once(),
            else => {},
        }
    }

    fn arm() void {
        first.reset();
        second.reset();
        calls.store(0, .seq_cst);
        publish_test_controls.test_hold = at;
    }

    fn release() void {
        first.release();
        second.release();
    }
};

const AccountCell = struct {
    alloc: Allocator,
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted_worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    scenario: Scenario,
    in_stop: bool,
    child_id: []const u8 = "",
    user_work: ?[]u8 = null,
    answers: std.ArrayList([]const u8) = .empty,

    fn init(self: *AccountCell, scenario: Scenario, hosted_path: bool, in_stop: bool) !void {
        const alloc = std.testing.allocator;
        const hosted = scenario.hosted() or hosted_path;
        self.* = .{
            .alloc = alloc,
            .arena_state = .init(alloc),
            .parent = undefined,
            .hosted_worker = .{},
            .fixture = .{
                .hold = scenario.holdsFirstWork(),
                .steerable = scenario.steerable(),
                .linger = scenario == .running_unread,
                .hosted = if (hosted) &self.hosted_worker else null,
                .bind_honors_cancel = hosted,
                .fail_first = scenario == .recorded_kept_failed_first or scenario == .gap_next_failed_first,
            },
            .runtime = undefined,
            .scenario = scenario,
            .in_stop = in_stop,
        };
        errdefer self.arena_state.deinit();
        errdefer self.hosted_worker.deinit(alloc);
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        errdefer self.fixture.deinit();
        self.armHolds();
        errdefer clearAccountHooks();
        start_test_controls.test_wait_limit_ms = 2;
        self.runtime = if (hosted)
            try hostedMailboxRuntime(alloc, &self.fixture, &self.parent)
        else
            try mailboxRuntime(alloc, &self.fixture, &self.parent);
    }

    fn deinit(self: *AccountCell) void {
        self.releaseHolds();
        self.runtime.deinit();
        clearAccountHooks();
        if (self.user_work) |id| self.alloc.free(id);
        self.answers.deinit(self.alloc);
        self.fixture.deinit();
        self.hosted_worker.deinit(self.alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn armHolds(self: *AccountCell) void {
        switch (self.scenario) {
            .running_unread => {},
            .returned_kept => if (self.in_stop) EndInStop.arm() else RunHeld.arm(),
            .returned_clean, .returned_failed => RunHeld.arm(),
            .returned_cancelled => {
                RunHeld.arm();
                PublishHeldTwice.arm();
            },
            .recorded_clean, .recorded_kept, .recorded_waiting, .recorded_failed, .two_works_unread => RecordedHeld.arm(),
            .recorded_cancelled => {
                RecordedHeld.arm();
                PublishHeldTwice.arm();
            },
            .gap_idle, .gap_after_failed, .gap_after_cancelled, .next_one, .next_two, .next_one_failed, .next_two_failed, .next_one_cancelled, .next_two_cancelled => PublishHeldTwice.arm(),
            .starting_one, .starting_two => if (self.in_stop) {
                AttachedHold.arm(1);
                AttachInStop.count.reset();
                end_test_controls.test_hold_stop = AttachInStop.inStop;
            },
            .recorded_kept_failed_first => RecordedHeld.arm(),
            .gap_next_failed_first => PublishHeldTwice.arm(),
            .attached_not_begun => AttachedHold.arm(0),
            .next_attached_not_begun => AttachedHold.arm(1),
        }
        if (self.in_stop and self.scenario == .next_one_failed) {
            EndedInStop.count.reset();
            end_test_controls.test_hold_stop = EndedInStop.inStop;
        }
    }

    fn stopCount(self: *AccountCell) *InStopCount {
        return switch (self.scenario) {
            .returned_kept => &EndInStop.count,
            .starting_one, .starting_two => &AttachInStop.count,
            .next_one_failed => &EndedInStop.count,
            else => unreachable,
        };
    }

    fn stopHeld(self: *AccountCell, plan: Plan) bool {
        const count = self.stopCount();
        if (count.timed_out.load(.seq_cst) != 0) return false;
        const entered = count.entered.load(.seq_cst);
        return if (plan.reachesStopHook()) entered > 0 else entered == 0;
    }

    fn releaseHolds(self: *AccountCell) void {
        self.fixture.release.set(io_mod.getIo());
        EndInStop.release();
        HeldRecorded.release();
        RunHeld.release();
        RecordedHeld.release();
        PublishHeldTwice.release();
        HeldStart.release();
        AttachedHold.release();
    }

    fn arena(self: *AccountCell) Allocator {
        return self.arena_state.allocator();
    }

    fn say(self: *AccountCell, text: []const u8, call: []const u8) ![]const u8 {
        return callTool(self.runtime, self.arena(), .{ .message = .{ .agent = "reviewer", .message = text } }, call, null);
    }

    fn sayWaiting(self: *AccountCell, text: []const u8, call: []const u8) !void {
        const answer = try self.say(text, call);
        try std.testing.expect(std.mem.find(u8, answer, "is busy") != null);
    }

    fn childId(self: *AccountCell) ![]const u8 {
        if (self.child_id.len == 0) self.child_id = try reviewerId(self.runtime, self.arena());
        return self.child_id;
    }

    fn firstWorkWithWaiting(self: *AccountCell, joined: bool) !void {
        _ = try self.say("first", "call-1");
        try waitForRuns(&self.fixture, 1);
        try self.sayWaiting("second", "call-2");
        if (joined) try self.sayWaiting("third", "call-3");
    }

    fn reach(self: *AccountCell) !void {
        const fixture = &self.fixture;
        switch (self.scenario) {
            .running_unread => {
                _ = try self.say("first", "call-1");
                try waitForRuns(fixture, 1);
                const joined = try self.say("also this", "call-2");
                try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
            },
            .returned_clean => {
                _ = try self.say("first", "call-1");
                try RunHeld.first.waitHeld();
            },
            .returned_kept => {
                try Leftovers.endFirstWorkUnread(self.runtime, fixture, self.arena());
                if (self.in_stop) try EndInStop.before.waitHeld() else try RunHeld.first.waitHeld();
            },
            .returned_failed => {
                try self.firstWorkWithWaiting(false);
                fixture.bind_fails.store(true, .seq_cst);
                fixture.release.set(io_mod.getIo());
                try RunHeld.first.waitHeld();
                RunHeld.first.release();
                try RunHeld.second.waitHeld();
            },
            .returned_cancelled => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try RunHeld.first.waitHeld();
                RunHeld.first.release();
                try PublishHeldTwice.first.waitHeld();
                try self.runtime.managed.cancel(try self.childId());
                PublishHeldTwice.first.release();
                try RunHeld.second.waitHeld();
            },
            .recorded_clean => {
                _ = try self.say("first", "call-1");
                try RecordedHeld.first.waitHeld();
            },
            .recorded_kept => {
                try Leftovers.endFirstWorkUnread(self.runtime, fixture, self.arena());
                try RecordedHeld.first.waitHeld();
            },
            .recorded_waiting => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.first.waitHeld();
            },
            .recorded_failed => {
                try self.firstWorkWithWaiting(false);
                fixture.bind_fails.store(true, .seq_cst);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.first.waitHeld();
                RecordedHeld.first.release();
                try RecordedHeld.second.waitHeld();
            },
            .recorded_cancelled => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.first.waitHeld();
                RecordedHeld.first.release();
                try PublishHeldTwice.first.waitHeld();
                try self.runtime.managed.cancel(try self.childId());
                PublishHeldTwice.first.release();
                try RecordedHeld.second.waitHeld();
            },
            .gap_idle => {
                _ = try self.say("first", "call-1");
                try PublishHeldTwice.first.waitHeld();
            },
            .gap_after_failed => {
                try self.firstWorkWithWaiting(false);
                fixture.bind_fails.store(true, .seq_cst);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
                PublishHeldTwice.first.release();
                try PublishHeldTwice.second.waitHeld();
            },
            .gap_after_cancelled => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
                try self.runtime.managed.cancel(try self.childId());
                PublishHeldTwice.first.release();
                try PublishHeldTwice.second.waitHeld();
            },
            .next_one, .next_two => {
                try self.firstWorkWithWaiting(self.scenario == .next_two);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
            },
            .next_one_failed, .next_two_failed => {
                try self.firstWorkWithWaiting(self.scenario == .next_two_failed);
                fixture.bind_fails.store(true, .seq_cst);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
                if (self.in_stop) HeldRecorded.arm();
            },
            .next_one_cancelled, .next_two_cancelled => {
                try self.firstWorkWithWaiting(self.scenario == .next_two_cancelled);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
                try self.runtime.managed.cancel(try self.childId());
            },
            .starting_one, .starting_two => {
                _ = try self.say("first", "call-1");
                try waitUntilQuiet(self.runtime);
                const child_id = try self.childId();
                const work_id = self.runtime.beginUserWork(self.alloc, child_id, null).?;
                self.user_work = work_id;
                try self.sayWaiting("second", "call-2");
                if (self.scenario == .starting_two) try self.sayWaiting("third", "call-3");
                HeldStart.arm();
                self.runtime.endUserWork(child_id, work_id, .completed, "");
                try HeldStart.waitHeld();
            },
            .two_works_unread => {
                _ = try self.say("first", "call-1");
                try waitForRuns(fixture, 1);
                const joined = try self.say("also this", "call-2");
                try std.testing.expect(std.mem.find(u8, joined, "Sent into the subagent's running turn") != null);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.first.waitHeld();
                try self.answers.append(self.alloc, try callTool(self.runtime, self.arena(), .{ .stop = .{ .agent = "reviewer" } }, "call-3", null));
                try self.sayWaiting("later", "call-4");
                fixture.release.reset();
                RecordedHeld.first.release();
                try waitForRuns(fixture, 2);
                const again = try self.say("again", "call-5");
                try std.testing.expect(std.mem.find(u8, again, "Sent into the subagent's running turn") != null);
                fixture.release.set(io_mod.getIo());
                try RecordedHeld.second.waitHeld();
            },
            .recorded_kept_failed_first => {
                try Leftovers.endFirstWorkUnread(self.runtime, fixture, self.arena());
                try RecordedHeld.first.waitHeld();
            },
            .gap_next_failed_first => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try PublishHeldTwice.first.waitHeld();
            },
            .attached_not_begun => {
                _ = try self.say("first", "call-1");
                try AttachedHold.first.waitHeld();
            },
            .next_attached_not_begun => {
                try self.firstWorkWithWaiting(false);
                fixture.release.set(io_mod.getIo());
                try AttachedHold.first.waitHeld();
            },
        }
    }

    fn act(self: *AccountCell, actor: Actor, step: usize) !void {
        const child_id = try self.childId();
        const call = try self.arena().print("call-act-{d}", .{step});
        switch (actor) {
            .parent_stop => try self.answers.append(self.alloc, try callTool(self.runtime, self.arena(), .{ .stop = .{ .agent = "reviewer" } }, call, null)),
            .parent_close => try self.answers.append(self.alloc, try callTool(self.runtime, self.arena(), .{ .close = .{ .agent = "reviewer" } }, call, null)),
            .user_close => {
                _ = try self.runtime.closeChild(child_id, .user);
            },
            .user_stop => {
                if (self.scenario == .running_unread) {
                    const drop = self.hosted_worker.dropAgentMessages(self.alloc);
                    self.runtime.userStopped(child_id, drop.from_parent);
                    try self.runtime.managed.cancel(child_id);
                } else {
                    self.runtime.userStopped(child_id, 0);
                }
            },
        }
    }

    fn finish(self: *AccountCell) !void {
        self.releaseHolds();
        try waitForSlotEnd(self.runtime, try self.childId());
        try waitUntilQuiet(self.runtime);
    }

    fn tally(self: *AccountCell) AccountLedger {
        var ledger = AccountLedger{};
        const fixture = &self.fixture;
        fixture.mutex.lockUncancelable(io_mod.getIo());
        defer fixture.mutex.unlock(io_mod.getIo());
        for (self.scenario.units()) |unit| {
            const began = for (fixture.began_contents.items) |content| {
                const hit = for (unit.tokens) |token| {
                    if (std.mem.find(u8, content, token) != null) break true;
                } else false;
                if (hit) break true;
            } else false;
            if (began) {
                ledger.ran += unit.tokens.len;
                continue;
            }
            ledger.never_began += unit.tokens.len;
            for (fixture.reports.items) |line| {
                const fields = accountReportFields(line);
                if (!std.mem.eql(u8, fields.call, unit.call)) continue;
                const dropped = accountReportDropped(line);
                if (std.mem.eql(u8, fields.outcome, "failed")) {
                    ledger.by_report += unit.tokens.len;
                    if (dropped > 0) ledger.count_beside_failed_report = true;
                    break;
                }
                if (std.mem.eql(u8, fields.outcome, "cancelled") and dropped == 0) {
                    ledger.by_report += unit.tokens.len;
                    break;
                }
            }
        }
        for (self.answers.items) |answer| ledger.counted += accountAnswerDropped(answer);
        for (fixture.reports.items) |line| ledger.counted += accountReportDropped(line);
        return ledger;
    }

    fn print(self: *AccountCell, name: []const u8, ledger: AccountLedger, verdict: AccountVerdict) void {
        std.debug.print("\nTABLE {s}: {s}. Messages whose turn never began {d}; accounted by their own work's failed or cancelled report {d}; counted dropped {d}.\n", .{ name, @tagName(verdict), ledger.never_began, ledger.by_report, ledger.counted });
        for (self.answers.items, 0..) |answer, i| std.debug.print("TABLE   answer[{d}]: {s}\n", .{ i, answer });
        self.fixture.mutex.lockUncancelable(io_mod.getIo());
        defer self.fixture.mutex.unlock(io_mod.getIo());
        for (self.fixture.reports.items, 0..) |line, i| std.debug.print("TABLE   report[{d}]: {s}\n", .{ i, line });
        for (self.fixture.began_contents.items) |content| std.debug.print("TABLE   turn began on: {s}\n", .{content});
        for (self.runtime.user_dropped.items) |drop| std.debug.print("TABLE   user note still held: count={d}\n", .{drop.count});
    }
};

fn clearAccountHooks() void {
    fixture_run_hook = null;
    start_test_controls.test_wait_limit_ms = null;
    end_test_controls.test_hold_run = null;
    end_test_controls.test_hold_stop = null;
    publish_test_controls.test_hold = null;
    start_test_controls.test_hold = null;
}

const AccountLedger = struct {
    ran: usize = 0,
    never_began: usize = 0,
    by_report: usize = 0,
    counted: usize = 0,
    count_beside_failed_report: bool = false,
};

const AccountVerdict = enum {
    ok,
    silent,
    over_counted,
    count_beside_failed_report,
};

const AccountReportFields = struct { call: []const u8, outcome: []const u8 };

fn accountReportFields(line: []const u8) AccountReportFields {
    var parts = std.mem.splitScalar(u8, line, ' ');
    _ = parts.next();
    const call = parts.next() orelse "";
    _ = parts.next();
    const outcome = parts.next() orelse "";
    return .{ .call = call, .outcome = outcome };
}

fn accountReportDropped(line: []const u8) usize {
    const marker = " dropped=";
    const at = std.mem.findLast(u8, line, marker) orelse return 0;
    return std.fmt.parseInt(usize, line[at + marker.len ..], 10) catch 0;
}

fn accountAnswerDropped(answer: []const u8) usize {
    if (std.mem.find(u8, answer, "message waiting for it was dropped") != null) return 1;
    const tail = " messages waiting for it were dropped";
    const at = std.mem.find(u8, answer, tail) orelse return 0;
    var start = at;
    while (start > 0 and std.ascii.isDigit(answer[start - 1])) start -= 1;
    return std.fmt.parseInt(usize, answer[start..at], 10) catch 0;
}

const ApprovalWorker = struct {
    decision: ?types.ToolPermissionDecision = null,
    feedback_buf: [256]u8 = undefined,
    feedback_len: usize = 0,
    released: usize = 0,

    fn route(self: *ApprovalWorker) approval_registry.WorkerRoute {
        return .{
            .context = self,
            .submit_fn = submit,
            .cancel_fn = cancel,
            .pin_fn = pin,
            .release_fn = release,
        };
    }

    fn submit(
        raw: *anyopaque,
        _: u64,
        response: permission_request.OwnedPermissionResponse,
        _: ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
        const self: *ApprovalWorker = @ptrCast(@alignCast(raw));
        var owned = response;
        defer owned.deinit();
        self.decision = owned.decision;
        self.feedback_len = 0;
        if (owned.feedback) |feedback| {
            const length = @min(feedback.len, self.feedback_buf.len);
            @memcpy(self.feedback_buf[0..length], feedback[0..length]);
            self.feedback_len = length;
        }
        return .accepted;
    }

    fn cancel(_: *anyopaque) void {}

    fn pin(_: *anyopaque) bool {
        return true;
    }

    fn release(raw: *anyopaque) void {
        const self: *ApprovalWorker = @ptrCast(@alignCast(raw));
        self.released += 1;
    }

    fn feedbackText(self: *const ApprovalWorker) []const u8 {
        return self.feedback_buf[0..self.feedback_len];
    }
};

const ApprovalFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    mailbox: MailboxFixture,
    worker: ApprovalWorker,
    runtime: *Runtime,

    fn init(self: *ApprovalFixture) !void {
        const alloc = std.testing.allocator;
        self.mailbox = .{};
        self.worker = .{};
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        var registry = try child_state.Registry.init(alloc, self.parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendPersistent(alloc, "child-1", "reviewer", "", .{ .id = @constCast("work-1"), .message = @constCast("old task"), .created_at_ms = 1 });
        try registry.finish(alloc, "child-1", "work-1", .completed, null);
        try self.parent.stateStore().save(alloc, registry);
        self.runtime = try mailboxRuntime(alloc, &self.mailbox, &self.parent);
    }

    fn deinit(self: *ApprovalFixture) void {
        self.runtime.deinit();
        self.mailbox.deinit();
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *ApprovalFixture) Allocator {
        return self.arena_state.allocator();
    }

    fn register(self: *ApprovalFixture, label: []const u8) !void {
        try self.runtime.approvals.registerTool(
            "approval-1",
            "child-1",
            self.runtime.root_id,
            "work-1",
            .{ .id = 7, .label = label },
            .{ .id = "call-1", .name = "write_file", .arguments_json = "{\"path\":\"parent-approved.txt\"}" },
            &.{},
            self.worker.route(),
            7,
        );
    }
};

const FakeApprovalCheck = struct {
    expected_name: []const u8,
    expected_arguments: []const u8,
    verdict: ?[]const u8 = null,
    fail: bool = false,
    saw_call: bool = false,

    fn check(raw: *anyopaque, _: Allocator, call: types.ToolCall) anyerror!?[]const u8 {
        const self: *FakeApprovalCheck = @ptrCast(@alignCast(raw));
        self.saw_call = std.mem.eql(u8, call.name, self.expected_name) and
            std.mem.eql(u8, call.arguments_json, self.expected_arguments);
        if (self.fail) return error.ReviewUnavailable;
        return self.verdict;
    }

    fn hook(self: *FakeApprovalCheck) ApprovalCheck {
        return .{ .context = self, .check_fn = check };
    }
};

fn postNote(runtime: *Runtime, sink: ReportSink, child_id: []const u8, name: []const u8, text: []const u8, kind: []const u8) void {
    sink.post(runtime, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = text } }) catch |err|
        debug_trace.logf("mailbox", "note lost child={s} kind={s} err={s}", .{ child_id, kind, @errorName(err) });
}

const needs_user_tail = "Only the user can continue it from their view, so tell them.";

pub fn waitingNoteText(alloc: Allocator, reason: []const u8, resend: bool) ![]u8 {
    if (resend) {
        return alloc.print("fx: my last request failed and waits for a follow-up ({s}). A message from you sends it again.", .{reason});
    }
    return alloc.print("fx: my last request failed and waits for the user ({s}). {s}", .{ reason, needs_user_tail });
}

pub fn needsUserNoteText(alloc: Allocator, reason: []const u8) ![]u8 {
    return alloc.print("fx: I wait for you ({s}). {s}", .{ reason, needs_user_tail });
}

const SingleShotFailAllocator = struct {
    backing: Allocator,
    fail_from: ?usize = null,
    fail_count: usize = 0,
    calls: usize = 0,

    fn allocator(self: *SingleShotFailAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn armRange(self: *SingleShotFailAllocator, from: usize, count: usize) void {
        self.calls = 0;
        self.fail_from = from;
        self.fail_count = count;
    }

    fn disarm(self: *SingleShotFailAllocator) void {
        self.fail_from = null;
        self.fail_count = 0;
    }

    fn shouldFail(self: *SingleShotFailAllocator) bool {
        const index = self.calls;
        self.calls += 1;
        const from = self.fail_from orelse return false;
        return index >= from and index < from + self.fail_count;
    }

    const vtable: Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};
