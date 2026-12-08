const std = @import("std");
const collections = @import("../shared/collections.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const durable_model = @import("../shared/durable_model.zig");
const diff_mod = @import("../output/diff.zig");
const image_attachments = @import("../images/image_attachments.zig");
const context_contract = @import("../workspace/context_contract.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permissions = @import("../permissions/permissions.zig");
const notification_contract = @import("../notifications/notification_contract.zig");
const session_runtime = @import("../session/session.zig");
const session_codec = @import("../session/session_codec.zig");
const continuation = @import("../continuation/continuation.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const compactor = @import("../compactor/compactor.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const types = @import("../shared/types.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const StartupState = @import("../config/startup_state.zig").StartupState;
const runtime_profile = @import("../hosts/runtime_profile.zig");
const host_target = @import("../hosts/target.zig");
const assistant_presentation = @import("assistant_presentation.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const ActiveTurnSelection = struct {
    provider: model_provider.ProviderId,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,

    pub fn init(provider: model_provider.ProviderId, settings: AgentTurnSettings) ActiveTurnSelection {
        return .{
            .provider = provider,
            .effort = settings.effort,
            .fast_mode = model_capabilities.requestsFastMode(settings.fast_mode, settings.ultrafast_mode),
            .ultrafast_mode = settings.ultrafast_mode,
        };
    }
};

pub const AgentTurnSettings = struct {
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    auto_compact_percent: u8 = compactor.default_percent,
    first_call_tool_choice: types.ToolChoice = .auto,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    effort: types.ReasoningEffort = .auto,
    effort_if_unlisted: ?types.ReasoningEffort = null,
    provider_order: []const []const u8 = &.{},
    provider_strict: bool = false,
    review_model: []const u8 = "",

    pub fn fromStartup(startup: *const StartupState) AgentTurnSettings {
        var settings: AgentTurnSettings = .{};
        inline for (@typeInfo(AgentTurnSettings).@"struct".field_names) |name| {
            @field(settings, name) = @field(startup, name);
        }
        return settings;
    }

    pub fn clone(self: AgentTurnSettings, alloc: std.mem.Allocator) std.mem.Allocator.Error!AgentTurnSettings {
        var owned = self;
        owned.provider_order = &.{};
        owned.review_model = "";
        errdefer owned.deinit(alloc);
        if (self.provider_order.len > 0) {
            const slugs = try alloc.alloc([]const u8, self.provider_order.len);
            @memset(slugs, "");
            owned.provider_order = slugs;
            for (self.provider_order, slugs) |slug, *slot| slot.* = try alloc.dupe(u8, slug);
        }
        if (self.review_model.len > 0) owned.review_model = try alloc.dupe(u8, self.review_model);
        return owned;
    }

    pub fn deinit(self: *AgentTurnSettings, alloc: std.mem.Allocator) void {
        for (self.provider_order) |slug| if (slug.len > 0) alloc.free(slug);
        if (self.provider_order.len > 0) alloc.free(self.provider_order);
        if (self.review_model.len > 0) alloc.free(self.review_model);
        self.provider_order = &.{};
        self.review_model = "";
    }

    pub const Child = struct {
        effort: types.ReasoningEffort,
        fast_mode: bool,
        ultrafast_allowed: bool,
    };

    pub fn forChild(alloc: std.mem.Allocator, parent: AgentTurnSettings, child: Child) std.mem.Allocator.Error!AgentTurnSettings {
        var settings = try parent.clone(alloc);
        settings.effort = child.effort;
        settings.effort_if_unlisted = null;
        settings.fast_mode = child.fast_mode;
        settings.ultrafast_mode = parent.ultrafast_mode and child.ultrafast_allowed;
        return settings;
    }
};

pub const OutsideSetting = struct {
    field: []const u8,
    reason: []const u8,
};

pub const outside_turn_settings = [_]OutsideSetting{
    .{ .field = "workspace_root", .reason = "where the session works; the host's tool context and Config carry it" },
    .{ .field = "workspace_access", .reason = "the folders the session may reach; the host's tool context carries them" },
    .{ .field = "credential", .reason = "sign-in; each turn takes the host's current sign-in" },
    .{ .field = "deferred_credential", .reason = "sign-in the terminal resolves after its first frame" },
    .{ .field = "credential_load_failure", .reason = "a sign-in load result, not a setting" },
    .{ .field = "credential_read", .reason = "what the startup sign-in read was for, not a setting" },
    .{ .field = "auth_mode", .reason = "how the host signs in" },
    .{ .field = "credential_source_preference", .reason = "which sign-in the host prefers" },
    .{ .field = "credential_onboarding_skipped", .reason = "sign-in onboarding state" },
    .{ .field = "stored_key_status", .reason = "a sign-in load result, not a setting" },
    .{ .field = "fx_login_status", .reason = "a sign-in load result, not a setting" },
    .{ .field = "configured_providers", .reason = "the custom connection registry the host's provider set holds" },
    .{ .field = "model_requests_blocked", .reason = "a startup check result, not a setting" },
    .{ .field = "provider", .reason = "the session's selection; the job carries it" },
    .{ .field = "selected_model", .reason = "the session's selection; the job carries it" },
    .{ .field = "configured_model", .reason = "the saved model preference behind the selection" },
    .{ .field = "durable_provider_model", .reason = "the model a session keeps with a --provider flag" },
    .{ .field = "seed_provider", .reason = "the provider a new session starts with" },
    .{ .field = "seed_model", .reason = "the model a new session starts with" },
    .{ .field = "model_source", .reason = "where the selection came from, for saving preferences" },
    .{ .field = "permission_mode", .reason = "the session's permissions; admission and the job carry them" },
    .{ .field = "yolo_acknowledged", .reason = "a one-time notice, not a setting" },
    .{ .field = "permission_rules", .reason = "the session's permissions; admission carries them" },
    .{ .field = "agent_step_limit", .reason = "a turn setting the host's Config carries until Config's copies of turn settings go (FXC-3069)" },
    .{ .field = "context_limits", .reason = "a turn setting the host's Config carries until Config's copies of turn settings go (FXC-3069)" },
    .{ .field = "tool_placement", .reason = "which tools the host offers; its tool projection reads it" },
    .{ .field = "context_enabled", .reason = "whether the host gathers project context, a host service" },
    .{ .field = "configured_ultrafast_mode", .reason = "where ultrafast came from, for saving preferences; `ultrafast_mode` is the resolved value" },
    .{ .field = "ultrafast_process_override", .reason = "where ultrafast came from, for saving preferences; `ultrafast_mode` is the resolved value" },
    .{ .field = "ultrafast_mode_source", .reason = "where ultrafast came from, for saving preferences" },
    .{ .field = "fast_mode_model_bound", .reason = "the terminal's fast indicator only; no request reads it" },
    .{ .field = "fast_mode_source", .reason = "where fast mode came from, for saving preferences" },
    .{ .field = "slash_menu_categories", .reason = "a terminal preference" },
    .{ .field = "collapse_tool_calls", .reason = "a terminal preference" },
    .{ .field = "auto_upgrade", .reason = "an update preference" },
    .{ .field = "rex_resume_rule", .reason = "a terminal preference" },
    .{ .field = "update_channel", .reason = "an update preference" },
    .{ .field = "prompt_history_enabled", .reason = "a terminal preference" },
    .{ .field = "prompt_history_store_allowed", .reason = "a terminal preference" },
    .{ .field = "config_diagnostics", .reason = "a settings load report" },
    .{ .field = "statusline_context", .reason = "a terminal preference" },
    .{ .field = "statusline_session", .reason = "a terminal preference" },
    .{ .field = "statusline_workspace", .reason = "a terminal preference" },
    .{ .field = "session_title_generation", .reason = "a host service that titles a session" },
    .{ .field = "cache_warming", .reason = "a host service between turns" },
    .{ .field = "rex_session_rename", .reason = "a terminal preference" },
    .{ .field = "message_background", .reason = "a terminal preference" },
    .{ .field = "notification_turn_end", .reason = "a terminal preference" },
    .{ .field = "workspace_capture", .reason = "a host service around each turn" },
    .{ .field = "sandbox_execution", .reason = "a host service: the sandbox policy the host loads" },
    .{ .field = "monitor", .reason = "a host service: whether the host offers the monitor tool" },
    .{ .field = "sandbox_team", .reason = "read only by the terminal's sandbox setup command" },
    .{ .field = "sandbox_project", .reason = "read only by the terminal's sandbox setup command" },
    .{ .field = "notification_attention_required", .reason = "a terminal preference" },
    .{ .field = "notification_max", .reason = "a terminal preference" },
    .{ .field = "experimental_hooks", .reason = "a host service: the user hooks runtime" },
    .{ .field = "theme_monitor_enabled", .reason = "a terminal preference" },
    .{ .field = "theme", .reason = "a terminal preference" },
    .{ .field = "personal_shortcuts", .reason = "a terminal preference" },
    .{ .field = "theme_source", .reason = "a terminal preference" },
    .{ .field = "theme_notice", .reason = "a terminal notice" },
};

const Misclassified = struct {
    field: []const u8,
    problem: enum {
        unplaced,
        stale,
        doubled,
    },
};

fn misclassifiedSetting(comptime Startup: type, comptime outside: []const OutsideSetting) ?Misclassified {
    for (@typeInfo(Startup).@"struct".field_names) |name| {
        if (@hasField(AgentTurnSettings, name)) continue;
        for (outside) |entry| {
            if (std.mem.eql(u8, entry.field, name)) break;
        } else return .{ .field = name, .problem = .unplaced };
    }
    for (outside) |entry| {
        if (!@hasField(Startup, entry.field)) return .{ .field = entry.field, .problem = .stale };
        if (@hasField(AgentTurnSettings, entry.field)) return .{ .field = entry.field, .problem = .doubled };
    }
    return null;
}

comptime {
    @setEvalBranchQuota(200_000);
    if (misclassifiedSetting(StartupState, &outside_turn_settings)) |found| @compileError(switch (found.problem) {
        .unplaced => "StartupState." ++ found.field ++ " needs one place: a field of AgentTurnSettings, or an entry in outside_turn_settings with its reason",
        .stale => "outside_turn_settings lists " ++ found.field ++ ", which StartupState no longer has; remove the entry",
        .doubled => "outside_turn_settings lists " ++ found.field ++ ", which AgentTurnSettings also carries; keep one",
    } ++ " (src/core/agent/worker_runtime.zig)");
}

pub const SkillBinding = struct {
    name: []u8,
    path: []u8,
};

pub const SkillDisplaySpan = struct {
    raw_start: usize,
    raw_end: usize,
    name: []u8,
    path: []u8,
    display_source: ?skill_contract.SkillSource = null,
    owns_trailing_separator: bool = false,
};

pub const BeginPromptWithSkillBindings = struct {
    prompt: types.UserTurn,
    skill_bindings: []SkillBinding = &.{},
    skill_display_spans: []SkillDisplaySpan = &.{},
};

pub const PromptDelivery = union(enum) {
    ordinary,
    active_turn: u64,
    continuation,

    pub fn activeTurnId(self: PromptDelivery) ?u64 {
        return switch (self) {
            .active_turn => |turn_id| turn_id,
            .ordinary, .continuation => null,
        };
    }

    pub fn isSteering(self: PromptDelivery) bool {
        return switch (self) {
            .ordinary => false,
            .active_turn, .continuation => true,
        };
    }

    pub fn isContinuation(self: PromptDelivery) bool {
        return self == .continuation;
    }
};

pub const SteeringBoundaryKind = enum {
    model,
    cancelled,
    finalizing,
};

const SteeringDelivery = types.SteeringDelivery;

pub const SteeringReceipt = struct {
    operation_id: []const u8 = "",
    state: std.atomic.Value(SteeringDelivery) = .init(.queued),
};

pub const MessageAuthor = types.MessageAuthor;

pub const SteeringMessage = struct {
    text: []u8,
    author: MessageAuthor = .user,
    input_id: ?u64 = null,
};

pub const AcceptedInputHooks = struct {
    ctx: *anyopaque,
    record_accepted: *const fn (ctx: *anyopaque, text: []const u8, images: []const types.ImageAttachment) ?u64,
    record_withdrawn: *const fn (ctx: *anyopaque, input_id: u64) void,
};

fn typedLineDropped(turn_id: u64, text: []const u8) void {
    debug_trace.eventf("worker", "typed_line_dropped", .{ .turn_id = turn_id }, "bytes={d} reason=out_of_memory", .{text.len});
}

pub fn freeSteeringMessages(alloc: std.mem.Allocator, messages: []SteeringMessage) void {
    for (messages) |message| alloc.free(message.text);
    alloc.free(messages);
}

pub const SteeringBoundaryResult = union(enum) {
    none,
    continue_turn: []SteeringMessage,
    handoff,
    interrupt,
};

pub const ResumedTurn = struct {
    checkpoint: ?session_codec.RecoveryCheckpoint = null,
    request: ?types.RecoveryResume = null,
    stop: ?continuation.Stop = null,
    source_presented: bool = false,
};

pub const QueuedPrompt = struct {
    turn_id: u64 = 0,
    input_id: ?u64 = null,
    work_id: ?[]u8 = null,
    steering_receipt: ?*SteeringReceipt = null,
    author: MessageAuthor,
    mail: agent_frame.MailKind = .none,
    delivery: PromptDelivery = .ordinary,
    prompt: []u8,
    images: []types.ImageAttachment,
    authorized_image_catalog: []types.ImageAttachment = &.{},
    model: []u8,
    provider: model_provider.ProviderId = .gateway,
    api_key: []u8,
    gateway_team: ?[]u8 = null,
    gateway_team_label: ?[]u8 = null,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]u8 = null,
    permission_mode: types.PermissionMode,
    history: []types.HistoryTurn,
    unversioned_history_count: usize = std.math.maxInt(usize),
    grants: []types.PermissionGrant,
    skill_bindings: []SkillBinding = &.{},
    skill_display_spans: []SkillDisplaySpan = &.{},
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    attached_files: context_contract.AttachedFiles = .{},
    agent_settings: AgentTurnSettings = .{},
    snapshot_file_ownerships: []types.SnapshotFileOwnership = &.{},
    resumed: ResumedTurn = .{},
    user_prompt_already_presented: bool = false,
    stale_shell_handles: bool = false,
};

pub const ContextCompactionTask = struct {
    turn_id: u64 = 0,
    operation_id: ?compaction_activity.OperationId = null,
    model: []u8,
    provider: model_provider.ProviderId = .gateway,
    api_key: []u8,
    gateway_team: ?[]u8 = null,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]u8 = null,
    history: []types.HistoryTurn,
    unversioned_history_count: usize = std.math.maxInt(usize),
};

pub const ContextCompactionStatus = enum {
    idle,
    queued,
    running,
};

pub const WorkItem = union(enum) {
    prompt: QueuedPrompt,
    compact_context: ContextCompactionTask,
};

pub const ActivePromptSnapshotOwnership = struct {
    images: []const types.ImageAttachment,
    state: enum {
        active,
        handed_off,
        preserved,
        discarded,
    } = .active,
    shared_ownership: ?types.SnapshotFileOwnership = null,

    pub fn init(images: []const types.ImageAttachment) ActivePromptSnapshotOwnership {
        return .{ .images = images };
    }

    fn ensureSharedOwnership(
        self: *ActivePromptSnapshotOwnership,
        alloc: std.mem.Allocator,
    ) !?types.SnapshotFileOwnership {
        if (self.images.len == 0) return null;
        if (self.state == .preserved or self.state == .discarded) return null;
        if (self.shared_ownership) |ownership| return ownership;
        const ownership = (try SnapshotFileOwnershipState.create(alloc, self.images)).handle();
        self.shared_ownership = ownership;
        return ownership;
    }

    fn handoff(
        self: *ActivePromptSnapshotOwnership,
        alloc: std.mem.Allocator,
    ) !?types.SnapshotFileOwnership {
        if (self.state != .active or self.images.len == 0) return null;
        const ownership = (try self.ensureSharedOwnership(alloc)).?;
        self.state = .handed_off;
        return ownership;
    }

    fn preserve(self: *ActivePromptSnapshotOwnership) bool {
        if (self.images.len == 0) return false;
        switch (self.state) {
            .active => {
                if (self.shared_ownership) |ownership| {
                    ownership.transfer();
                    ownership.release();
                    self.shared_ownership = null;
                }
                self.state = .preserved;
                return true;
            },
            .handed_off => {
                if (self.shared_ownership) |ownership| ownership.transfer();
                return true;
            },
            .preserved => return true,
            .discarded => return false,
        }
    }

    fn deinit(self: *ActivePromptSnapshotOwnership) void {
        if (self.state == .active) {
            if (self.shared_ownership) |ownership| {
                ownership.release();
            } else {
                image_attachments.deleteUnreferencedImageSnapshots(self.images, &.{});
            }
            self.state = .discarded;
        }
    }
};

const SnapshotFileOwnershipState = struct {
    alloc: std.mem.Allocator,
    images: []types.ImageAttachment,
    references: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    transferred: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn create(
        alloc: std.mem.Allocator,
        images: []const types.ImageAttachment,
    ) !*SnapshotFileOwnershipState {
        const owned_images = try types.dupeImageAttachmentSlice(alloc, images);
        errdefer types.freeImageAttachmentSlice(alloc, owned_images);
        const state = try alloc.create(SnapshotFileOwnershipState);
        state.* = .{
            .alloc = alloc,
            .images = owned_images,
        };
        return state;
    }

    fn handle(self: *SnapshotFileOwnershipState) types.SnapshotFileOwnership {
        return .{
            .ctx = self,
            .retain_fn = retain,
            .release_fn = release,
            .transfer_fn = transfer,
        };
    }

    fn retain(raw: *anyopaque) void {
        const self: *SnapshotFileOwnershipState = @ptrCast(@alignCast(raw));
        _ = self.references.fetchAdd(1, .seq_cst);
    }

    fn release(raw: *anyopaque) void {
        const self: *SnapshotFileOwnershipState = @ptrCast(@alignCast(raw));
        if (self.references.fetchSub(1, .seq_cst) != 1) return;
        if (!self.transferred.load(.seq_cst)) {
            image_attachments.deleteUnreferencedImageSnapshots(self.images, &.{});
        }
        const alloc = self.alloc;
        types.freeImageAttachmentSlice(alloc, self.images);
        alloc.destroy(self);
    }

    fn transfer(raw: *anyopaque) void {
        const self: *SnapshotFileOwnershipState = @ptrCast(@alignCast(raw));
        self.transferred.store(true, .seq_cst);
    }
};

fn historyTurnImages(turn: types.HistoryTurn) []const types.ImageAttachment {
    return switch (turn) {
        .assistant => |value| value.user.images,
        .interrupted => |value| value.user.images,
        .compacted_summary => &.{},
    };
}

fn sameImageSnapshots(
    left: []const types.ImageAttachment,
    right: []const types.ImageAttachment,
) bool {
    if (left.len == 0 or left.len != right.len) return false;
    for (left) |image| {
        const other = image_attachments.findById(right, image.id) orelse return false;
        if (!optionalBytesEqual(image.snapshot_path, other.snapshot_path) or
            !optionalBytesEqual(image.snapshot_sha256, other.snapshot_sha256))
        {
            return false;
        }
    }
    return true;
}

fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

pub const PermissionSnapshot = struct {
    mode: types.PermissionMode,
};

pub const CommandOutputChunk = struct {
    lifecycle_id: ?types.ToolLifecycleId = null,
    stream: command_output_content.Stream,
    text: []u8,
};

pub const SteeringPresentationSnapshot = struct {
    messages: [][]u8 = &.{},
    pending_feedback: [][]u8 = &.{},
    waits_for_boundary: bool = false,

    pub fn deinit(self: *SteeringPresentationSnapshot, alloc: std.mem.Allocator) void {
        for (self.messages) |message| alloc.free(message);
        if (self.messages.len > 0) alloc.free(self.messages);
        for (self.pending_feedback) |message| alloc.free(message);
        if (self.pending_feedback.len > 0) alloc.free(self.pending_feedback);
        self.* = .{};
    }
};

const PreparedHistoryPropagation = struct {
    authorized_image_catalog: []types.ImageAttachment,
    snapshot_file_ownerships: ?[]types.SnapshotFileOwnership,
    added_snapshot_ownership: ?types.SnapshotFileOwnership,

    fn deinit(self: PreparedHistoryPropagation, alloc: std.mem.Allocator) void {
        types.freeImageAttachmentSlice(alloc, self.authorized_image_catalog);
        if (self.added_snapshot_ownership) |ownership| ownership.release();
        if (self.snapshot_file_ownerships) |ownerships| alloc.free(ownerships);
    }
};

pub const StateSnapshot = struct {
    processing: bool = false,
    active_turn_id: u64 = 0,
    queued_count: usize = 0,
    pending_event_count: usize = 0,
    cancel_requested: bool = false,
    cancel_continues_turn: bool = false,
    pending_permission_request: ?permission_request.OwnedPermissionRequest = null,
    pending_permission_review: ?PendingPermissionReview = null,
    pending_permission_any_time: bool = false,

    pub fn deinit(self: StateSnapshot, alloc: std.mem.Allocator) void {
        if (self.pending_permission_request) |request| {
            var owned = request;
            owned.deinit(alloc);
        }
    }
};

pub const PendingPermissionReview = struct {
    request_id: u64,
    review: *const diff_mod.FileReview,
};

pub const FinalizationFailure = struct {
    turn_id: u64,
    outcome: types.TurnPresentationOutcome,
};

pub const InteractiveAdmissionSnapshot = union(enum) {
    open,
    stopped,
    finalization_failed: FinalizationFailure,
};

pub const PermissionSubmissionResult = enum {
    accepted,
    stale,
    no_pending,
};

const OwnedQuestionOption = struct {
    label: []u8,
    description: ?[]u8 = null,
};

const OwnedQuestionEntry = struct {
    question: []u8,
    markdown: bool = false,
    options: []OwnedQuestionOption,
    submission: @FieldType(types.QuestionBatchEntry, "submission") = .none,
};

pub const QuestionResumeObserver = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque) void,
};

pub const QuestionPromptSource = enum {
    agent_question,
    route_recovery,
    mcp_elicitation,
};

const OwnedQuestionBatch = struct {
    entries: []OwnedQuestionEntry,
    source: QuestionPromptSource = .agent_question,
};

const QuestionResponse = union(enum) {
    pending,
    cancelled,
    answered: [][]u8,
};

pub const PendingQuestionBatchSnapshot = struct {
    entries: []types.QuestionBatchEntry,
    source: QuestionPromptSource = .agent_question,

    pub fn deinit(self: PendingQuestionBatchSnapshot, alloc: std.mem.Allocator) void {
        for (self.entries) |entry| {
            alloc.free(@constCast(entry.question));
            for (entry.options) |opt| {
                alloc.free(@constCast(opt.label));
                if (opt.description) |desc| alloc.free(@constCast(desc));
            }
            alloc.free(@constCast(entry.options));
        }
        alloc.free(self.entries);
    }
};

pub const ContextCompaction = struct {
    turn_id: u64 = 0,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn = null,
    retained_from: ?types.ContextHistoryCut = null,
    max_history_turns: usize = 0,
};

pub const ContextCompactionHandler = *const fn (*anyopaque, ContextCompaction) anyerror!void;

const HistoryPublication = struct {
    ctx: *anyopaque,
    commit_fn: *const fn (*anyopaque) anyerror!void,
    retained_from: ?types.ContextHistoryCut = null,

    fn commit(self: HistoryPublication) !void {
        try self.commit_fn(self.ctx);
    }
};

const ContextCompactionPublication = struct {
    ctx: *anyopaque,
    handler: ContextCompactionHandler,
    event: ContextCompaction,

    fn commit(raw: *anyopaque) !void {
        const self: *ContextCompactionPublication = @ptrCast(@alignCast(raw));
        try self.handler(self.ctx, self.event);
    }
};

const HistoryPublicationResponse = union(enum) {
    idle,
    waiting: u64,
    committed,
    failed: anyerror,
};

pub const RestartedPrompt = struct {
    turn_id: u64,
    author: MessageAuthor,
};

pub const WorkerEvent = union(enum) {
    begin_prompt: types.UserTurn,
    begin_prompt_with_skill_bindings: BeginPromptWithSkillBindings,
    begin_presented_prompt: u64,
    begin_resumed_prompt: RestartedPrompt,
    begin_continued_prompt: RestartedPrompt,
    append_user_feedback: []u8,
    append_agent_message: []u8,
    assistant_presentation: assistant_presentation.Event,
    notification: notification_contract.Notification,
    question_requested,
    open_model_picker,
    open_google_api_key_picker,
    semantic_notice: types.SemanticNotice,
    launch_effort_settled: types.ReasoningEffort,
    model_call: types.ModelCallRecord,
    route_recovery_status: types.RouteRecoveryStatus,
    clear_route_recovery_status,
    provider_resolved: []u8,
    api_status_text: []u8,
    credential_refreshed: credentials.Credential,
    command_output: CommandOutputChunk,
    command_output_complete: ?types.ToolLifecycleId,
    tool_lifecycle: types.ToolLifecycleEvent,
    turn_token_update: types.TurnTokenProgress,
    turn_phase_update: types.TurnPhaseUpdate,
    diff_block: diff_mod.DiffEntryPayload,
    context_compaction: ContextCompaction,
    finish_prompt: types.FinishedPrompt,
    session_grant: types.PermissionGrant,
    error_text: types.SemanticNotice,
    restore_failed_prompt: []u8,
};

pub const WorkerEventBatch = struct {
    events: std.ArrayList(WorkerEvent),
    cancelled_turn_id: ?u64,
    head_segment: ?HeadSegmentScan = null,
};

pub const HeadSegmentScan = union(enum) {
    turn: ?u64,
    settled: bool,

    pub const fresh: HeadSegmentScan = .{ .turn = null };
};

pub const continue_model_max_bytes: usize = durable_model.max_bytes;

pub const ContinueSelection = struct {
    provider: model_provider.ProviderId = .gateway,
    model_len: usize = 0,
    model: [continue_model_max_bytes]u8 = undefined,

    pub fn modelText(self: *const ContinueSelection) []const u8 {
        return self.model[0..self.model_len];
    }
};

pub const RestartPhase = struct {
    asked: std.atomic.Value(bool) = .init(false),

    pub fn waits(self: *const RestartPhase) bool {
        return self.asked.load(.seq_cst);
    }

    pub fn ask(self: *RestartPhase) void {
        self.asked.store(true, .seq_cst);
    }

    pub fn takeBack(self: *RestartPhase) bool {
        return self.asked.swap(false, .seq_cst);
    }
};

pub const WorkerRuntime = struct {
    worker_mutex: std.Io.Mutex = .init,
    worker_cond: std.Io.Condition = .init,
    trace_agent: ?[]const u8 = null,
    trace_registered: bool = false,
    queued_prompts: std.ArrayList(QueuedPrompt) = .empty,
    queued_history: []types.HistoryTurn = &.{},
    queued_context_compaction: ?ContextCompactionTask = null,
    active_context_compaction: bool = false,
    history_publication_response: HistoryPublicationResponse = .idle,
    worker_events: std.ArrayList(WorkerEvent) = .empty,
    head_segment: ?HeadSegmentScan = null,
    drain_continuation_due: bool = false,
    worker_processing: bool = false,
    turn_begins: ?*std.atomic.Value(u32) = null,
    began_work: bool = false,
    active_turn_id: u64 = 0,
    active_tool_calls: collections.StringArrayMap(void) = .empty,
    active_tool_allocator: ?std.mem.Allocator = null,
    tool_phase_step_id: ?u64 = null,
    worker_stop_requested: bool = false,
    finalization_failure: ?FinalizationFailure = null,
    worker_cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    turn_cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    recovery_continue_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    continue_selection: ?ContinueSelection = null,
    recovery_sign_in_closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    parent_may_continue: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    steering_cancel_turn_id: ?u64 = null,
    tool_yield_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    direct_steering_closed: bool = false,
    mail_nudged: bool = false,
    reserved_agent_messages: usize = 0,
    handed_off_turn_id: u64 = 0,
    turn_start_held: bool = false,
    commit_gate: bool = false,
    unacknowledged_finishes: u32 = 0,
    commit_gate_since_ms: i64 = 0,
    commit_gate_logged: bool = false,
    queued_history_owed: u32 = 0,
    session_transition_held: bool = false,
    accepted_input_hooks: ?AcceptedInputHooks = null,
    restart_phase: ?*RestartPhase = null,
    yield_released: bool = false,
    yield_held: bool = false,
    yield_nudged: bool = false,
    next_permission_request_id: u64 = 1,
    pending_permission_response: ?permission_request.OwnedPermissionResponse = null,
    pending_permission_request_shared: ?permission_request.OwnedPermissionRequest = null,
    pending_permission_review: ?*const diff_mod.FileReview = null,
    pending_permission_waiting: bool = false,
    permission_waits: std.atomic.Value(u32) = .init(0),
    permission_requests_in_line: std.atomic.Value(u32) = .init(0),
    pending_permission_any_time: bool = false,
    question_waits: std.atomic.Value(u32) = .init(0),
    hands_back_leftover_feedback: bool = false,
    held_back_feedback: std.ArrayList(QueuedPrompt) = .empty,
    lost_parent_steering: usize = 0,
    typed_this_turn: std.ArrayList([]u8) = .empty,
    typed_turn_id: u64 = 0,
    pending_question_shared: ?OwnedQuestionBatch = null,
    pending_question_response: QuestionResponse = .pending,
    agent_turn_settings: AgentTurnSettings = .{},
    active_agent_turn_settings: ?AgentTurnSettings = null,
    active_turn_selection: ?ActiveTurnSelection = null,
    active_context_snapshot: ?*const context_contract.GatheredContextSnapshot = null,
    active_prompt_snapshot_ownership: ?*ActivePromptSnapshotOwnership = null,
    preserve_prompt_snapshot_turn_id: ?u64 = null,

    compaction_presentation: compaction_activity.State = .{},

    pub fn beginCompactionActivity(self: *WorkerRuntime, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.compaction_presentation.begin(origin, turn_id, io_mod.milliTimestamp());
    }

    pub fn rejectCompactionActivity(self: *WorkerRuntime, outcome: compaction_activity.Outcome) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.compaction_presentation.snapshot.operation) |op| if (op.active()) return;
        const now = io_mod.milliTimestamp();
        const id = self.compaction_presentation.begin(.manual, null, now);
        self.compaction_presentation.settle(id, .{ .outcome = outcome }, now);
    }

    pub fn runCompactionActivity(self: *WorkerRuntime, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.compaction_presentation.running(id, stage);
    }

    pub fn askedCompactionActivity(self: *WorkerRuntime, id: compaction_activity.OperationId) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.compaction_presentation.asked(id, io_mod.milliTimestamp());
    }

    pub fn observeCompactionActivity(self: *WorkerRuntime, now_ms: i64) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.compaction_presentation.observed(now_ms);
    }

    pub fn writtenCompactionActivity(self: *WorkerRuntime, id: compaction_activity.OperationId, percent: u8) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.compaction_presentation.written(id, percent, io_mod.milliTimestamp());
    }

    pub fn settleCompactionActivity(self: *WorkerRuntime, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.compaction_presentation.settle(id, feedback, io_mod.milliTimestamp());
    }

    pub fn compactionActivitySnapshot(self: *WorkerRuntime) compaction_activity.Snapshot {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.compaction_presentation.snapshot;
    }

    pub fn dismissCompactionActivity(self: *WorkerRuntime, id: compaction_activity.OperationId, revision: u64) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.compaction_presentation.dismiss(id, revision);
    }

    pub fn expireCompactionActivity(self: *WorkerRuntime, id: compaction_activity.OperationId, revision: u64, now_ms: i64) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.compaction_presentation.expire(id, revision, now_ms);
    }

    fn stopCompactionActivityLocked(self: *WorkerRuntime) void {
        const op = self.compaction_presentation.snapshot.operation orelse return;
        if (op.turn_id != self.active_turn_id or !self.worker_processing) return;
        self.compaction_presentation.stopping(op.id);
    }

    fn finishCompactionActivityLocked(self: *WorkerRuntime, turn_id: u64) void {
        const op = self.compaction_presentation.snapshot.operation orelse return;
        if (op.turn_id != turn_id or !op.active()) return;
        compactor.traceLog(true, "unsettled operation at worker finish turn_id={d}", .{turn_id});
        var feedback = compaction_activity.failure(
            if (self.isCancelRequested()) error.Cancelled else error.CompactionInterrupted,
            op.stage(),
            self.isCancelRequested(),
        );
        if (op.stage() == .publication) feedback.publication = .uncertain;
        self.compaction_presentation.settle(op.id, feedback, io_mod.milliTimestamp());
    }

    fn queuedWorkCountLocked(self: *const WorkerRuntime) usize {
        return self.queued_prompts.items.len +
            @intFromBool(self.queued_context_compaction != null);
    }

    pub fn deinit(self: *WorkerRuntime, alloc: std.mem.Allocator) void {
        if (self.pending_permission_response) |response| {
            self.discardPermissionResponse(response, "deinit");
        }
        self.pending_permission_response = null;
        if (self.pending_permission_request_shared) |*request| request.deinit(alloc);
        self.pending_permission_request_shared = null;
        self.pending_permission_review = null;
        freeOwnedQuestionBatchOpt(alloc, self.pending_question_shared);
        self.pending_question_shared = null;
        freeQuestionResponse(alloc, self.pending_question_response);
        self.pending_question_response = .pending;

        for (self.queued_prompts.items) |prompt| discardQueuedPrompt(alloc, prompt, &.{});
        self.queued_prompts.deinit(alloc);
        for (self.held_back_feedback.items) |prompt| freeQueuedPrompt(alloc, prompt);
        self.held_back_feedback.deinit(alloc);
        for (self.typed_this_turn.items) |line| alloc.free(line);
        self.typed_this_turn.deinit(alloc);
        types.freeHistoryTurnSlice(alloc, self.queued_history);
        if (self.queued_context_compaction) |task| freeContextCompactionTask(alloc, task);

        self.clearActiveToolCallsLocked();
        self.continue_selection = null;

        for (self.worker_events.items) |event| freeWorkerEvent(alloc, event);
        self.worker_events.deinit(alloc);

        self.agent_turn_settings.deinit(alloc);
    }

    pub fn adoptTurnSettings(self: *WorkerRuntime, alloc: std.mem.Allocator, settings: AgentTurnSettings) void {
        self.agent_turn_settings.deinit(alloc);
        self.agent_turn_settings = settings;
        for (self.queued_prompts.items) |*prompt| {
            prompt.agent_settings.provider_order = settings.provider_order;
            prompt.agent_settings.provider_strict = settings.provider_strict;
            prompt.agent_settings.review_model = settings.review_model;
        }
    }

    pub fn requestStop(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        self.worker_stop_requested = true;
        if (self.queued_context_compaction) |task| {
            if (task.operation_id) |id| self.compaction_presentation.settle(id, .{ .outcome = .cancelled }, io_mod.milliTimestamp());
        }
        self.stopCompactionActivityLocked();
        self.worker_cond.broadcast(io_mod.getIo());
        self.worker_mutex.unlock(io_mod.getIo());
    }

    pub fn requestShutdown(self: *WorkerRuntime) void {
        self.markExplicitCancellation();
        self.requestStop();
    }

    pub fn requestTurnCancel(self: *WorkerRuntime) void {
        self.requestCancel();
        self.cancelApprovalTurn();
        if (self.cancelPendingQuestionBatch()) {
            debug_trace.logf("worker", "pending question cancelled reason=turn_cancel", .{});
        }
    }

    pub fn requestCancel(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        const processing = if (self.worker_processing) "true" else "false";
        const queued = self.queuedWorkCountLocked();
        debug_trace.logf("worker", "cancel requested processing={s} queued={d}", .{ processing, queued });
        debug_trace.eventf("interrupt", "cancel_requested", .{}, "processing={s} queued={d} active_tool_known=false", .{ processing, queued });
        self.markExplicitCancellationLocked();
    }

    fn markExplicitCancellation(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.markExplicitCancellationLocked();
    }

    fn markExplicitCancellationLocked(self: *WorkerRuntime) void {
        self.steering_cancel_turn_id = null;
        self.clearHandoffLocked();
        self.turn_cancel_requested.store(true, .seq_cst);
        self.worker_cancel_requested.store(true, .seq_cst);
        self.stopCompactionActivityLocked();
        self.worker_cond.broadcast(io_mod.getIo());
    }

    fn clearHandoffLocked(self: *WorkerRuntime) void {
        if (self.handed_off_turn_id == self.active_turn_id) self.handed_off_turn_id = 0;
    }

    pub fn requestInteractiveCancel(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        const steering_pending = for (self.queued_prompts.items) |prompt| {
            if (prompt.delivery.activeTurnId() == self.active_turn_id or
                prompt.delivery.isContinuation()) break true;
        } else false;
        debug_trace.logf("worker", "cancel requested processing={s} queued={d} steering_pending={s}", .{
            if (self.worker_processing) "true" else "false",
            self.queuedWorkCountLocked(),
            if (steering_pending) "true" else "false",
        });
        debug_trace.eventf("interrupt", "cancel_requested", .{}, "processing={s} queued={d} steering_pending={s} active_tool_known=false", .{
            if (self.worker_processing) "true" else "false",
            self.queuedWorkCountLocked(),
            if (steering_pending) "true" else "false",
        });
        self.steering_cancel_turn_id = null;
        self.clearHandoffLocked();
        self.turn_cancel_requested.store(true, .seq_cst);
        self.worker_cancel_requested.store(true, .seq_cst);
        self.stopCompactionActivityLocked();
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn cancelApprovalTurn(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        self.steering_cancel_turn_id = null;
        self.clearHandoffLocked();
        self.turn_cancel_requested.store(true, .seq_cst);
        self.worker_cancel_requested.store(true, .seq_cst);
        self.stopCompactionActivityLocked();
        _ = self.resolvePendingPermissionLocked(
            permission_request.OwnedPermissionResponse.init(
                std.heap.c_allocator,
                .deny,
                null,
            ),
        );
    }

    pub fn isCancelRequested(self: *const WorkerRuntime) bool {
        return self.worker_cancel_requested.load(.seq_cst);
    }

    pub fn isTurnCancelRequested(self: *const WorkerRuntime) bool {
        return self.turn_cancel_requested.load(.seq_cst);
    }

    pub fn requestRecoveryContinue(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.began_work = true;
        self.recovery_continue_requested.store(true, .seq_cst);
    }

    pub fn requestRecoverySignInClosed(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.began_work = true;
        self.recovery_sign_in_closed.store(true, .seq_cst);
    }

    pub fn markBeganWork(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.began_work = true;
    }

    pub fn cancellationStopsTurn(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.worker_cancel_requested.load(.seq_cst) and
            self.steering_cancel_turn_id != self.active_turn_id;
    }

    pub fn turnEndsByExplicitCancel(self: *WorkerRuntime, turn_id: u64) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return turn_id != 0 and
            turn_id == self.active_turn_id and
            self.worker_cancel_requested.load(.seq_cst) and
            self.steering_cancel_turn_id != turn_id and
            self.handed_off_turn_id != turn_id;
    }

    pub fn pushEvent(self: *WorkerRuntime, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        const owned = try dupeWorkerEvent(alloc, event);
        errdefer freeWorkerEvent(alloc, owned);
        try self.pushOwnedEvent(alloc, owned);
    }

    pub fn pushOwnedEvent(self: *WorkerRuntime, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        try self.worker_events.ensureUnusedCapacity(alloc, 1);
        var tool_transition = try self.prepareActiveToolTransitionLocked(alloc, event);
        errdefer tool_transition.deinit(alloc);
        self.worker_events.appendAssumeCapacity(event);
        if (self.commit_gate and event == .finish_prompt) self.noteFinishPushedLocked();
        if (self.trace_agent) |agent| {
            if (!self.trace_registered) {
                self.trace_registered = true;
                debug_trace.eventf("host", "agent_registered", .{}, "agent={s} parent=none", .{agent});
            }
            debug_trace.eventf("host", "agent_event_queued", .{}, "agent={s} kind={s}", .{ agent, traceKind(event) });
        }
        self.applyActiveToolTransitionLocked(tool_transition);
        self.applyToolBoundaryPhaseLocked(event);
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn prependOwnedEvents(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        events: []const WorkerEvent,
    ) !void {
        if (events.len == 0) return;
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        try self.worker_events.insertSlice(alloc, 0, events);
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn prependOwnedEventsForBudget(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        events: []const WorkerEvent,
        head_segment: ?HeadSegmentScan,
    ) !void {
        if (events.len == 0) return;
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        try self.worker_events.insertSlice(alloc, 0, events);
        self.head_segment = head_segment;
        self.drain_continuation_due = true;
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn takeDrainContinuationDue(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        defer self.drain_continuation_due = false;
        return self.drain_continuation_due;
    }

    pub fn pushTurnFinished(self: *WorkerRuntime, alloc: std.mem.Allocator, event: types.TurnFinished) !void {
        std.debug.assert(event.turn_id != 0);

        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.worker_events.append(alloc, .{ .tool_lifecycle = .{
            .turn_finished = event,
        } }) catch {
            self.latchFinalizationFailureLocked(.{
                .turn_id = event.turn_id,
                .outcome = event.outcome,
            });
            return error.TurnFinalizationDeliveryFailed;
        };
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn latchFinalizationFailure(self: *WorkerRuntime, failure: FinalizationFailure) void {
        std.debug.assert(failure.turn_id != 0);

        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.latchFinalizationFailureLocked(failure);
    }

    fn latchFinalizationFailureLocked(self: *WorkerRuntime, failure: FinalizationFailure) void {
        if (self.finalization_failure == null) {
            self.finalization_failure = failure;
        } else {
            debug_trace.logf(
                "worker",
                "duplicate finalization failure ignored turn_id={d} first_turn_id={d}",
                .{ failure.turn_id, self.finalization_failure.?.turn_id },
            );
        }
        self.worker_stop_requested = true;
        self.steering_cancel_turn_id = null;
        self.turn_cancel_requested.store(true, .seq_cst);
        self.worker_cancel_requested.store(true, .seq_cst);
        self.stopCompactionActivityLocked();
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn interactiveAdmissionSnapshot(self: *WorkerRuntime) InteractiveAdmissionSnapshot {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        if (self.finalization_failure) |failure| {
            return .{ .finalization_failed = failure };
        }
        if (self.worker_stop_requested) return .stopped;
        return .open;
    }

    pub fn takeEventBatch(self: *WorkerRuntime) WorkerEventBatch {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        const events = self.worker_events;
        self.worker_events = .empty;
        defer self.head_segment = null;
        return .{
            .events = events,
            .cancelled_turn_id = if (self.worker_cancel_requested.load(.seq_cst) and
                self.active_turn_id != 0 and
                self.steering_cancel_turn_id != self.active_turn_id)
                self.active_turn_id
            else
                null,
            .head_segment = self.head_segment,
        };
    }

    pub fn hasPendingEvents(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.worker_events.items.len > 0;
    }

    pub fn hasPendingModelPicker(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        for (self.worker_events.items) |event| {
            switch (event) {
                .open_model_picker => return true,
                else => {},
            }
        }
        return false;
    }

    pub fn takeEvents(self: *WorkerRuntime) std.ArrayList(WorkerEvent) {
        return self.takeEventBatch().events;
    }

    pub fn enqueuePrompt(self: *WorkerRuntime, alloc: std.mem.Allocator, prompt: QueuedPrompt) !void {
        try self.admitPrompt(alloc, prompt, false);
    }

    pub fn admitInteractivePrompt(self: *WorkerRuntime, alloc: std.mem.Allocator, prompt: QueuedPrompt) !void {
        try self.admitPrompt(alloc, prompt, true);
    }

    pub fn admitActiveSteering(self: *WorkerRuntime, alloc: std.mem.Allocator, prompt: QueuedPrompt) !bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.worker_processing or self.active_turn_id == 0 or
            self.direct_steering_closed or self.worker_stop_requested or
            self.worker_cancel_requested.load(.seq_cst) or self.olderMailWaitsLocked()) return false;
        var queued = prompt;
        queued.delivery = .{ .active_turn = self.active_turn_id };
        try self.enqueuePromptLocked(alloc, queued);
        self.requestToolYieldForLocked(queued);
        return true;
    }

    fn requestToolYieldForLocked(self: *WorkerRuntime, queued: QueuedPrompt) void {
        if (queued.delivery.activeTurnId() != self.active_turn_id) return;
        if (!yieldsRunningTools(queued)) return;
        if (!self.hasActiveToolBoundaryLocked() or self.compactionInFlightLocked()) return;
        self.tool_yield_requested.store(true, .seq_cst);
        debug_trace.eventf("worker", "steering_tool_yield_requested", .{ .turn_id = self.active_turn_id }, "queued_turn_id={d} author={s} active_tools={d}", .{ queued.turn_id, @tagName(queued.author), self.active_tool_calls.count() });
    }

    pub fn postMail(self: *WorkerRuntime, alloc: std.mem.Allocator, prompt: QueuedPrompt) !void {
        return self.postMailWith(alloc, prompt, false);
    }

    pub fn postReservedMail(self: *WorkerRuntime, alloc: std.mem.Allocator, prompt: QueuedPrompt) !void {
        return self.postMailWith(alloc, prompt, true);
    }

    fn postMailWith(self: *WorkerRuntime, alloc: std.mem.Allocator, prompt: QueuedPrompt, reserved: bool) !void {
        var queued = prompt;
        if (queued.turn_id == 0) queued.turn_id = debug_trace.nextTurnId();
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (reserved and self.reserved_agent_messages > 0) self.reserved_agent_messages -= 1;
        if (self.finalization_failure != null) return error.TurnFinalizationDeliveryFailed;
        if (self.worker_stop_requested) return error.WorkerStopped;
        if (!reserved and queued.mail == .message and self.agentMessageCountLocked() >= agent_frame.queue_cap) {
            return error.QueueFull;
        }
        const joins = self.worker_processing and self.active_turn_id != 0 and
            !self.direct_steering_closed and !self.worker_cancel_requested.load(.seq_cst) and
            !self.olderMailWaitsLocked();
        queued.delivery = if (joins) .{ .active_turn = self.active_turn_id } else .continuation;
        queued.agent_settings = self.agent_turn_settings;
        try self.enqueuePromptLocked(alloc, queued);
        debug_trace.eventf("worker", "mail_posted", .{ .turn_id = self.active_turn_id }, "worker={x} mail={s} delivery={s}", .{ @intFromPtr(self), @tagName(queued.mail), if (joins) "joined" else "waits" });
    }

    pub fn queuedMailJoinsTurn(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        const joins = joins: {
            for (self.queued_prompts.items) |prompt| {
                if (self.joinsActiveTurnLocked(prompt)) break :joins true;
            }
            break :joins false;
        };
        debug_trace.eventf("worker", "mail_joins_checked", .{ .turn_id = self.active_turn_id }, "worker={x} joins={}", .{ @intFromPtr(self), joins });
        return joins;
    }

    pub fn queuedAuthors(self: *WorkerRuntime) std.EnumSet(MessageAuthor) {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        var joining: std.EnumSet(MessageAuthor) = .empty;
        var waiting: std.EnumSet(MessageAuthor) = .empty;
        for (self.queued_prompts.items) |prompt| {
            waiting.insert(prompt.author);
            if (self.joinsActiveTurnLocked(prompt)) joining.insert(prompt.author);
        }
        return if (joining.count() > 0) joining else waiting;
    }

    fn joinsActiveTurnLocked(self: *const WorkerRuntime, prompt: QueuedPrompt) bool {
        if (!self.worker_processing or self.active_turn_id == 0) return false;
        return prompt.delivery.activeTurnId() == self.active_turn_id;
    }

    pub fn agentMessageCount(self: *WorkerRuntime) usize {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.agentMessageCountLocked();
    }

    pub fn reserveAgentMessage(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.agentMessageCountLocked() >= agent_frame.queue_cap) return false;
        self.reserved_agent_messages += 1;
        return true;
    }

    pub fn releaseAgentMessage(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.reserved_agent_messages > 0) self.reserved_agent_messages -= 1;
    }

    fn agentMessageCountLocked(self: *const WorkerRuntime) usize {
        var count = self.reserved_agent_messages;
        for (self.queued_prompts.items) |prompt| count += @intFromBool(prompt.mail == .message);
        return count;
    }

    pub fn handedOff(self: *WorkerRuntime, turn_id: u64) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return turn_id != 0 and self.handed_off_turn_id == turn_id;
    }

    pub const PostWake = enum {
        posted,
        nudged,
        nudged_for_restart,
        stopped,
    };

    pub fn takeQueuedPrompt(self: *WorkerRuntime, alloc: std.mem.Allocator) ?QueuedPrompt {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.queued_prompts.items.len == 0) return null;
        const prompt = self.queued_prompts.orderedRemove(0);
        if (self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        debug_trace.eventf("worker", "queued_prompt_taken", .{ .turn_id = prompt.turn_id }, "worker={x} mail={s} remaining={d}", .{ @intFromPtr(self), @tagName(prompt.mail), self.queued_prompts.items.len });
        return prompt;
    }

    pub fn discardQueuedWhere(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        context: anytype,
        comptime drop: fn (@TypeOf(context), usize, *const QueuedPrompt) bool,
    ) usize {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        var dropped: usize = 0;
        var index: usize = 0;
        var place: usize = 0;
        while (index < self.queued_prompts.items.len) : (place += 1) {
            if (!drop(context, place, &self.queued_prompts.items[index])) {
                index += 1;
                continue;
            }
            if (comptime runtime_profile.host.durable_sessions) {
                if (self.queued_prompts.items[index].input_id) |input_id| {
                    if (self.accepted_input_hooks) |hooks| hooks.record_withdrawn(hooks.ctx, input_id);
                }
            }
            const prompt = self.queued_prompts.orderedRemove(index);
            debug_trace.eventf("worker", "queued_prompt_discarded", .{ .turn_id = prompt.turn_id }, "worker={x} mail={s} remaining={d}", .{ @intFromPtr(self), @tagName(prompt.mail), self.queued_prompts.items.len });
            discardQueuedPrompt(alloc, prompt, &.{});
            dropped += 1;
        }
        if (dropped > 0 and self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        return dropped;
    }

    pub fn takeQueuedPromptForTurn(self: *WorkerRuntime, alloc: std.mem.Allocator, turn_id: u64) ?QueuedPrompt {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.queued_prompts.items.len == 0 or self.worker_processing or self.worker_stop_requested) return null;
        const prompt = self.queued_prompts.orderedRemove(0);
        if (self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        self.direct_steering_closed = false;
        self.turn_cancel_requested.store(false, .seq_cst);
        self.worker_cancel_requested.store(false, .seq_cst);
        self.worker_processing = true;
        self.began_work = true;
        self.noteTurnBegins();
        self.active_turn_id = turn_id;
        self.tool_phase_step_id = null;
        self.clearToolYieldLocked();
        debug_trace.eventf("worker", "queued_prompt_taken", .{ .turn_id = turn_id }, "worker={x} mail={s} remaining={d} marked=true", .{ @intFromPtr(self), @tagName(prompt.mail), self.queued_prompts.items.len });
        return prompt;
    }

    pub fn nudgeWaiter(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.mail_nudged = true;
        self.yield_nudged = false;
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn waitForPostOrNudge(self: *WorkerRuntime) PostWake {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        while (self.queued_prompts.items.len == 0) {
            if (self.worker_stop_requested or self.worker_cancel_requested.load(.seq_cst)) return .stopped;
            if (self.mail_nudged) return self.takeNudgeLocked();
            self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex) catch return .stopped;
        }
        self.mail_nudged = false;
        self.yield_nudged = false;
        return .posted;
    }

    fn takeNudgeLocked(self: *WorkerRuntime) PostWake {
        const for_restart = self.yield_nudged;
        self.mail_nudged = false;
        self.yield_nudged = false;
        return if (for_restart) .nudged_for_restart else .nudged;
    }

    pub fn waitForPostOrNudgeTimeout(self: *WorkerRuntime, timeout: std.Io.Timeout) ?PostWake {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        while (self.queued_prompts.items.len == 0) {
            if (self.worker_stop_requested or self.worker_cancel_requested.load(.seq_cst)) return .stopped;
            if (self.mail_nudged) return self.takeNudgeLocked();
            self.worker_cond.waitTimeout(io_mod.getIo(), &self.worker_mutex, timeout) catch |err| return switch (err) {
                error.Timeout => null,
                else => .stopped,
            };
        }
        self.mail_nudged = false;
        self.yield_nudged = false;
        return .posted;
    }

    const JoinedMailWake = enum {
        joined,
        woken,
        timed_out,
        interrupted,
        closed,
        behind,
    };

    pub fn waitForJoinedMail(self: *WorkerRuntime, turn_id: u64, timeout: std.Io.Timeout) JoinedMailWake {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.joinedMailWakeLocked(turn_id)) |wake| return wake;
        debug_trace.eventf("worker", "handoff_mail_wait", .{ .turn_id = turn_id }, "worker={x} state=begin", .{@intFromPtr(self)});
        self.worker_cond.waitTimeout(io_mod.getIo(), &self.worker_mutex, timeout) catch |err| switch (err) {
            error.Timeout => return .timed_out,
            else => return .interrupted,
        };
        return self.joinedMailWakeLocked(turn_id) orelse .woken;
    }

    fn joinedMailWakeLocked(self: *const WorkerRuntime, turn_id: u64) ?JoinedMailWake {
        if (self.worker_stop_requested or self.worker_cancel_requested.load(.seq_cst)) return .interrupted;
        if (!self.worker_processing or self.active_turn_id != turn_id or self.direct_steering_closed) return .closed;
        for (self.queued_prompts.items) |prompt| {
            if (self.joinsActiveTurnLocked(prompt)) return .joined;
        }
        if (self.olderMailWaitsLocked()) return .behind;
        return null;
    }

    pub fn enqueueContextCompaction(
        self: *WorkerRuntime,
        task: ContextCompactionTask,
    ) !void {
        var queued = task;
        if (queued.turn_id == 0) queued.turn_id = debug_trace.nextTurnId();

        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.finalization_failure != null) return error.TurnFinalizationDeliveryFailed;
        if (self.worker_stop_requested) return error.WorkerStopped;
        if (self.worker_processing or self.queued_prompts.items.len > 0 or
            self.queued_context_compaction != null)
        {
            return error.WorkerBusy;
        }
        if (queued.operation_id == null) queued.operation_id = self.compaction_presentation.begin(.manual, queued.turn_id, io_mod.milliTimestamp());
        self.compaction_presentation.queued(queued.operation_id.?, queued.turn_id, io_mod.milliTimestamp());
        self.queued_context_compaction = queued;
        debug_trace.eventf(
            "worker",
            "context_compaction_enqueue",
            .{ .turn_id = queued.turn_id },
            "queue_depth=1",
            .{},
        );
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn contextCompactionStatus(self: *WorkerRuntime) ContextCompactionStatus {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.active_context_compaction) return .running;
        if (self.queued_context_compaction != null) return .queued;
        return .idle;
    }

    pub fn cancelContextCompaction(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
    ) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        if (self.queued_context_compaction) |task| {
            self.queued_context_compaction = null;
            if (task.operation_id) |id| self.compaction_presentation.settle(id, .{ .outcome = .cancelled }, io_mod.milliTimestamp());
            self.worker_cond.broadcast(io_mod.getIo());
            self.worker_mutex.unlock(io_mod.getIo());
            freeContextCompactionTask(alloc, task);
            debug_trace.eventf(
                "context_compaction",
                "cancelled",
                .{},
                "phase=queued",
                .{},
            );
            return true;
        }
        if (self.active_context_compaction) {
            self.turn_cancel_requested.store(true, .seq_cst);
            self.worker_cancel_requested.store(true, .seq_cst);
            self.stopCompactionActivityLocked();
            self.worker_cond.broadcast(io_mod.getIo());
            self.worker_mutex.unlock(io_mod.getIo());
            debug_trace.eventf(
                "context_compaction",
                "cancel_requested",
                .{},
                "phase=running",
                .{},
            );
            return true;
        }
        self.worker_mutex.unlock(io_mod.getIo());
        return false;
    }

    fn admitPrompt(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        prompt: QueuedPrompt,
        steer_if_active: bool,
    ) !void {
        var queued = prompt;
        if (queued.turn_id == 0) queued.turn_id = debug_trace.nextTurnId();

        self.worker_mutex.lockUncancelable(io_mod.getIo());
        if (self.finalization_failure != null) {
            self.worker_mutex.unlock(io_mod.getIo());
            return error.TurnFinalizationDeliveryFailed;
        }
        if (self.worker_stop_requested) {
            self.worker_mutex.unlock(io_mod.getIo());
            return error.WorkerStopped;
        }
        if (queued.resumed.checkpoint != null and
            !recoveryContinuationAdmission(
                self.worker_processing,
                self.queuedWorkCountLocked(),
            ))
        {
            self.worker_mutex.unlock(io_mod.getIo());
            return error.RecoveryBusy;
        }
        const accepted_hooks: ?AcceptedInputHooks = if (comptime runtime_profile.host.durable_sessions) self.accepted_input_hooks else null;
        self.worker_mutex.unlock(io_mod.getIo());

        if (comptime runtime_profile.host.durable_sessions) {
            if (queued.input_id == null and
                queued.author == .user and
                queued.work_id == null and
                queued.resumed.checkpoint == null and
                queued.resumed.request == null)
            {
                if (accepted_hooks) |hooks| {
                    if (hooks.record_accepted(hooks.ctx, queued.prompt, queued.images)) |input_id| {
                        queued.input_id = input_id;
                    } else {
                        debug_trace.eventf(
                            "worker",
                            "accepted_input_unrecorded",
                            .{ .turn_id = queued.turn_id },
                            "kind={s} bytes={d} reason=record_failed",
                            .{ @tagName(queued.author), queued.prompt.len },
                        );
                    }
                } else {
                    debug_trace.eventf(
                        "worker",
                        "accepted_input_unrecorded",
                        .{ .turn_id = queued.turn_id },
                        "kind={s} bytes={d} reason=no_hook",
                        .{ @tagName(queued.author), queued.prompt.len },
                    );
                }
            }
        }

        self.worker_mutex.lockUncancelable(io_mod.getIo());
        var locked = true;
        defer if (locked) self.worker_mutex.unlock(io_mod.getIo());
        if (self.finalization_failure != null) {
            self.worker_mutex.unlock(io_mod.getIo());
            locked = false;
            withdrawUnadmittedInput(accepted_hooks, queued.input_id);
            return error.TurnFinalizationDeliveryFailed;
        }
        if (self.worker_stop_requested) {
            self.worker_mutex.unlock(io_mod.getIo());
            locked = false;
            withdrawUnadmittedInput(accepted_hooks, queued.input_id);
            return error.WorkerStopped;
        }
        if (queued.resumed.checkpoint != null and
            !recoveryContinuationAdmission(
                self.worker_processing,
                self.queuedWorkCountLocked(),
            ))
        {
            self.worker_mutex.unlock(io_mod.getIo());
            locked = false;
            withdrawUnadmittedInput(accepted_hooks, queued.input_id);
            return error.RecoveryBusy;
        }
        queued.agent_settings = self.agent_turn_settings;
        var interrupt_after_admission = false;
        var yields_running_tool = false;
        const explicitly_cancelled = self.worker_cancel_requested.load(.seq_cst) and
            self.steering_cancel_turn_id != self.active_turn_id;
        const older_waits = self.olderMailWaitsLocked();
        if (steer_if_active and self.worker_processing and self.active_turn_id != 0 and
            !explicitly_cancelled and !older_waits)
        {
            queued.delivery = .{ .active_turn = self.active_turn_id };
            interrupt_after_admission = !self.hasSteeringWaitBoundaryLocked();
            yields_running_tool = !interrupt_after_admission;
        } else if (steer_if_active and older_waits and sameTurnSteeringEligible(queued)) {
            queued.delivery = .continuation;
            debug_trace.eventf("worker", "steering_behind_waiting", .{ .turn_id = self.active_turn_id }, "queued_turn_id={d} queue_depth={d}", .{ queued.turn_id, self.queuedWorkCountLocked() });
        }
        self.enqueuePromptLocked(alloc, queued) catch |err| {
            self.worker_mutex.unlock(io_mod.getIo());
            locked = false;
            withdrawUnadmittedInput(accepted_hooks, queued.input_id);
            return err;
        };
        if (yields_running_tool) self.requestToolYieldForLocked(queued);
        if (steer_if_active and self.worker_processing) {
            debug_trace.eventf("worker", "steering_admission", .{ .turn_id = self.active_turn_id }, "queued_turn_id={d} targeted={} plain={} tool_boundary={} compaction_active={} interrupt_model={}", .{ queued.turn_id, queued.delivery.activeTurnId() == self.active_turn_id, sameTurnSteeringEligible(queued), self.hasActiveToolBoundaryLocked(), self.compactionInFlightLocked(), interrupt_after_admission });
        }
        if (interrupt_after_admission) {
            const joins = sameTurnSteeringEligible(queued);
            self.steering_cancel_turn_id = if (joins) self.active_turn_id else null;
            if (!joins) self.handed_off_turn_id = self.active_turn_id;
            self.worker_cancel_requested.store(true, .seq_cst);
        }
    }

    fn withdrawUnadmittedInput(accepted_hooks: ?AcceptedInputHooks, maybe_id: ?u64) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        const input_id = maybe_id orelse return;
        const hooks = accepted_hooks orelse return;
        hooks.record_withdrawn(hooks.ctx, input_id);
    }

    fn previewsAsSteering(prompt: QueuedPrompt) bool {
        if (prompt.author == .child) return false;
        if (prompt.user_prompt_already_presented or prompt.resumed.checkpoint != null) return false;
        if (prompt.resumed.request != null or prompt.resumed.stop != null) return false;
        return true;
    }

    fn yieldsRunningTools(prompt: QueuedPrompt) bool {
        return prompt.author != .child;
    }

    fn clearToolYieldLocked(self: *WorkerRuntime) void {
        self.tool_yield_requested.store(false, .seq_cst);
    }

    fn sameTurnSteeringEligible(prompt: QueuedPrompt) bool {
        return prompt.images.len == 0 and
            prompt.skill_bindings.len == 0 and
            prompt.skill_display_spans.len == 0;
    }

    fn olderMailWaitsLocked(self: *const WorkerRuntime) bool {
        for (self.queued_prompts.items) |prompt| {
            if (prompt.delivery.activeTurnId() != self.active_turn_id) return true;
        }
        return false;
    }

    fn enqueuePromptLocked(self: *WorkerRuntime, alloc: std.mem.Allocator, queued_value: QueuedPrompt) !void {
        if (self.stopsForRestart() and fromAnotherAgent(queued_value)) {
            debug_trace.eventf("worker", "message_refused", .{ .turn_id = self.active_turn_id }, "reason=upgrade_restart author={s} mail={s}", .{ @tagName(queued_value.author), @tagName(queued_value.mail) });
            return error.ReceiverRestarting;
        }
        var queued = queued_value;
        std.debug.assert(queued.attached_files.isEmpty());
        if (self.hands_back_leftover_feedback and !queued.delivery.isSteering()) self.handBackLeftoverFeedbackLocked(alloc);
        try self.queued_prompts.ensureUnusedCapacity(alloc, 1);
        const supplied_history = queued.history;
        queued.history = &.{};
        if (self.queued_prompts.items.len == 0) {
            std.debug.assert(self.queued_history.len == 0);
            self.queued_history = supplied_history;
            self.queued_history_owed = if (queued.delivery.activeTurnId() == null) self.unacknowledged_finishes else 0;
        } else {
            types.freeHistoryTurnSlice(alloc, supplied_history);
        }
        self.queued_prompts.appendAssumeCapacity(queued);
        debug_trace.logf(
            "worker",
            "queued prompt bytes={d} queue_depth={d} fast_mode={s} effort={s}",
            .{ queued.prompt.len, self.queuedWorkCountLocked(), if (queued.agent_settings.fast_mode) "true" else "false", queued.agent_settings.effort.label() },
        );
        debug_trace.eventf(
            "worker",
            "prompt_enqueue",
            .{ .turn_id = queued.turn_id },
            "prompt_bytes={d} queue_depth={d} fast_mode={s} effort={s}",
            .{ queued.prompt.len, self.queuedWorkCountLocked(), if (queued.agent_settings.fast_mode) "true" else "false", queued.agent_settings.effort.label() },
        );
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn hasPendingPlainSteering(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.worker_processing or self.active_turn_id == 0 or self.worker_stop_requested) return false;
        var pending = false;
        for (self.queued_prompts.items) |prompt| {
            if (prompt.delivery.activeTurnId() != self.active_turn_id) continue;
            if (!sameTurnSteeringEligible(prompt)) return false;
            pending = true;
        }
        return pending;
    }

    pub fn takeSteeringBoundary(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        turn_id: u64,
        kind: SteeringBoundaryKind,
    ) !SteeringBoundaryResult {
        return self.takeSteeringBoundaryInto(alloc, alloc, turn_id, kind);
    }

    pub fn takeSteeringBoundaryInto(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        result_alloc: std.mem.Allocator,
        turn_id: u64,
        kind: SteeringBoundaryKind,
    ) !SteeringBoundaryResult {
        const result = try self.takeSteeringBoundaryIntoInner(alloc, result_alloc, turn_id, kind);
        debug_trace.eventf("worker", "steering_boundary_check", .{ .turn_id = turn_id }, "kind={s} outcome={s}", .{ @tagName(kind), @tagName(result) });
        return result;
    }

    fn takeSteeringBoundaryIntoInner(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        result_alloc: std.mem.Allocator,
        turn_id: u64,
        kind: SteeringBoundaryKind,
    ) !SteeringBoundaryResult {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        const cancel_requested = self.worker_cancel_requested.load(.seq_cst);
        if (!self.worker_processing or self.active_turn_id != turn_id) {
            return if (kind == .cancelled and cancel_requested) .interrupt else .none;
        }

        switch (kind) {
            .cancelled => {
                if (!cancel_requested) return .none;
                if (self.steering_cancel_turn_id != turn_id) return .interrupt;
                const messages = try self.takeSteeringLocked(alloc, result_alloc, turn_id);
                if (messages.len == 0) return .interrupt;
                self.steering_cancel_turn_id = null;
                self.worker_cancel_requested.store(false, .seq_cst);
                return .{ .continue_turn = messages };
            },
            .model, .finalizing => {
                if (cancel_requested) return .none;
                for (self.queued_prompts.items) |prompt| {
                    if (prompt.delivery.activeTurnId() == turn_id and !sameTurnSteeringEligible(prompt)) {
                        self.handed_off_turn_id = turn_id;
                        self.clearToolYieldLocked();
                        return .handoff;
                    }
                }
                const messages = try self.takeSteeringLocked(alloc, result_alloc, turn_id);
                if (messages.len != 0) self.clearToolYieldLocked();
                if (kind == .finalizing and messages.len == 0) self.direct_steering_closed = true;
                debug_trace.eventf("worker", "steering_taken", .{ .turn_id = turn_id }, "worker={x} kind={s} count={d} closed={}", .{ @intFromPtr(self), @tagName(kind), messages.len, self.direct_steering_closed });
                return if (messages.len == 0)
                    .none
                else
                    .{ .continue_turn = messages };
            },
        }
    }

    fn typedByUser(prompt: QueuedPrompt) bool {
        return prompt.author == .user and prompt.work_id == null;
    }

    fn fromAnotherAgent(prompt: QueuedPrompt) bool {
        if (prompt.resumed.stop != null) return false;
        return switch (prompt.mail) {
            .message => true,
            .report => false,
            .none => !typedByUser(prompt),
        };
    }

    pub const typed_line_cap = 8;
    pub const typed_line_bytes = 2048;

    pub fn typedThisTurn(self: *WorkerRuntime, alloc: std.mem.Allocator) ![]const []const u8 {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.worker_processing or self.typed_turn_id != self.active_turn_id) return &.{};
        const lines = try alloc.alloc([]const u8, self.typed_this_turn.items.len);
        var copied: usize = 0;
        errdefer {
            for (lines[0..copied]) |line| alloc.free(line);
            alloc.free(lines);
        }
        for (self.typed_this_turn.items) |line| {
            lines[copied] = try alloc.dupe(u8, line);
            copied += 1;
        }
        return lines;
    }

    fn noteTypedLocked(self: *WorkerRuntime, alloc: std.mem.Allocator, turn_id: u64, text: []const u8) void {
        if (self.typed_turn_id != turn_id) {
            for (self.typed_this_turn.items) |line| alloc.free(line);
            self.typed_this_turn.clearRetainingCapacity();
            self.typed_turn_id = turn_id;
        }
        if (text.len == 0) return;
        if (self.typed_this_turn.items.len == typed_line_cap) alloc.free(self.typed_this_turn.orderedRemove(0));
        self.typed_this_turn.ensureUnusedCapacity(alloc, 1) catch return typedLineDropped(turn_id, text);
        const line = alloc.dupe(u8, text[0..text_utils.utf8BackwardBoundary(text, typed_line_bytes)]) catch return typedLineDropped(turn_id, text);
        self.typed_this_turn.appendAssumeCapacity(line);
    }

    fn takeSteeringLocked(self: *WorkerRuntime, alloc: std.mem.Allocator, result_alloc: std.mem.Allocator, turn_id: u64) ![]SteeringMessage {
        var steering_count: usize = 0;
        for (self.queued_prompts.items) |prompt| {
            if (prompt.delivery.activeTurnId() != turn_id) continue;
            if (!sameTurnSteeringEligible(prompt)) return &.{};
            steering_count += 1;
        }
        if (steering_count == 0) return &.{};

        const messages = try result_alloc.alloc(SteeringMessage, steering_count);
        var copied: usize = 0;
        errdefer {
            for (messages[0..copied]) |message| result_alloc.free(message.text);
            result_alloc.free(messages);
        }
        const events = try alloc.alloc(WorkerEvent, steering_count);
        var event_count: usize = 0;
        errdefer {
            for (events[0..event_count]) |event| freeWorkerEvent(alloc, event);
            alloc.free(events);
        }
        for (self.queued_prompts.items) |prompt| {
            if (prompt.delivery.activeTurnId() != turn_id) continue;
            messages[copied] = .{ .text = try result_alloc.dupe(u8, prompt.prompt), .author = prompt.author, .input_id = prompt.input_id };
            copied += 1;
            const text = try alloc.dupe(u8, prompt.prompt);
            events[event_count] = if (prompt.author == .child)
                .{ .append_agent_message = text }
            else
                .{ .append_user_feedback = text };
            event_count += 1;
        }
        try self.worker_events.ensureUnusedCapacity(alloc, event_count);
        for (events[0..event_count]) |event| self.worker_events.appendAssumeCapacity(event);
        alloc.free(events);

        var kept: usize = 0;
        for (self.queued_prompts.items) |prompt| {
            if (prompt.delivery.activeTurnId() != turn_id) {
                self.queued_prompts.items[kept] = prompt;
                kept += 1;
                continue;
            }
            if (prompt.steering_receipt) |receipt| {
                receipt.state.store(.applied, .seq_cst);
                debug_trace.eventf("subagent", "feedback_applied", .{}, "operation={s}", .{receipt.operation_id});
            }
            if (typedByUser(prompt)) self.noteTypedLocked(alloc, turn_id, prompt.prompt);
            freeQueuedPrompt(alloc, prompt);
        }
        self.queued_prompts.shrinkRetainingCapacity(kept);
        if (self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        debug_trace.eventf("worker", "prompt_steering_consumed", .{ .turn_id = turn_id }, "count={d}", .{messages.len});
        self.worker_cond.broadcast(io_mod.getIo());
        return messages;
    }

    pub fn holdSessionTransition(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.session_transition_held = true;
    }

    pub fn releaseSessionTransitionHold(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.session_transition_held) return;
        self.session_transition_held = false;
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn tryHoldTurnStart(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.worker_processing or self.queuedWorkCountLocked() > 0 or
            self.turn_start_held or self.session_transition_held)
        {
            return false;
        }
        self.turn_start_held = true;
        debug_trace.logf("worker", "turn start hold acquired", .{});
        return true;
    }

    pub fn releaseTurnStartHold(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.turn_start_held) return;
        self.turn_start_held = false;
        debug_trace.logf("worker", "turn start hold released", .{});
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub const commit_gate_limit_ms: i64 = 5000;

    pub fn enableCommitGate(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.commit_gate = true;
    }

    pub fn acknowledgeFinishCommitted(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.releaseFinishesLocked(1, "committed");
    }

    pub fn acknowledgeFinishCommittedTurn(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        turn: types.HistoryTurn,
        ownership: ?types.SnapshotFileOwnership,
        max_history_turns: usize,
    ) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.commit_gate and self.unacknowledged_finishes > 0 and self.queued_history_owed > 0) {
            self.propagateHistoryTurnToQueue(alloc, turn, max_history_turns, null, .{ .given = ownership }) catch |err| {
                debug_trace.logf("worker", "queued prompt misses a committed turn err={s} dropped=turn_in_queued_history", .{@errorName(err)});
            };
        }
        self.releaseFinishesLocked(1, "committed");
    }

    pub fn acknowledgeFinishDropped(self: *WorkerRuntime, reason: []const u8) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.commit_gate) return;
        debug_trace.eventf("worker", "commit_gate_finish_dropped", .{ .turn_id = self.active_turn_id }, "worker={x} count=1 unacknowledged={d} reason={s}", .{ @intFromPtr(self), self.unacknowledged_finishes, reason });
        self.releaseFinishesLocked(1, reason);
    }

    fn releaseFinishesLocked(self: *WorkerRuntime, count: u32, reason: []const u8) void {
        if (!self.commit_gate or self.unacknowledged_finishes == 0) return;
        self.unacknowledged_finishes -|= count;
        self.queued_history_owed -|= count;
        if (self.unacknowledged_finishes > 0) return;
        if (self.commit_gate_logged) {
            debug_trace.eventf("worker", "commit_gate_released", .{ .turn_id = self.active_turn_id }, "worker={x} waited_ms={d} reason={s}", .{ @intFromPtr(self), self.commitGateWaitedMsLocked(), reason });
        }
        self.commit_gate_logged = false;
        self.worker_cond.broadcast(io_mod.getIo());
    }

    fn noteFinishPushedLocked(self: *WorkerRuntime) void {
        self.unacknowledged_finishes +|= 1;
    }

    fn commitGateNowMs() i64 {
        const timestamp = std.Io.Clock.awake.now(io_mod.getIo());
        return @intCast(@divFloor(timestamp.nanoseconds, 1_000_000));
    }

    fn commitGateWaitedMsLocked(self: *WorkerRuntime) i64 {
        return @max(0, commitGateNowMs() - self.commit_gate_since_ms);
    }

    fn commitGateHeldHeadLocked(self: *const WorkerRuntime) ?*const QueuedPrompt {
        if (!self.commit_gate or self.unacknowledged_finishes == 0) return null;
        if (self.queued_context_compaction != null or self.queued_prompts.items.len == 0) return null;
        const head = &self.queued_prompts.items[0];
        if (!head.delivery.isContinuation() and self.queued_history_owed == 0) return null;
        return head;
    }

    pub fn commitGateWaitsForCommit(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.commitGateHeldHeadLocked() != null;
    }

    fn commitGateRemainingMsLocked(self: *WorkerRuntime) ?i64 {
        const head = self.commitGateHeldHeadLocked() orelse return null;
        if (!self.commit_gate_logged) {
            self.commit_gate_logged = true;
            self.commit_gate_since_ms = commitGateNowMs();
            debug_trace.eventf("worker", "commit_gate_held", .{ .turn_id = head.turn_id }, "worker={x} mail={s} unacknowledged={d}", .{ @intFromPtr(self), @tagName(head.mail), self.unacknowledged_finishes });
        }
        const waited = self.commitGateWaitedMsLocked();
        if (waited >= commit_gate_limit_ms) {
            debug_trace.eventf("worker", "commit_gate_expired", .{ .turn_id = head.turn_id }, "worker={x} unacknowledged={d} waited_ms={d} mail={s} reason=timeout", .{ @intFromPtr(self), self.unacknowledged_finishes, waited, @tagName(head.mail) });
            if (self.queued_history_owed > 0) {
                debug_trace.logf("worker", "queued prompt starts without finished turns turns={d} reason=gate_expired dropped=turns_in_queued_history", .{self.queued_history_owed});
            }
            self.unacknowledged_finishes = 0;
            self.queued_history_owed = 0;
            self.commit_gate_logged = false;
            return null;
        }
        return commit_gate_limit_ms - waited;
    }

    fn waitCommitGateLocked(self: *WorkerRuntime, remaining_ms: i64) bool {
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(remaining_ms), .clock = .awake } };
        self.worker_cond.waitTimeout(io_mod.getIo(), &self.worker_mutex, timeout) catch |err| switch (err) {
            error.Timeout => {},
            else => return false,
        };
        return true;
    }

    pub const RestartHoldEnd = enum {
        go_on,
        stop,
        cancelled,
    };

    const TurnActivity = enum { idle, running, held_for_restart };

    pub fn noteRestartAsked(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.yield_released = false;
        if (!self.mail_nudged) {
            self.mail_nudged = true;
            self.yield_nudged = true;
        }
        self.worker_cond.broadcast(io_mod.getIo());
        debug_trace.logf("worker", "event=yield_requested processing={} queued={d}", .{ self.worker_processing, self.queuedWorkCountLocked() });
    }

    pub fn stopsForRestart(self: *const WorkerRuntime) bool {
        if (comptime host_target.is_wasm) return false;
        const phase = self.restart_phase orelse return false;
        return phase.waits();
    }

    pub fn restartFlag(self: *const WorkerRuntime) ?*const std.atomic.Value(bool) {
        const phase = self.restart_phase orelse return null;
        return &phase.asked;
    }

    pub fn releaseYield(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.stopsForRestart()) return;
        self.yield_released = true;
        self.worker_cond.broadcast(io_mod.getIo());
        debug_trace.logf("worker", "event=yield_released held={}", .{self.yield_held});
    }

    pub fn noteRestartCancelled(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.yield_released = false;
        if (self.yield_nudged) {
            self.mail_nudged = false;
            self.yield_nudged = false;
        }
        self.worker_cond.broadcast(io_mod.getIo());
        debug_trace.logf("worker", "event=yield_cancelled held={} processing={} queued={d}", .{ self.yield_held, self.worker_processing, self.queuedWorkCountLocked() });
    }

    pub fn holdForRestart(self: *WorkerRuntime) RestartHoldEnd {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.yield_held = true;
        self.worker_cond.broadcast(io_mod.getIo());
        defer self.yield_held = false;
        debug_trace.logf("worker", "event=turn_held_for_restart turn_id={d}", .{self.active_turn_id});
        while (true) {
            if (self.worker_cancel_requested.load(.seq_cst)) return .cancelled;
            if (!self.stopsForRestart()) return .go_on;
            if (self.yield_released or self.worker_stop_requested) return .stop;
            self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex) catch return .stop;
        }
    }

    pub fn turnActivity(self: *WorkerRuntime) TurnActivity {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.worker_processing) return .idle;
        return if (self.yield_held) .held_for_restart else .running;
    }

    pub fn queuedPromptCarriesStaleShellHandles(self: *WorkerRuntime, turn_id: u64) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        for (self.queued_prompts.items) |queued| {
            if (queued.turn_id == turn_id) return queued.stale_shell_handles;
        }
        return false;
    }

    pub const MessageDrop = struct { from_parent: usize = 0, total: usize = 0 };

    pub fn dropAgentMessages(self: *WorkerRuntime, alloc: std.mem.Allocator) MessageDrop {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        var drop: MessageDrop = .{};
        for (self.held_back_feedback.items) |prompt| {
            debug_trace.eventf("worker", "agent_message_dropped", .{ .turn_id = prompt.turn_id }, "author={s} reason=stopped_by_user", .{@tagName(prompt.author)});
            drop.total += 1;
            if (prompt.author == .parent) drop.from_parent += 1;
            freeQueuedPrompt(alloc, prompt);
        }
        self.held_back_feedback.clearRetainingCapacity();
        var index: usize = 0;
        while (index < self.queued_prompts.items.len) {
            const queued = self.queued_prompts.items[index];
            if (queued.mail != .message and queued.author != .parent) {
                index += 1;
                continue;
            }
            const prompt = self.queued_prompts.orderedRemove(index);
            debug_trace.eventf("worker", "agent_message_dropped", .{ .turn_id = prompt.turn_id }, "author={s} reason=stopped_by_user", .{@tagName(prompt.author)});
            drop.total += 1;
            if (prompt.author == .parent) drop.from_parent += 1;
            freeQueuedPrompt(alloc, prompt);
        }
        if (drop.total > 0 and self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        drop.from_parent += self.lost_parent_steering;
        drop.total += self.lost_parent_steering;
        self.lost_parent_steering = 0;
        return drop;
    }

    pub fn dropParentSteering(self: *WorkerRuntime, alloc: std.mem.Allocator) usize {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        var dropped: usize = 0;
        var held_index: usize = 0;
        while (held_index < self.held_back_feedback.items.len) {
            if (self.held_back_feedback.items[held_index].author != .parent) {
                held_index += 1;
                continue;
            }
            const prompt = self.held_back_feedback.orderedRemove(held_index);
            debug_trace.eventf("worker", "agent_message_dropped", .{ .turn_id = prompt.turn_id }, "author={s} reason=stopped_by_parent", .{@tagName(prompt.author)});
            dropped += 1;
            freeQueuedPrompt(alloc, prompt);
        }
        var index: usize = 0;
        var removed = false;
        while (index < self.queued_prompts.items.len) {
            const queued = self.queued_prompts.items[index];
            if (queued.author != .parent or queued.steering_receipt == null) {
                index += 1;
                continue;
            }
            const prompt = self.queued_prompts.orderedRemove(index);
            debug_trace.eventf("worker", "agent_message_dropped", .{ .turn_id = prompt.turn_id }, "author={s} reason=stopped_by_parent", .{@tagName(prompt.author)});
            dropped += 1;
            removed = true;
            freeQueuedPrompt(alloc, prompt);
        }
        if (removed and self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        const lost = self.lost_parent_steering;
        self.lost_parent_steering = 0;
        return dropped + lost;
    }

    pub const LeftoverMessage = struct {
        operation_id: []u8,
        text: []u8,

        pub fn deinit(self: LeftoverMessage, alloc: std.mem.Allocator) void {
            alloc.free(self.operation_id);
            alloc.free(self.text);
        }
    };

    pub fn takeLostSteering(self: *WorkerRuntime) usize {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        const lost = self.lost_parent_steering;
        self.lost_parent_steering = 0;
        return lost;
    }

    pub fn takeLeftoverMessages(self: *WorkerRuntime, alloc: std.mem.Allocator) []LeftoverMessage {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        var taken: std.ArrayList(LeftoverMessage) = .empty;
        for (self.held_back_feedback.items) |prompt| {
            if (!keepLeftover(alloc, &taken, prompt)) self.lost_parent_steering += 1;
            freeQueuedPrompt(alloc, prompt);
        }
        self.held_back_feedback.clearRetainingCapacity();
        var index: usize = 0;
        var removed = false;
        while (index < self.queued_prompts.items.len) {
            const prompt = self.queued_prompts.items[index];
            if (!prompt.delivery.isSteering() or prompt.steering_receipt == null) {
                index += 1;
                continue;
            }
            if (!keepLeftover(alloc, &taken, prompt)) self.lost_parent_steering += 1;
            freeQueuedPrompt(alloc, self.queued_prompts.orderedRemove(index));
            removed = true;
        }
        if (removed and self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        return taken.toOwnedSlice(alloc) catch {
            self.lost_parent_steering += taken.items.len;
            for (taken.items) |item| {
                debug_trace.eventf("worker", "leftover_steering_dropped", .{}, "operation={s} reason=out_of_memory", .{item.operation_id});
                item.deinit(alloc);
            }
            taken.deinit(alloc);
            return &.{};
        };
    }

    pub fn removeQueuedPrompt(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        turn_id: u64,
        retained_images: []const types.ImageAttachment,
    ) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        var removed: ?QueuedPrompt = null;
        for (self.queued_prompts.items, 0..) |queued, index| {
            if (queued.turn_id != turn_id) continue;
            if (comptime runtime_profile.host.durable_sessions) {
                if (queued.input_id) |input_id| {
                    if (self.accepted_input_hooks) |hooks| hooks.record_withdrawn(hooks.ctx, input_id);
                }
            }
            removed = self.queued_prompts.orderedRemove(index);
            break;
        }
        if (removed != null and self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        const remaining = self.queuedWorkCountLocked();
        self.worker_mutex.unlock(io_mod.getIo());

        const prompt = removed orelse return false;
        discardQueuedPrompt(alloc, prompt, retained_images);
        debug_trace.eventf(
            "worker",
            "queued_prompt_removed",
            .{ .turn_id = turn_id },
            "remaining={d}",
            .{remaining},
        );
        return true;
    }

    pub fn popQueuedSteerForEdit(self: *WorkerRuntime, alloc: std.mem.Allocator) !?[]u8 {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.worker_processing or self.active_turn_id == 0) return null;
        if (!self.hasSteeringWaitBoundaryLocked()) return null;
        if (self.worker_cancel_requested.load(.seq_cst)) return null;

        var retractable: ?usize = null;
        var index: usize = self.queued_prompts.items.len;
        while (index > 0) {
            index -= 1;
            const prompt = self.queued_prompts.items[index];
            if (prompt.delivery.activeTurnId() != self.active_turn_id) continue;
            if (!sameTurnSteeringEligible(prompt)) continue;
            if (prompt.author != .user) continue;
            retractable = index;
            break;
        }
        const remove_index = retractable orelse return null;

        const text = try alloc.dupe(u8, self.queued_prompts.items[remove_index].prompt);
        errdefer alloc.free(text);
        if (comptime runtime_profile.host.durable_sessions) {
            if (self.queued_prompts.items[remove_index].input_id) |input_id| {
                if (self.accepted_input_hooks) |hooks| hooks.record_withdrawn(hooks.ctx, input_id);
            }
        }
        const prompt = self.queued_prompts.orderedRemove(remove_index);
        if (self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
        const yield_still_wanted = for (self.queued_prompts.items) |queued| {
            if (queued.delivery.activeTurnId() == self.active_turn_id and yieldsRunningTools(queued)) break true;
        } else false;
        if (!yield_still_wanted) self.clearToolYieldLocked();
        const turn_id = prompt.turn_id;
        const remaining = self.queuedWorkCountLocked();
        freeQueuedPrompt(alloc, prompt);
        debug_trace.eventf(
            "worker",
            "prompt_steering_retracted",
            .{ .turn_id = turn_id },
            "remaining={d}",
            .{remaining},
        );
        self.worker_cond.broadcast(io_mod.getIo());
        return text;
    }

    pub fn waitAndTakeNextPrompt(self: *WorkerRuntime, alloc: std.mem.Allocator) !?QueuedPrompt {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        while (true) {
            if (self.hands_back_leftover_feedback) self.handBackLeftoverFeedbackLocked(alloc);
            const gate_ms = self.commitGateRemainingMsLocked();
            if (!((self.queued_prompts.items.len == 0 or self.turn_start_held or self.session_transition_held or
                gate_ms != null or self.stopsForRestart()) and
                !self.worker_stop_requested)) break;
            self.worker_processing = false;
            self.active_turn_id = 0;
            self.tool_phase_step_id = null;
            if (gate_ms) |ms| {
                if (!self.waitCommitGateLocked(ms)) break;
            } else {
                self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex) catch break;
            }
        }
        return self.takeNextPromptLocked(alloc);
    }

    pub fn waitAndTakeNextWork(self: *WorkerRuntime, alloc: std.mem.Allocator) !?WorkItem {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        while (true) {
            if (self.hands_back_leftover_feedback) self.handBackLeftoverFeedbackLocked(alloc);
            const gate_ms = self.commitGateRemainingMsLocked();
            if (!(((self.queued_prompts.items.len == 0 and
                self.queued_context_compaction == null) or self.turn_start_held or
                self.session_transition_held or gate_ms != null or self.stopsForRestart()) and
                !self.worker_stop_requested)) break;
            self.worker_processing = false;
            self.active_turn_id = 0;
            self.tool_phase_step_id = null;
            if (gate_ms) |ms| {
                if (!self.waitCommitGateLocked(ms)) break;
            } else {
                self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex) catch break;
            }
        }
        return self.takeNextWorkLocked(alloc);
    }

    fn handBackLeftoverFeedbackLocked(self: *WorkerRuntime, alloc: std.mem.Allocator) void {
        var index: usize = 0;
        var dropped = false;
        while (index < self.queued_prompts.items.len) {
            const prompt = self.queued_prompts.items[index];
            if (!prompt.delivery.isSteering() or prompt.steering_receipt == null) {
                index += 1;
                continue;
            }
            const held = self.queued_prompts.orderedRemove(index);
            dropped = true;
            self.held_back_feedback.append(alloc, held) catch {
                debug_trace.eventf("worker", "leftover_steering_dropped", .{ .turn_id = held.turn_id }, "bytes={d} reason=out_of_memory", .{held.prompt.len});
                self.lost_parent_steering += 1;
                freeQueuedPrompt(alloc, held);
                continue;
            };
            debug_trace.eventf("worker", "leftover_steering_held", .{ .turn_id = held.turn_id }, "bytes={d} reason=turn_ended", .{held.prompt.len});
        }
        if (dropped and self.queued_prompts.items.len == 0) {
            types.freeHistoryTurnSlice(alloc, self.queued_history);
            self.queued_history = &.{};
        }
    }

    fn tryTakeNextPrompt(self: *WorkerRuntime, alloc: std.mem.Allocator) !?QueuedPrompt {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.hands_back_leftover_feedback) self.handBackLeftoverFeedbackLocked(alloc);
        if (self.queued_prompts.items.len == 0 or
            self.turn_start_held or self.session_transition_held or
            self.worker_stop_requested or self.commitGateRemainingMsLocked() != null or
            self.stopsForRestart())
        {
            return null;
        }
        return self.takeNextPromptLocked(alloc);
    }

    pub fn tryTakeNextWork(self: *WorkerRuntime, alloc: std.mem.Allocator) !?WorkItem {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.hands_back_leftover_feedback) self.handBackLeftoverFeedbackLocked(alloc);
        if ((self.queued_prompts.items.len == 0 and
            self.queued_context_compaction == null) or self.turn_start_held or
            self.session_transition_held or self.worker_stop_requested or
            self.commitGateRemainingMsLocked() != null or self.stopsForRestart())
        {
            return null;
        }
        return self.takeNextWorkLocked(alloc);
    }

    fn takeNextWorkLocked(self: *WorkerRuntime, alloc: std.mem.Allocator) !?WorkItem {
        if (self.worker_stop_requested) return null;
        if (self.queued_context_compaction) |task| {
            self.queued_context_compaction = null;
            self.turn_cancel_requested.store(false, .seq_cst);
            self.worker_cancel_requested.store(false, .seq_cst);
            self.worker_processing = true;
            self.began_work = true;
            self.noteTurnBegins();
            self.active_turn_id = task.turn_id;
            self.tool_phase_step_id = null;
            self.clearToolYieldLocked();
            self.active_context_compaction = true;
            if (task.operation_id) |id| self.compaction_presentation.running(id, .preparation);
            debug_trace.eventf(
                "worker",
                "context_compaction_begin",
                .{ .turn_id = task.turn_id },
                "remaining_queue={d} cancel_reset=true",
                .{self.queuedWorkCountLocked()},
            );
            return .{ .compact_context = task };
        }
        const prompt = (try self.takeNextPromptLocked(alloc)) orelse return null;
        return .{ .prompt = prompt };
    }

    fn takeNextPromptLocked(self: *WorkerRuntime, alloc: std.mem.Allocator) !?QueuedPrompt {
        if (self.worker_stop_requested or self.queued_prompts.items.len == 0) return null;

        const queued = self.queued_prompts.items[0];
        const transfer_history = self.queued_prompts.items.len == 1;
        const job_history = if (transfer_history)
            self.queued_history
        else
            try session_runtime.snapshotOwnedContextHistory(
                alloc,
                self.queued_history,
                0,
                0,
            );
        errdefer if (!transfer_history) {
            types.freeHistoryTurnSlice(alloc, job_history);
        };
        if (queued.resumed.stop == .yielded) {
            try self.worker_events.append(alloc, .{
                .begin_continued_prompt = .{ .turn_id = queued.turn_id, .author = queued.author },
            });
        } else if (queued.resumed.request != null) {
            try self.worker_events.append(alloc, .{
                .begin_resumed_prompt = .{ .turn_id = queued.turn_id, .author = queued.author },
            });
        } else if (queued.resumed.checkpoint == null and queued.user_prompt_already_presented) {
            try self.worker_events.append(alloc, .{
                .begin_presented_prompt = queued.turn_id,
            });
        } else if (queued.resumed.checkpoint == null) {
            const begin_prompt = try types.dupeUserTurn(alloc, .{ .text = queued.prompt, .images = queued.images, .work_id = queued.work_id, .author = queued.author, .input_id = queued.input_id });
            errdefer types.freeUserTurn(alloc, begin_prompt);
            if (queued.skill_bindings.len > 0 or queued.skill_display_spans.len > 0) {
                const skill_bindings = try dupeSkillBindings(alloc, queued.skill_bindings);
                errdefer freeSkillBindings(alloc, skill_bindings);
                const skill_display_spans = try dupeSkillDisplaySpans(alloc, queued.skill_display_spans);
                errdefer freeSkillDisplaySpans(alloc, skill_display_spans);
                try self.worker_events.append(alloc, .{
                    .begin_prompt_with_skill_bindings = .{
                        .prompt = begin_prompt,
                        .skill_bindings = skill_bindings,
                        .skill_display_spans = skill_display_spans,
                    },
                });
            } else {
                try self.worker_events.append(alloc, .{ .begin_prompt = begin_prompt });
            }
        }

        var job = self.queued_prompts.orderedRemove(0);
        if (transfer_history) self.queued_history = &.{};
        job.history = job_history;
        self.steering_cancel_turn_id = null;
        self.turn_cancel_requested.store(false, .seq_cst);
        self.worker_cancel_requested.store(false, .seq_cst);
        self.dropContinueSelectionLocked();
        self.worker_processing = true;
        self.began_work = true;
        self.noteTurnBegins();
        self.active_turn_id = job.turn_id;
        self.tool_phase_step_id = null;
        self.clearToolYieldLocked();
        if (typedByUser(job)) self.noteTypedLocked(alloc, job.turn_id, job.prompt);
        self.direct_steering_closed = false;
        var absorbed: usize = 0;
        for (self.queued_prompts.items) |*prompt| {
            if (!prompt.delivery.isContinuation() or !sameTurnSteeringEligible(prompt.*)) break;
            prompt.delivery = .{ .active_turn = job.turn_id };
            absorbed += 1;
        }
        if (absorbed > 0) debug_trace.eventf("worker", "continuations_absorbed", .{ .turn_id = job.turn_id }, "count={d}", .{absorbed});
        self.active_context_compaction = false;
        debug_trace.logf(
            "worker",
            "begin prompt bytes={d} remaining_queue={d} fast_mode={s} effort={s}",
            .{ job.prompt.len, self.queuedWorkCountLocked(), if (job.agent_settings.fast_mode) "true" else "false", job.agent_settings.effort.label() },
        );
        debug_trace.eventf(
            "worker",
            "worker_begin",
            .{ .turn_id = job.turn_id },
            "prompt_bytes={d} remaining_queue={d} cancel_reset=true fast_mode={s} effort={s}",
            .{ job.prompt.len, self.queuedWorkCountLocked(), if (job.agent_settings.fast_mode) "true" else "false", job.agent_settings.effort.label() },
        );
        return job;
    }

    pub fn finishProcessing(self: *WorkerRuntime) void {
        debug_trace.logf("worker", "finish processing queued={d}", .{self.queuedPromptCount()});
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        const finished_turn_id = self.active_turn_id;
        self.finishCompactionActivityLocked(finished_turn_id);
        var deferred: usize = 0;
        for (self.queued_prompts.items) |*prompt| {
            if (prompt.delivery.activeTurnId() == finished_turn_id) {
                prompt.delivery = .continuation;
                deferred += 1;
                debug_trace.eventf("worker", "steering_deferred_to_next_turn", .{ .turn_id = finished_turn_id }, "queued_turn_id={d} prompt_bytes={d}", .{ prompt.turn_id, prompt.prompt.len });
            }
        }
        debug_trace.eventf("worker", "processing_finished", .{ .turn_id = finished_turn_id }, "worker={x} deferred={d}", .{ @intFromPtr(self), deferred });
        self.worker_processing = false;
        self.active_turn_id = 0;
        self.steering_cancel_turn_id = null;
        self.clearActiveToolCallsLocked();
        self.tool_phase_step_id = null;
        self.clearToolYieldLocked();
        self.active_context_compaction = false;
        self.worker_cond.broadcast(io_mod.getIo());
        self.worker_mutex.unlock(io_mod.getIo());
    }

    pub fn beginDirectProcessing(self: *WorkerRuntime, turn_id: u64) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.worker_processing or self.worker_stop_requested) return false;
        self.direct_steering_closed = false;
        self.turn_cancel_requested.store(false, .seq_cst);
        self.worker_cancel_requested.store(false, .seq_cst);
        self.worker_processing = true;
        self.began_work = true;
        self.noteTurnBegins();
        self.active_turn_id = turn_id;
        self.tool_phase_step_id = null;
        self.clearToolYieldLocked();
        debug_trace.eventf("worker", "processing_begun", .{ .turn_id = turn_id }, "worker={x} queued={d}", .{ @intFromPtr(self), self.queued_prompts.items.len });
        return true;
    }

    const ActiveToolTransition = union(enum) {
        none,
        started: []u8,
        terminal: []const u8,
        clear,

        fn deinit(self: *ActiveToolTransition, alloc: std.mem.Allocator) void {
            switch (self.*) {
                .started => |call_id| alloc.free(call_id),
                .none, .terminal, .clear => {},
            }
            self.* = .none;
        }
    };

    fn prepareActiveToolTransitionLocked(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        event: WorkerEvent,
    ) !ActiveToolTransition {
        return switch (event) {
            .tool_lifecycle => |lifecycle| switch (lifecycle) {
                .authoritative_started => |started| blk: {
                    if (started.id.turn_id != self.active_turn_id or
                        self.active_tool_calls.contains(started.id.call_id))
                    {
                        break :blk .none;
                    }
                    if (self.active_tool_allocator == null) {
                        self.active_tool_allocator = alloc;
                    }
                    try self.active_tool_calls.ensureUnusedCapacity(alloc, 1);
                    break :blk .{ .started = try alloc.dupe(u8, started.id.call_id) };
                },
                .terminal => |terminal| if (terminal.id.turn_id == self.active_turn_id and
                    self.active_tool_calls.contains(terminal.id.call_id))
                    .{ .terminal = terminal.id.call_id }
                else
                    .none,
                .turn_finished => |finished| if (finished.turn_id == self.active_turn_id) .clear else .none,
                .provisional, .progress => .none,
            },
            else => .none,
        };
    }

    fn applyActiveToolTransitionLocked(
        self: *WorkerRuntime,
        transition: ActiveToolTransition,
    ) void {
        switch (transition) {
            .none => {},
            .started => |call_id| {
                self.active_tool_calls.putAssumeCapacity(call_id, {});
            },
            .terminal => |call_id| {
                const removed = self.active_tool_calls.fetchRemove(call_id) orelse return;
                std.debug.assert(self.active_tool_allocator != null);
                const alloc = self.active_tool_allocator.?;
                alloc.free(removed.key);
            },
            .clear => self.clearActiveToolCallsLocked(),
        }
    }

    fn applyToolBoundaryPhaseLocked(self: *WorkerRuntime, event: WorkerEvent) void {
        switch (event) {
            .turn_phase_update => |update| if (update.turn_id == self.active_turn_id) {
                switch (update.phase) {
                    .running => self.tool_phase_step_id = update.step_id,
                    .waiting_for_subagent => {},
                    .thinking, .generating => if (self.tool_phase_step_id != update.step_id) {
                        self.tool_phase_step_id = null;
                    },
                }
            },
            else => {},
        }
    }

    fn hasActiveToolBoundaryLocked(self: *const WorkerRuntime) bool {
        return self.tool_phase_step_id != null or self.active_tool_calls.count() > 0;
    }

    fn compactionInFlightLocked(self: *const WorkerRuntime) bool {
        if (self.active_context_compaction) return true;
        if (self.compaction_presentation.snapshot.operation) |operation| return operation.active();
        return false;
    }

    fn hasSteeringWaitBoundaryLocked(self: *const WorkerRuntime) bool {
        return self.hasActiveToolBoundaryLocked() or self.compactionInFlightLocked();
    }

    fn clearActiveToolCallsLocked(self: *WorkerRuntime) void {
        const alloc = self.active_tool_allocator orelse {
            std.debug.assert(self.active_tool_calls.count() == 0);
            return;
        };
        var keys = self.active_tool_calls.keyIterator();
        while (keys.next()) |key| alloc.free(@constCast(key.*));
        self.active_tool_calls.deinit(alloc);
        self.active_tool_calls = .empty;
        self.active_tool_allocator = null;
    }

    pub fn waitUntilIdle(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        while (self.worker_processing) {
            self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex) catch break;
        }
    }

    pub fn isProcessing(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.worker_processing;
    }

    pub fn watchTurnBegins(self: *WorkerRuntime, count: ?*std.atomic.Value(u32)) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.turn_begins = count;
    }

    fn noteTurnBegins(self: *WorkerRuntime) void {
        const count = self.turn_begins orelse return;
        _ = count.fetchAdd(1, .release);
        io_mod.getIo().futexWake(u32, &count.raw, std.math.maxInt(u32));
    }

    pub fn takeBeganWork(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        defer self.began_work = false;
        return self.began_work;
    }

    pub fn snapshotState(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
    ) permission_request.RequestCloneError!StateSnapshot {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.snapshotStateLocked(alloc);
    }

    pub fn trySnapshotState(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
    ) permission_request.RequestCloneError!?StateSnapshot {
        if (!self.worker_mutex.tryLock()) return null;
        defer self.worker_mutex.unlock(io_mod.getIo());
        return try self.snapshotStateLocked(alloc);
    }

    fn snapshotStateLocked(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
    ) permission_request.RequestCloneError!StateSnapshot {
        const cancel_requested = self.worker_cancel_requested.load(.seq_cst);
        return .{
            .processing = self.worker_processing,
            .active_turn_id = self.active_turn_id,
            .queued_count = self.queuedWorkCountLocked(),
            .pending_event_count = self.worker_events.items.len,
            .cancel_requested = cancel_requested,
            .cancel_continues_turn = cancel_requested and
                self.steering_cancel_turn_id == self.active_turn_id,
            .pending_permission_request = if (self.permissionRequestAwaitingDecisionLocked()) blk: {
                const request = &self.pending_permission_request_shared.?;
                break :blk try permission_request.OwnedPermissionRequest.dupe(alloc, request.view());
            } else null,
            .pending_permission_review = if (self.permissionRequestAwaitingDecisionLocked())
                if (self.pending_permission_review) |review|
                    .{
                        .request_id = self.pending_permission_request_shared.?.id,
                        .review = review,
                    }
                else
                    null
            else
                null,
            .pending_permission_any_time = self.permissionRequestAwaitingDecisionLocked() and
                self.pending_permission_any_time,
        };
    }

    pub fn copyPendingReview(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        request_id: u64,
    ) std.mem.Allocator.Error!?diff_mod.OwnedReview {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.permissionRequestAwaitingDecisionLocked()) return null;
        if (self.pending_permission_request_shared.?.id != request_id) return null;
        const review = self.pending_permission_review orelse return null;
        return try diff_mod.OwnedReview.init(alloc, review);
    }

    pub fn activeTurnId(self: *WorkerRuntime) u64 {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.active_turn_id;
    }

    fn pendingFeedbackText(event: WorkerEvent) ?[]const u8 {
        return switch (event) {
            .append_user_feedback => |text| text,
            .begin_prompt => |turn| if (turn.author != .child) turn.text else null,
            .begin_prompt_with_skill_bindings => |begin| if (begin.prompt.author != .child) begin.prompt.text else null,
            else => null,
        };
    }

    pub fn snapshotSteeringPresentation(self: *WorkerRuntime, alloc: std.mem.Allocator) !SteeringPresentationSnapshot {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        var steering_count: usize = 0;
        for (self.queued_prompts.items) |prompt| {
            if (previewsAsSteering(prompt)) steering_count += 1;
        }
        var snapshot: SteeringPresentationSnapshot = .{
            .waits_for_boundary = steering_count > 0 and self.hasSteeringWaitBoundaryLocked(),
        };
        errdefer snapshot.deinit(alloc);
        snapshot.pending_feedback = pending: {
            var count: usize = 0;
            for (self.worker_events.items) |event| {
                if (pendingFeedbackText(event) != null) count += 1;
            }
            if (count == 0) break :pending &.{};
            const feedback = try alloc.alloc([]u8, count);
            errdefer alloc.free(feedback);
            var written: usize = 0;
            errdefer for (feedback[0..written]) |message| alloc.free(message);
            for (self.worker_events.items) |event| {
                if (pendingFeedbackText(event)) |text| {
                    feedback[written] = try alloc.dupe(u8, text);
                    written += 1;
                }
            }
            break :pending feedback;
        };
        if (steering_count == 0) return snapshot;

        const messages = try alloc.alloc([]u8, steering_count);
        var copied: usize = 0;
        errdefer {
            for (messages[0..copied]) |message| alloc.free(message);
            alloc.free(messages);
        }
        for (self.queued_prompts.items) |prompt| {
            if (!previewsAsSteering(prompt)) continue;
            messages[copied] = try alloc.dupe(u8, prompt.prompt);
            copied += 1;
        }
        snapshot.messages = messages;
        return snapshot;
    }

    pub fn setAcceptedInputHooks(self: *WorkerRuntime, hooks: ?AcceptedInputHooks) void {
        if (comptime !runtime_profile.host.durable_sessions) return;
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.accepted_input_hooks = hooks;
    }

    pub fn countPendingAcceptedUserPrompts(self: *WorkerRuntime) usize {
        if (comptime !runtime_profile.host.durable_sessions) return 0;
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        var count: usize = 0;
        for (self.queued_prompts.items) |queued| {
            if (queued.author == .user and queued.input_id != null) count += 1;
        }
        return count;
    }

    pub fn queuedWorkSurvivesRestart(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.queued_context_compaction != null) return false;
        for (self.queued_prompts.items) |queued| {
            if (comptime !runtime_profile.host.durable_sessions) return false;
            if (queued.author != .user or queued.input_id == null) return false;
            if (queued.images.len > 0 or queued.skill_bindings.len > 0) return false;
        }
        return true;
    }

    pub fn queuedPromptCount(self: *WorkerRuntime) usize {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.queuedWorkCountLocked();
    }

    pub fn clearQueuedPrompts(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        retained_images: []const types.ImageAttachment,
    ) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        self.clearQueuedPromptsLocked(alloc, retained_images);
    }

    pub fn clearQueuedPromptsForSessionTransition(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        turn_id: u64,
        retained_images: []const types.ImageAttachment,
    ) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        if (retained_images.len > 0) {
            _ = self.preservePromptSnapshotsLocked(turn_id, retained_images);
        }
        self.clearQueuedPromptsLocked(alloc, retained_images);
    }

    fn clearQueuedPromptsLocked(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        retained_images: []const types.ImageAttachment,
    ) void {
        const dropped = self.queuedWorkCountLocked();
        if (dropped > 0) {
            debug_trace.logf("worker", "clear queued prompts dropped={d}", .{dropped});
            debug_trace.eventf("worker", "queued_prompts_cleared", .{}, "dropped={d}", .{dropped});
        }
        for (self.queued_prompts.items) |prompt| {
            discardQueuedPrompt(alloc, prompt, retained_images);
        }
        self.queued_prompts.clearRetainingCapacity();
        types.freeHistoryTurnSlice(alloc, self.queued_history);
        self.queued_history = &.{};
        self.queued_history_owed = 0;
        if (self.queued_context_compaction) |task| {
            if (task.operation_id) |id| self.compaction_presentation.settle(id, .{ .outcome = .cancelled }, io_mod.milliTimestamp());
            freeContextCompactionTask(alloc, task);
            self.queued_context_compaction = null;
        }
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn discardEvents(self: *WorkerRuntime, alloc: std.mem.Allocator) void {
        var events = self.takeEvents();
        defer events.deinit(alloc);
        var finishes: u32 = 0;
        for (events.items) |event| {
            if (event == .finish_prompt) finishes += 1;
            freeWorkerEvent(alloc, event);
        }
        if (finishes == 0) return;
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (!self.commit_gate) return;
        debug_trace.eventf("worker", "commit_gate_finish_dropped", .{ .turn_id = self.active_turn_id }, "worker={x} count={d} unacknowledged={d} reason=events_discarded", .{ @intFromPtr(self), finishes, self.unacknowledged_finishes });
        self.releaseFinishesLocked(finishes, "events_discarded");
    }

    pub fn setContinueSelection(self: *WorkerRuntime, provider: model_provider.ProviderId, model: []const u8) void {
        if (model.len > continue_model_max_bytes) {
            debug_trace.logf("worker", "continue selection dropped reason=model_too_long bytes={d}", .{model.len});
            return;
        }
        var selection: ContinueSelection = .{ .provider = provider, .model_len = model.len };
        @memcpy(selection.model[0..model.len], model);
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.continue_selection = selection;
    }

    pub fn takeContinueSelection(self: *WorkerRuntime) ?ContinueSelection {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        const selection = self.continue_selection orelse return null;
        self.continue_selection = null;
        return selection;
    }

    fn dropContinueSelectionLocked(self: *WorkerRuntime) void {
        if (self.continue_selection == null) return;
        self.continue_selection = null;
        debug_trace.logf("worker", "continue selection dropped reason=turn_started", .{});
    }

    pub fn recoveryContinueRequested(self: *const WorkerRuntime) bool {
        return self.recovery_continue_requested.load(.seq_cst);
    }

    pub fn syncQueuedPromptModel(self: *WorkerRuntime, alloc: std.mem.Allocator, model: []const u8) !void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        for (self.queued_prompts.items) |*prompt| {
            const next_model = try alloc.dupe(u8, model);
            alloc.free(prompt.model);
            prompt.model = next_model;
        }
    }

    pub fn syncQueuedPromptPermissionSnapshot(self: *WorkerRuntime, snapshot: PermissionSnapshot) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        for (self.queued_prompts.items) |*prompt| {
            prompt.permission_mode = snapshot.mode;
        }
    }

    pub fn syncQueuedPromptFastMode(self: *WorkerRuntime, enabled: bool) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.agent_turn_settings.fast_mode = enabled;
        for (self.queued_prompts.items) |*prompt| prompt.agent_settings.fast_mode = enabled;
    }

    pub fn syncQueuedPromptUltrafastMode(self: *WorkerRuntime, enabled: bool) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.agent_turn_settings.ultrafast_mode = enabled;
        for (self.queued_prompts.items) |*prompt| prompt.agent_settings.ultrafast_mode = enabled;
    }

    pub fn syncQueuedPromptEffort(self: *WorkerRuntime, effort: types.ReasoningEffort) void {
        self.setQueuedPromptEffort(effort, null);
    }

    pub fn syncQueuedPromptLaunchEffort(self: *WorkerRuntime, effort: types.ReasoningEffort, if_unlisted: types.ReasoningEffort) void {
        self.setQueuedPromptEffort(effort, if_unlisted);
    }

    pub fn settleLaunchEffort(self: *WorkerRuntime, effort: types.ReasoningEffort) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        settleIn(&self.agent_turn_settings, effort);
        if (self.active_agent_turn_settings) |*active| settleIn(active, effort);
        for (self.queued_prompts.items) |*prompt| settleIn(&prompt.agent_settings, effort);
        if (self.active_turn_selection) |*selection| selection.effort = effort;
    }

    fn settleIn(settings: *AgentTurnSettings, effort: types.ReasoningEffort) void {
        if (settings.effort_if_unlisted == null) return;
        settings.effort = effort;
        settings.effort_if_unlisted = null;
    }

    fn setQueuedPromptEffort(self: *WorkerRuntime, effort: types.ReasoningEffort, if_unlisted: ?types.ReasoningEffort) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.agent_turn_settings.effort = effort;
        self.agent_turn_settings.effort_if_unlisted = if_unlisted;
        for (self.queued_prompts.items) |*prompt| {
            prompt.agent_settings.effort = effort;
            prompt.agent_settings.effort_if_unlisted = if_unlisted;
        }
    }

    pub fn setActiveAgentTurnSettings(self: *WorkerRuntime, settings: AgentTurnSettings) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.active_agent_turn_settings = settings;
    }

    pub fn clearActiveAgentTurnSettings(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.active_agent_turn_settings = null;
    }

    pub fn setActiveTurnSelection(self: *WorkerRuntime, selection: ActiveTurnSelection) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.active_turn_selection = selection;
    }

    pub fn clearActiveTurnSelection(self: *WorkerRuntime) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        self.active_turn_selection = null;
    }

    pub fn activeTurnSelection(self: *WorkerRuntime) ?ActiveTurnSelection {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.active_turn_selection;
    }

    pub fn effectiveAgentTurnSettings(self: *WorkerRuntime) AgentTurnSettings {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.active_agent_turn_settings orelse self.agent_turn_settings;
    }

    pub fn syncQueuedPromptPermissionState(self: *WorkerRuntime, alloc: std.mem.Allocator, grants: []const types.PermissionGrant, snapshot: PermissionSnapshot) !void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        for (self.queued_prompts.items) |*prompt| {
            const next_grants = try types.dupePermissionGrantSlice(alloc, grants);
            types.freePermissionGrantSlice(alloc, prompt.grants);
            prompt.grants = next_grants;
            prompt.permission_mode = snapshot.mode;
        }
    }

    pub fn propagateHistoryTurn(self: *WorkerRuntime, alloc: std.mem.Allocator, turn: types.HistoryTurn, max_history_turns: usize) !void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        try self.propagateHistoryTurnLocked(alloc, turn, max_history_turns, null);
    }

    pub fn commitContextCompaction(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
        max_history_turns: usize,
    ) !void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        try self.awaitHistoryPublicationLocked(alloc, .{
            .context_compaction = .{
                .turn_id = self.active_turn_id,
                .summary = summary,
                .active_prefix = active_prefix,
                .retained_from = retained_from,
                .max_history_turns = max_history_turns,
            },
        });
    }

    fn awaitHistoryPublicationLocked(self: *WorkerRuntime, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        if (self.worker_stop_requested) return error.Aborted;
        std.debug.assert(self.history_publication_response == .idle);
        const owned_event = try dupeWorkerEvent(alloc, event);
        var owns_event = true;
        defer if (owns_event) freeWorkerEvent(alloc, owned_event);
        try self.worker_events.ensureUnusedCapacity(alloc, 1);
        self.history_publication_response = .{ .waiting = self.active_turn_id };
        defer self.history_publication_response = .idle;
        self.worker_events.appendAssumeCapacity(owned_event);
        owns_event = false;
        self.worker_cond.broadcast(io_mod.getIo());

        while (self.history_publication_response == .waiting and !self.worker_stop_requested) {
            try self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex);
        }
        switch (self.history_publication_response) {
            .committed => return,
            .failed => |err| return err,
            .waiting, .idle => return error.Aborted,
        }
    }

    pub fn failPendingHistoryPublication(self: *WorkerRuntime, err: anyerror) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.history_publication_response != .waiting) return;
        self.history_publication_response = .{ .failed = err };
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn resolveContextCompaction(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        event: ContextCompaction,
        ctx: *anyopaque,
        handler: ContextCompactionHandler,
    ) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.history_publication_response != .waiting or
            self.history_publication_response.waiting != event.turn_id)
        {
            debug_trace.logf("worker", "compaction delivery dropped reason=stale turn_id={d}", .{event.turn_id});
            return;
        }
        defer self.worker_cond.broadcast(io_mod.getIo());
        if (self.worker_stop_requested) {
            self.history_publication_response = .{ .failed = error.Aborted };
            return;
        }
        self.publishContextCompactionLocked(alloc, event, ctx, handler) catch |err| {
            self.history_publication_response = .{ .failed = err };
            return;
        };
        self.history_publication_response = .committed;
    }

    pub fn publishContextCompaction(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        event: ContextCompaction,
        ctx: *anyopaque,
        handler: ContextCompactionHandler,
    ) !void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        try self.publishContextCompactionLocked(alloc, event, ctx, handler);
    }

    fn publishContextCompactionLocked(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        event: ContextCompaction,
        ctx: *anyopaque,
        handler: ContextCompactionHandler,
    ) !void {
        var publication: ContextCompactionPublication = .{ .ctx = ctx, .handler = handler, .event = event };
        try self.propagateHistoryTurnLocked(
            alloc,
            .{ .compacted_summary = event.summary },
            event.max_history_turns,
            .{ .ctx = &publication, .commit_fn = ContextCompactionPublication.commit, .retained_from = event.retained_from },
        );
        if (event.active_prefix != null) {
            if (self.active_prompt_snapshot_ownership) |ownership| {
                _ = ownership.preserve();
            }
        }
    }

    fn propagateHistoryTurnLocked(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        turn: types.HistoryTurn,
        max_history_turns: usize,
        publication: ?HistoryPublication,
    ) !void {
        self.propagateHistoryTurnToQueue(alloc, turn, max_history_turns, publication, .active) catch |err| {
            if (err == error.SessionPersistenceUncertain) {
                if (self.active_prompt_snapshot_ownership) |ownership| {
                    _ = ownership.preserve();
                }
            }
            return err;
        };
    }

    const PropagatedOwnership = union(enum) {
        active,
        given: ?types.SnapshotFileOwnership,
    };

    fn propagateHistoryTurnToQueue(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        turn: types.HistoryTurn,
        max_history_turns: usize,
        publication: ?HistoryPublication,
        source: PropagatedOwnership,
    ) !void {
        if (self.queued_prompts.items.len == 0) {
            if (publication) |value| try value.commit();
            return;
        }
        const active_ownership = switch (source) {
            .active => if (self.active_prompt_snapshot_ownership) |ownership|
                try ownership.ensureSharedOwnership(alloc)
            else
                null,
            .given => |ownership| ownership,
        };
        const cut = if (publication) |value| value.retained_from else null;
        const next_history = if (cut) |retained_from| try session_runtime.prepareCompactedHistory(alloc, self.queued_history, turn.compacted_summary, retained_from) else try appendHistoryTurnProjection(
            alloc,
            self.queued_history,
            turn,
            max_history_turns,
        );
        var next_history_owned = true;
        defer if (next_history_owned) types.freeHistoryTurnSlice(alloc, next_history);
        const prepared = try alloc.alloc(
            PreparedHistoryPropagation,
            self.queued_prompts.items.len,
        );
        var prepared_count: usize = 0;
        var committed = false;
        defer {
            if (!committed) {
                for (prepared[0..prepared_count]) |entry| entry.deinit(alloc);
            }
            alloc.free(prepared);
        }

        while (prepared_count < self.queued_prompts.items.len) : (prepared_count += 1) {
            const prompt = self.queued_prompts.items[prepared_count];
            const next_image_catalog = try session_runtime.merge_image_catalog_history_turn(
                alloc,
                prompt.authorized_image_catalog,
                turn,
            );
            errdefer types.freeImageAttachmentSlice(alloc, next_image_catalog);
            const next_snapshot_file_ownerships = if (active_ownership) |ownership| blk: {
                const ownership_count = std.math.add(
                    usize,
                    prompt.snapshot_file_ownerships.len,
                    1,
                ) catch return error.OutOfMemory;
                const ownerships = try alloc.alloc(
                    types.SnapshotFileOwnership,
                    ownership_count,
                );
                @memmove(
                    ownerships[0..prompt.snapshot_file_ownerships.len],
                    prompt.snapshot_file_ownerships,
                );
                ownership.retain();
                ownerships[prompt.snapshot_file_ownerships.len] = ownership;
                break :blk ownerships;
            } else null;
            errdefer {
                if (next_snapshot_file_ownerships) |ownerships| {
                    ownerships[ownerships.len - 1].release();
                    alloc.free(ownerships);
                }
            }

            prepared[prepared_count] = .{
                .authorized_image_catalog = next_image_catalog,
                .snapshot_file_ownerships = next_snapshot_file_ownerships,
                .added_snapshot_ownership = if (next_snapshot_file_ownerships) |ownerships|
                    ownerships[ownerships.len - 1]
                else
                    null,
            };
        }

        if (publication) |value| try value.commit();
        if (next_history.len <= self.queued_history.len) {
            debug_trace.logf("worker", "queued history replaced by context checkpoint turns={d}", .{self.queued_history.len});
        }
        types.freeHistoryTurnSlice(alloc, self.queued_history);
        self.queued_history = next_history;
        next_history_owned = false;
        for (self.queued_prompts.items, prepared) |*prompt, next| {
            if (turn == .compacted_summary) prompt.unversioned_history_count = 0;
            types.freeImageAttachmentSlice(alloc, prompt.authorized_image_catalog);
            prompt.authorized_image_catalog = next.authorized_image_catalog;
            if (next.snapshot_file_ownerships) |ownerships| {
                if (prompt.snapshot_file_ownerships.len > 0) {
                    alloc.free(prompt.snapshot_file_ownerships);
                }
                prompt.snapshot_file_ownerships = ownerships;
            }
        }
        committed = true;
    }

    pub fn beginActivePromptSnapshots(
        self: *WorkerRuntime,
        ownership: *ActivePromptSnapshotOwnership,
    ) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        std.debug.assert(self.active_prompt_snapshot_ownership == null);
        if (self.preserve_prompt_snapshot_turn_id == self.active_turn_id) {
            _ = ownership.preserve();
            self.preserve_prompt_snapshot_turn_id = null;
        }
        self.active_prompt_snapshot_ownership = ownership;
    }

    pub fn handoffActivePromptSnapshots(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
    ) !?types.SnapshotFileOwnership {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        const ownership = self.active_prompt_snapshot_ownership orelse return null;
        return ownership.handoff(alloc);
    }

    pub fn endActivePromptSnapshots(
        self: *WorkerRuntime,
        ownership: *ActivePromptSnapshotOwnership,
    ) void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        std.debug.assert(self.active_prompt_snapshot_ownership == ownership);
        self.active_prompt_snapshot_ownership = null;
        ownership.deinit();
    }

    fn preservePromptSnapshotsLocked(
        self: *WorkerRuntime,
        turn_id: u64,
        images: []const types.ImageAttachment,
    ) bool {
        if (turn_id == 0 or images.len == 0) return false;

        var preserved = false;
        if (self.active_turn_id == turn_id) {
            if (self.active_prompt_snapshot_ownership) |ownership| {
                if (sameImageSnapshots(ownership.images, images)) {
                    preserved = ownership.preserve();
                }
            } else {
                self.preserve_prompt_snapshot_turn_id = turn_id;
                preserved = true;
            }
        }
        for (self.worker_events.items) |*event| {
            if (event.* != .finish_prompt) continue;
            const finished = &event.finish_prompt;
            const finished_images = historyTurnImages(finished.turn);
            if (!sameImageSnapshots(finished_images, images)) continue;
            if (finished.snapshot_file_ownership) |ownership| {
                ownership.transfer();
                preserved = true;
            }
        }
        return preserved;
    }

    pub fn propagateGrant(self: *WorkerRuntime, alloc: std.mem.Allocator, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        for (self.queued_prompts.items) |*prompt| try appendGrantToQueuedPrompt(alloc, prompt, tool_name, target_path, shell_epoch);
    }

    pub fn requestPermissionBlocking(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        request: permission_request.PermissionRequest,
    ) permission_request.RequestCloneError!permission_request.OwnedPermissionResponse {
        return self.requestPermissionBlockingWithReview(alloc, request, null);
    }

    pub fn requestPermissionBlockingWithReview(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        request: permission_request.PermissionRequest,
        review: ?*const diff_mod.FileReview,
    ) permission_request.RequestCloneError!permission_request.OwnedPermissionResponse {
        return self.requestPermissionBlockingObserved(alloc, request, review, null) catch |err| switch (err) {
            error.PermissionRegistrationFailed,
            error.PermissionCapacityExceeded,
            => unreachable,
            else => |request_err| return request_err,
        };
    }

    pub const UserWait = enum { approval, question };

    pub fn userWait(self: *const WorkerRuntime) ?UserWait {
        if (self.permission_waits.load(.acquire) > 0) return .approval;
        if (self.question_waits.load(.acquire) > 0) return .question;
        return null;
    }

    pub const PermissionRequestObserver = struct {
        context: *anyopaque,
        observe_fn: *const fn (
            *anyopaque,
            *WorkerRuntime,
            permission_request.PermissionRequest,
        ) error{
            OutOfMemory,
            PermissionRegistrationFailed,
            PermissionCapacityExceeded,
        }!void,
    };

    pub fn requestPermissionBlockingObserved(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        request: permission_request.PermissionRequest,
        review: ?*const diff_mod.FileReview,
        observer: ?PermissionRequestObserver,
    ) (permission_request.RequestCloneError || error{
        PermissionRegistrationFailed,
        PermissionCapacityExceeded,
    })!permission_request.OwnedPermissionResponse {
        return self.requestPermissionWhen(alloc, request, review, observer, false);
    }

    pub fn requestPermissionAnyTime(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        request: permission_request.PermissionRequest,
        review: ?*const diff_mod.FileReview,
    ) permission_request.RequestCloneError!permission_request.OwnedPermissionResponse {
        return self.requestPermissionWhen(alloc, request, review, null, true) catch |err| switch (err) {
            error.PermissionRegistrationFailed,
            error.PermissionCapacityExceeded,
            => unreachable,
            else => |request_err| return request_err,
        };
    }

    fn requestPermissionWhen(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        request: permission_request.PermissionRequest,
        review: ?*const diff_mod.FileReview,
        observer: ?PermissionRequestObserver,
        any_time: bool,
    ) (permission_request.RequestCloneError || error{
        PermissionRegistrationFailed,
        PermissionCapacityExceeded,
    })!permission_request.OwnedPermissionResponse {
        var shared_request: ?permission_request.OwnedPermissionRequest =
            try permission_request.OwnedPermissionRequest.dupe(
                alloc,
                request,
            );
        errdefer if (shared_request) |*owned| owned.deinit(alloc);

        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        _ = self.permission_requests_in_line.fetchAdd(1, .release);
        self.worker_cond.broadcast(io_mod.getIo());
        while (self.pending_permission_waiting and !self.worker_stop_requested) {
            self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex) catch break;
        }
        _ = self.permission_requests_in_line.fetchSub(1, .release);
        if (self.pending_permission_waiting) {
            shared_request.?.deinit(alloc);
            shared_request = null;
            return permission_request.OwnedPermissionResponse.init(alloc, .deny, null);
        }

        shared_request.?.id = try self.allocatePermissionRequestIdLocked();
        if (self.pending_permission_request_shared) |*old| old.deinit(alloc);
        self.pending_permission_request_shared = shared_request.?;
        shared_request = null;
        self.pending_permission_review = review;
        if (self.pending_permission_response) |response| {
            self.discardPermissionResponse(response, "request_replaced");
        }
        self.pending_permission_response = null;
        self.pending_permission_waiting = true;
        self.pending_permission_any_time = any_time;

        if (observer) |value| {
            value.observe_fn(
                value.context,
                self,
                self.pending_permission_request_shared.?.view(),
            ) catch |err| {
                self.pending_permission_waiting = false;
                self.pending_permission_any_time = false;
                self.pending_permission_request_shared.?.deinit(alloc);
                self.pending_permission_request_shared = null;
                self.pending_permission_review = null;
                self.worker_cond.broadcast(io_mod.getIo());
                return err;
            };
        }

        _ = self.permission_waits.fetchAdd(1, .release);
        while (self.pending_permission_response == null and !self.worker_stop_requested) {
            self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex) catch break;
        }
        _ = self.permission_waits.fetchSub(1, .release);

        const response = self.pending_permission_response orelse
            permission_request.OwnedPermissionResponse.init(alloc, .deny, null);
        self.pending_permission_waiting = false;
        self.pending_permission_any_time = false;
        self.pending_permission_response = null;
        if (self.pending_permission_request_shared) |*old| {
            old.deinit(alloc);
            self.pending_permission_request_shared = null;
        }
        self.pending_permission_review = null;
        self.worker_cond.broadcast(io_mod.getIo());
        return response;
    }

    pub fn permissionWaiting(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.permissionRequestAwaitedLocked();
    }

    pub fn submitPermissionResponse(
        self: *WorkerRuntime,
        expected_request_id: u64,
        response: permission_request.OwnedPermissionResponse,
    ) PermissionSubmissionResult {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        if (self.permissionSubmissionBlockedLocked(expected_request_id)) |blocked| {
            self.discardPermissionResponse(response, @tagName(blocked));
            return blocked;
        }
        std.debug.assert(self.resolvePendingPermissionLocked(response));
        self.began_work = true;
        return .accepted;
    }

    pub const PermissionCommitError = error{
        OutOfMemory,
        PermissionCommitFailed,
        PermissionCapacityExceeded,
    };

    pub const PermissionCommit = struct {
        context: *anyopaque,
        commit_fn: *const fn (*anyopaque) PermissionCommitError!void,
    };

    pub fn submitPermissionResponseAfterCommit(
        self: *WorkerRuntime,
        expected_request_id: u64,
        response: permission_request.OwnedPermissionResponse,
        commit: ?PermissionCommit,
    ) PermissionCommitError!PermissionSubmissionResult {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        if (self.permissionSubmissionBlockedLocked(expected_request_id)) |blocked| {
            self.discardPermissionResponse(response, @tagName(blocked));
            return blocked;
        }
        if (commit) |effect| effect.commit_fn(effect.context) catch |err| {
            self.discardPermissionResponse(response, "commit_failed");
            return err;
        };
        std.debug.assert(self.resolvePendingPermissionLocked(response));
        self.began_work = true;
        return .accepted;
    }

    fn permissionSubmissionBlockedLocked(
        self: *const WorkerRuntime,
        expected_request_id: u64,
    ) ?PermissionSubmissionResult {
        if (!self.permissionRequestAwaitedLocked() or
            self.pending_permission_response != null)
        {
            return .no_pending;
        }
        if (self.pending_permission_request_shared.?.id != expected_request_id) {
            return .stale;
        }
        return null;
    }

    fn allocatePermissionRequestIdLocked(
        self: *WorkerRuntime,
    ) error{RequestIdExhausted}!u64 {
        const request_id = self.next_permission_request_id;
        if (request_id == 0) return error.RequestIdExhausted;
        self.next_permission_request_id = std.math.add(
            u64,
            request_id,
            1,
        ) catch 0;
        return request_id;
    }

    fn permissionRequestAwaitedLocked(self: *const WorkerRuntime) bool {
        return (self.worker_processing or self.pending_permission_any_time) and
            !self.worker_stop_requested and
            self.pending_permission_waiting and
            self.pending_permission_request_shared != null;
    }

    fn permissionRequestAwaitingDecisionLocked(
        self: *const WorkerRuntime,
    ) bool {
        return self.permissionRequestAwaitedLocked() and
            self.pending_permission_response == null;
    }

    fn resolvePendingPermissionLocked(
        self: *WorkerRuntime,
        response: permission_request.OwnedPermissionResponse,
    ) bool {
        if (!self.permissionRequestAwaitingDecisionLocked()) {
            self.discardPermissionResponse(response, "unawaited");
            return false;
        }
        self.pending_permission_response = response;
        self.worker_cond.broadcast(io_mod.getIo());
        return true;
    }

    fn discardPermissionResponse(
        _: *WorkerRuntime,
        response: permission_request.OwnedPermissionResponse,
        reason: []const u8,
    ) void {
        var owned = response;
        if (owned.feedback) |feedback| {
            debug_trace.logf(
                "permission",
                "approval feedback discarded reason={s} bytes={d}",
                .{ reason, feedback.len },
            );
        }
        owned.deinit();
    }

    pub fn requestQuestionBatchAnswerBlocking(self: *WorkerRuntime, alloc: std.mem.Allocator, entries: []const types.QuestionBatchEntry) !?[][]u8 {
        return self.requestQuestionBatchAnswerBlockingWithSource(alloc, entries, .agent_question);
    }

    pub fn requestRouteRecoveryAnswerBlocking(self: *WorkerRuntime, alloc: std.mem.Allocator, entries: []const types.QuestionBatchEntry) !?[][]u8 {
        return self.requestQuestionBatchAnswerBlockingWithSource(alloc, entries, .route_recovery);
    }

    pub fn requestMcpElicitationAnswerBlocking(self: *WorkerRuntime, alloc: std.mem.Allocator, entries: []const types.QuestionBatchEntry) !?[][]u8 {
        return self.requestQuestionBatchAnswerBlockingWithSource(alloc, entries, .mcp_elicitation);
    }

    fn requestQuestionBatchAnswerBlockingWithSource(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        entries: []const types.QuestionBatchEntry,
        source: QuestionPromptSource,
    ) !?[][]u8 {
        const owned = try dupeOwnedQuestionBatch(alloc, entries, source);
        var owns_pending_question = true;
        errdefer if (owns_pending_question) freeOwnedQuestionBatch(alloc, owned);

        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());

        std.debug.assert(self.pending_question_shared == null);
        self.pending_question_shared = owned;
        freeQuestionResponse(alloc, self.pending_question_response);
        self.pending_question_response = .pending;
        self.worker_events.append(alloc, .question_requested) catch |err| {
            self.pending_question_shared = null;
            self.pending_question_response = .pending;
            return err;
        };
        if (self.trace_agent) |agent| {
            debug_trace.eventf("host", "agent_event_queued", .{}, "agent={s} kind={s}", .{ agent, traceKind(.question_requested) });
        }
        owns_pending_question = false;
        self.worker_cond.broadcast(io_mod.getIo());

        _ = self.question_waits.fetchAdd(1, .release);
        while (self.pending_question_response == .pending and !self.worker_stop_requested) {
            self.worker_cond.wait(io_mod.getIo(), &self.worker_mutex) catch break;
        }
        _ = self.question_waits.fetchSub(1, .release);

        if (self.pending_question_shared) |pending| {
            freeOwnedQuestionBatch(alloc, pending);
            self.pending_question_shared = null;
        }

        const response = self.pending_question_response;
        self.pending_question_response = .pending;
        return switch (response) {
            .answered => |labels| labels,
            .cancelled, .pending => null,
        };
    }

    pub fn submitQuestionBatchAnswer(
        self: *WorkerRuntime,
        alloc: std.mem.Allocator,
        answers: ?[]const []const u8,
        on_resume: ?QuestionResumeObserver,
    ) !void {
        var new_response: QuestionResponse = .cancelled;
        if (answers) |labels| {
            const dup = try alloc.alloc([]u8, labels.len);
            errdefer alloc.free(dup);
            var filled: usize = 0;
            errdefer {
                var i: usize = 0;
                while (i < filled) : (i += 1) alloc.free(dup[i]);
            }
            while (filled < labels.len) : (filled += 1) dup[filled] = try alloc.dupe(u8, labels[filled]);
            new_response = .{ .answered = dup };
        }

        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.pending_question_shared == null or self.pending_question_response != .pending) {
            freeQuestionResponse(alloc, new_response);
            debug_trace.logf("worker", "ignored late question response pending=false", .{});
            return;
        }
        freeQuestionResponse(alloc, self.pending_question_response);
        self.pending_question_response = new_response;
        if (answers != null) {
            if (self.pending_question_shared.?.source != .route_recovery) self.began_work = true;
            if (on_resume) |observer| observer.run(observer.ctx);
        }
        self.worker_cond.broadcast(io_mod.getIo());
    }

    pub fn cancelPendingQuestionBatch(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        if (self.pending_question_shared == null or self.pending_question_response != .pending) return false;
        self.pending_question_response = .cancelled;
        self.worker_cond.broadcast(io_mod.getIo());
        return true;
    }

    pub fn snapshotPendingQuestionBatch(self: *WorkerRuntime, alloc: std.mem.Allocator) !?PendingQuestionBatchSnapshot {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.snapshotPendingQuestionBatchLocked(alloc);
    }

    pub fn trySnapshotPendingQuestionBatch(self: *WorkerRuntime, alloc: std.mem.Allocator) !?PendingQuestionBatchSnapshot {
        if (!self.worker_mutex.tryLock()) return error.WorkerBusy;
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.snapshotPendingQuestionBatchLocked(alloc);
    }

    fn snapshotPendingQuestionBatchLocked(self: *WorkerRuntime, alloc: std.mem.Allocator) !?PendingQuestionBatchSnapshot {
        const pending = self.pending_question_shared orelse return null;
        return try dupePendingBatchSnapshot(alloc, pending);
    }

    pub fn awaitsPermissionDecision(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.permissionRequestAwaitingDecisionLocked();
    }

    pub fn hasPendingQuestionBatch(self: *WorkerRuntime) bool {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        return self.pending_question_shared != null;
    }

    pub fn pendingQuestionBatchSource(self: *WorkerRuntime) QuestionPromptSource {
        self.worker_mutex.lockUncancelable(io_mod.getIo());
        defer self.worker_mutex.unlock(io_mod.getIo());
        const pending = self.pending_question_shared orelse return .agent_question;
        return pending.source;
    }
};

fn recoveryContinuationAdmission(
    processing: bool,
    queued_count: usize,
) bool {
    return queued_count == 0 and !processing;
}

fn dupeOwnedQuestionEntry(alloc: std.mem.Allocator, entry: types.QuestionBatchEntry) !OwnedQuestionEntry {
    const question_dup = try alloc.dupe(u8, entry.question);
    errdefer alloc.free(question_dup);
    const options_dup = try alloc.alloc(OwnedQuestionOption, entry.options.len);
    errdefer alloc.free(options_dup);

    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) {
            alloc.free(options_dup[i].label);
            if (options_dup[i].description) |d| alloc.free(d);
        }
    }
    while (filled < entry.options.len) : (filled += 1) {
        const src = entry.options[filled];
        const label_dup = try alloc.dupe(u8, src.label);
        errdefer alloc.free(label_dup);
        const desc_dup: ?[]u8 = if (src.description) |d| try alloc.dupe(u8, d) else null;
        options_dup[filled] = .{ .label = label_dup, .description = desc_dup };
    }
    return .{ .question = question_dup, .markdown = entry.markdown, .options = options_dup, .submission = entry.submission };
}

fn freeOwnedQuestionEntry(alloc: std.mem.Allocator, entry: OwnedQuestionEntry) void {
    alloc.free(entry.question);
    for (entry.options) |opt| {
        alloc.free(opt.label);
        if (opt.description) |d| alloc.free(d);
    }
    alloc.free(entry.options);
}

fn dupeOwnedQuestionBatch(
    alloc: std.mem.Allocator,
    entries: []const types.QuestionBatchEntry,
    source: QuestionPromptSource,
) !OwnedQuestionBatch {
    const owned_entries = try alloc.alloc(OwnedQuestionEntry, entries.len);
    errdefer alloc.free(owned_entries);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) freeOwnedQuestionEntry(alloc, owned_entries[i]);
    }
    while (filled < entries.len) : (filled += 1) owned_entries[filled] = try dupeOwnedQuestionEntry(alloc, entries[filled]);
    return .{ .entries = owned_entries, .source = source };
}

fn freeOwnedQuestionBatch(alloc: std.mem.Allocator, owned: OwnedQuestionBatch) void {
    for (owned.entries) |entry| freeOwnedQuestionEntry(alloc, entry);
    alloc.free(owned.entries);
}

fn freeOwnedQuestionBatchOpt(alloc: std.mem.Allocator, owned: ?OwnedQuestionBatch) void {
    if (owned) |o| freeOwnedQuestionBatch(alloc, o);
}

fn freeQuestionResponse(alloc: std.mem.Allocator, response: QuestionResponse) void {
    switch (response) {
        .answered => |labels| {
            for (labels) |label| alloc.free(label);
            alloc.free(labels);
        },
        .cancelled, .pending => {},
    }
}

fn dupePendingEntrySnapshot(alloc: std.mem.Allocator, pending: OwnedQuestionEntry) !types.QuestionBatchEntry {
    const question_dup = try alloc.dupe(u8, pending.question);
    errdefer alloc.free(question_dup);
    const options_dup = try alloc.alloc(types.QuestionOption, pending.options.len);
    errdefer alloc.free(options_dup);

    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) {
            alloc.free(@constCast(options_dup[i].label));
            if (options_dup[i].description) |d| alloc.free(@constCast(d));
        }
    }
    while (filled < pending.options.len) : (filled += 1) {
        const src = pending.options[filled];
        const label_dup = try alloc.dupe(u8, src.label);
        errdefer alloc.free(label_dup);
        const desc_dup: ?[]const u8 = if (src.description) |d| try alloc.dupe(u8, d) else null;
        options_dup[filled] = .{ .label = label_dup, .description = desc_dup };
    }
    return .{ .question = question_dup, .markdown = pending.markdown, .options = options_dup, .submission = pending.submission };
}

fn dupePendingBatchSnapshot(alloc: std.mem.Allocator, pending: OwnedQuestionBatch) !PendingQuestionBatchSnapshot {
    const entries_dup = try alloc.alloc(types.QuestionBatchEntry, pending.entries.len);
    errdefer alloc.free(entries_dup);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) {
            alloc.free(@constCast(entries_dup[i].question));
            for (entries_dup[i].options) |opt| {
                alloc.free(@constCast(opt.label));
                if (opt.description) |d| alloc.free(@constCast(d));
            }
            alloc.free(@constCast(entries_dup[i].options));
        }
    }
    while (filled < pending.entries.len) : (filled += 1) entries_dup[filled] = try dupePendingEntrySnapshot(alloc, pending.entries[filled]);
    return .{ .entries = entries_dup, .source = pending.source };
}

fn appendGrantToQueuedPrompt(alloc: std.mem.Allocator, prompt: *QueuedPrompt, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
    for (prompt.grants) |*grant| {
        if (!std.mem.eql(u8, grant.tool_name, tool_name) or !std.mem.eql(u8, grant.target_path, target_path)) continue;
        permissions.advanceGrantShellEpoch(grant, shell_epoch);
        return;
    }
    const tool_name_dup = try alloc.dupe(u8, tool_name);
    errdefer alloc.free(tool_name_dup);
    const target_path_dup = try alloc.dupe(u8, target_path);
    errdefer alloc.free(target_path_dup);
    const current = prompt.grants;
    const next = try alloc.alloc(types.PermissionGrant, current.len + 1);
    errdefer alloc.free(next);
    if (current.len > 0) @memmove(next[0..current.len], current);
    next[current.len] = .{ .tool_name = tool_name_dup, .target_path = target_path_dup, .shell_epoch = shell_epoch };
    alloc.free(current);
    prompt.grants = next;
}

fn appendHistoryTurnProjection(
    alloc: std.mem.Allocator,
    current: []const types.HistoryTurn,
    turn: types.HistoryTurn,
    max_history_turns: usize,
) ![]types.HistoryTurn {
    _ = max_history_turns;
    const retained = if (turn == .compacted_summary and
        compactor.replacesPriorContext(turn.compacted_summary.summary))
        &.{}
    else
        current;
    const next = try alloc.alloc(types.HistoryTurn, retained.len + 1);
    errdefer alloc.free(next);
    var copied: usize = 0;
    errdefer for (next[0..copied]) |owned| types.freeHistoryTurn(alloc, owned);
    for (retained, 0..) |entry, index| {
        next[index] = try types.dupeHistoryTurn(alloc, entry);
        copied += 1;
    }
    next[retained.len] = try types.dupeHistoryTurn(alloc, turn);
    types.dropSavedExecution(alloc, &next[retained.len]);
    return next;
}

fn keepLeftover(alloc: std.mem.Allocator, taken: *std.ArrayList(WorkerRuntime.LeftoverMessage), prompt: QueuedPrompt) bool {
    const receipt = prompt.steering_receipt.?;
    const kept = blk: {
        const item = copyLeftover(alloc, receipt.operation_id, prompt.prompt) catch break :blk false;
        taken.append(alloc, item) catch {
            item.deinit(alloc);
            break :blk false;
        };
        break :blk true;
    };
    if (!kept) debug_trace.eventf("worker", "leftover_steering_dropped", .{ .turn_id = prompt.turn_id }, "operation={s} reason=out_of_memory", .{receipt.operation_id});
    if (receipt.state.cmpxchgStrong(.queued, .not_applied, .seq_cst, .seq_cst) == null) {
        debug_trace.eventf("subagent", "feedback_not_applied", .{}, "operation={s} reason={s}", .{ receipt.operation_id, if (kept) "handed_back" else "out_of_memory" });
    }
    return kept;
}

fn copyLeftover(alloc: std.mem.Allocator, operation_id: []const u8, text: []const u8) !WorkerRuntime.LeftoverMessage {
    const operation = try alloc.dupe(u8, operation_id);
    errdefer alloc.free(operation);
    return .{ .operation_id = operation, .text = try alloc.dupe(u8, text) };
}

pub fn freeQueuedPrompt(alloc: std.mem.Allocator, prompt: QueuedPrompt) void {
    if (prompt.steering_receipt) |receipt| {
        if (receipt.state.cmpxchgStrong(.queued, .not_applied, .seq_cst, .seq_cst) == null) {
            debug_trace.eventf("subagent", "feedback_not_applied", .{}, "operation={s} reason=queue_discarded", .{receipt.operation_id});
        }
    }
    alloc.free(prompt.prompt);
    if (prompt.work_id) |work_id| alloc.free(work_id);
    types.freeImageAttachmentSlice(alloc, prompt.images);
    types.freeImageAttachmentSlice(alloc, prompt.authorized_image_catalog);
    alloc.free(prompt.model);
    secret.zeroAndFree(alloc, prompt.api_key);
    if (prompt.gateway_team) |team| alloc.free(team);
    if (prompt.gateway_team_label) |label| alloc.free(label);
    if (prompt.account_id) |account_id| alloc.free(account_id);
    types.freeHistoryTurnSlice(alloc, prompt.history);
    types.freePermissionGrantSlice(alloc, prompt.grants);
    freeSkillBindings(alloc, prompt.skill_bindings);
    freeSkillDisplaySpans(alloc, prompt.skill_display_spans);
    var context_snapshot = prompt.context_snapshot;
    context_snapshot.deinit(alloc);
    for (prompt.snapshot_file_ownerships) |ownership| ownership.release();
    if (prompt.snapshot_file_ownerships.len > 0) {
        alloc.free(prompt.snapshot_file_ownerships);
    }
    if (prompt.resumed.checkpoint) |checkpoint| {
        var owned = checkpoint;
        owned.deinit(alloc);
    }
}

pub fn freeContextCompactionTask(
    alloc: std.mem.Allocator,
    task: ContextCompactionTask,
) void {
    alloc.free(task.model);
    secret.zeroAndFree(alloc, task.api_key);
    if (task.gateway_team) |team| alloc.free(team);
    if (task.account_id) |account_id| alloc.free(account_id);
    types.freeHistoryTurnSlice(alloc, task.history);
}

pub fn freeWorkItem(alloc: std.mem.Allocator, work: WorkItem) void {
    switch (work) {
        .prompt => |prompt| freeQueuedPrompt(alloc, prompt),
        .compact_context => |task| freeContextCompactionTask(alloc, task),
    }
}

fn discardQueuedPrompt(
    alloc: std.mem.Allocator,
    prompt: QueuedPrompt,
    retained_images: []const types.ImageAttachment,
) void {
    if (prompt.stale_shell_handles) {
        debug_trace.logf("worker", "stale shell handles note dropped with queued prompt turn_id={d}", .{prompt.turn_id});
    }
    if (prompt.resumed.checkpoint == null) {
        image_attachments.deleteUnreferencedImageSnapshots(prompt.images, retained_images);
    }
    freeQueuedPrompt(alloc, prompt);
}

pub fn dupeSkillBindings(alloc: std.mem.Allocator, bindings: []const SkillBinding) ![]SkillBinding {
    if (bindings.len == 0) return &.{};
    const copy = try alloc.alloc(SkillBinding, bindings.len);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) {
            alloc.free(copy[i].name);
            alloc.free(copy[i].path);
        }
        alloc.free(copy);
    }
    while (filled < bindings.len) : (filled += 1) {
        copy[filled] = .{
            .name = try alloc.dupe(u8, bindings[filled].name),
            .path = try alloc.dupe(u8, bindings[filled].path),
        };
    }
    return copy;
}

pub fn freeSkillBindings(alloc: std.mem.Allocator, bindings: []SkillBinding) void {
    for (bindings) |binding| {
        alloc.free(binding.name);
        alloc.free(binding.path);
    }
    if (bindings.len > 0) alloc.free(bindings);
}

pub fn dupeSkillDisplaySpans(alloc: std.mem.Allocator, spans: []const SkillDisplaySpan) ![]SkillDisplaySpan {
    if (spans.len == 0) return &.{};
    const copy = try alloc.alloc(SkillDisplaySpan, spans.len);
    var filled: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < filled) : (i += 1) {
            alloc.free(copy[i].name);
            alloc.free(copy[i].path);
        }
        alloc.free(copy);
    }
    while (filled < spans.len) : (filled += 1) {
        copy[filled] = .{
            .raw_start = spans[filled].raw_start,
            .raw_end = spans[filled].raw_end,
            .name = try alloc.dupe(u8, spans[filled].name),
            .path = try alloc.dupe(u8, spans[filled].path),
            .display_source = spans[filled].display_source,
            .owns_trailing_separator = spans[filled].owns_trailing_separator,
        };
    }
    return copy;
}

pub fn freeSkillDisplaySpans(alloc: std.mem.Allocator, spans: []SkillDisplaySpan) void {
    for (spans) |span| {
        alloc.free(span.name);
        alloc.free(span.path);
    }
    if (spans.len > 0) alloc.free(spans);
}

pub fn traceKind(event: WorkerEvent) []const u8 {
    return switch (event) {
        .assistant_presentation => "text",
        .question_requested => "ask",
        else => "other",
    };
}

pub fn dupeWorkerEvent(alloc: std.mem.Allocator, event: WorkerEvent) !WorkerEvent {
    return switch (event) {
        .begin_prompt => |prompt| .{ .begin_prompt = try types.dupeUserTurn(alloc, prompt) },
        .begin_prompt_with_skill_bindings => |begin| blk: {
            const prompt = try types.dupeUserTurn(alloc, begin.prompt);
            errdefer types.freeUserTurn(alloc, prompt);
            const skill_bindings = try dupeSkillBindings(alloc, begin.skill_bindings);
            errdefer freeSkillBindings(alloc, skill_bindings);
            const skill_display_spans = try dupeSkillDisplaySpans(alloc, begin.skill_display_spans);
            break :blk .{ .begin_prompt_with_skill_bindings = .{
                .prompt = prompt,
                .skill_bindings = skill_bindings,
                .skill_display_spans = skill_display_spans,
            } };
        },
        .begin_presented_prompt => |turn_id| .{ .begin_presented_prompt = turn_id },
        .begin_resumed_prompt => |started| .{ .begin_resumed_prompt = started },
        .begin_continued_prompt => |started| .{ .begin_continued_prompt = started },
        .append_user_feedback => |text| .{ .append_user_feedback = try alloc.dupe(u8, text) },
        .append_agent_message => |text| .{ .append_agent_message = try alloc.dupe(u8, text) },
        .assistant_presentation => |presentation| .{
            .assistant_presentation = try presentation.clone(alloc),
        },
        .notification => |notification| .{ .notification = notification },
        .question_requested => .question_requested,
        .open_model_picker => .open_model_picker,
        .open_google_api_key_picker => .open_google_api_key_picker,
        .semantic_notice => |notice| .{ .semantic_notice = try types.dupeSemanticNotice(alloc, notice) },
        .launch_effort_settled => |effort| .{ .launch_effort_settled = effort },
        .model_call => |record| .{ .model_call = try types.dupeModelCallRecord(alloc, record) },
        .route_recovery_status => |status| .{ .route_recovery_status = status },
        .clear_route_recovery_status => .clear_route_recovery_status,
        .provider_resolved => |slug| .{ .provider_resolved = try alloc.dupe(u8, slug) },
        .api_status_text => |text| .{ .api_status_text = try alloc.dupe(u8, text) },
        .credential_refreshed => |credential| .{
            .credential_refreshed = try credential.clone(alloc),
        },
        .command_output => |chunk| .{ .command_output = .{
            .lifecycle_id = if (chunk.lifecycle_id) |id| .{
                .turn_id = id.turn_id,
                .call_id = try alloc.dupe(u8, id.call_id),
            } else null,
            .stream = chunk.stream,
            .text = try alloc.dupe(u8, chunk.text),
        } },
        .command_output_complete => |lifecycle_id| .{ .command_output_complete = if (lifecycle_id) |id| .{
            .turn_id = id.turn_id,
            .call_id = try alloc.dupe(u8, id.call_id),
        } else null },
        .tool_lifecycle => |lifecycle| .{
            .tool_lifecycle = try dupeToolLifecycleEvent(alloc, lifecycle),
        },
        .turn_token_update => |update| .{ .turn_token_update = update },
        .turn_phase_update => |update| .{ .turn_phase_update = update },
        .diff_block => |payload| blk: {
            const preview = try alloc.dupe(u8, payload.preview);
            errdefer alloc.free(preview);
            const full = if (payload.full) |source| full_value: {
                const content = try alloc.dupe(u8, source.content);
                errdefer alloc.free(content);
                const call_id = try alloc.dupe(u8, source.lifecycle_id.call_id);
                break :full_value diff_mod.FullDiff{
                    .content = content,
                    .lifecycle_id = .{
                        .turn_id = source.lifecycle_id.turn_id,
                        .call_id = call_id,
                    },
                };
            } else null;
            errdefer if (full) |owned| owned.deinit(alloc);
            break :blk .{ .diff_block = .{
                .preview = preview,
                .additions = payload.additions,
                .deletions = payload.deletions,
                .full = full,
            } };
        },
        .context_compaction => |value| blk: {
            const summary = try types.dupeHistoryTurn(alloc, .{ .compacted_summary = value.summary });
            errdefer types.freeHistoryTurn(alloc, summary);
            const prefix = if (value.active_prefix) |prefix|
                (try types.dupeHistoryTurn(alloc, .{ .assistant = prefix })).assistant
            else
                null;
            break :blk .{ .context_compaction = .{
                .turn_id = value.turn_id,
                .summary = summary.compacted_summary,
                .active_prefix = prefix,
                .retained_from = value.retained_from,
                .max_history_turns = value.max_history_turns,
            } };
        },
        .finish_prompt => |finished| .{ .finish_prompt = try types.dupeFinishedPrompt(alloc, finished) },
        .session_grant => |grant| blk: {
            const tool_name = try alloc.dupe(u8, grant.tool_name);
            errdefer alloc.free(tool_name);
            const target_path = try alloc.dupe(u8, grant.target_path);
            break :blk .{ .session_grant = .{
                .tool_name = tool_name,
                .target_path = target_path,
                .shell_epoch = grant.shell_epoch,
            } };
        },
        .error_text => |notice| .{ .error_text = try types.dupeSemanticNotice(alloc, notice) },
        .restore_failed_prompt => |text| .{ .restore_failed_prompt = try alloc.dupe(u8, text) },
    };
}

pub fn freeWorkerEvent(alloc: std.mem.Allocator, event: WorkerEvent) void {
    switch (event) {
        .begin_prompt => |prompt| types.freeUserTurn(alloc, prompt),
        .begin_prompt_with_skill_bindings => |begin| {
            types.freeUserTurn(alloc, begin.prompt);
            freeSkillBindings(alloc, begin.skill_bindings);
            freeSkillDisplaySpans(alloc, begin.skill_display_spans);
        },
        .begin_presented_prompt, .begin_resumed_prompt, .begin_continued_prompt => {},
        .append_user_feedback, .append_agent_message => |text| alloc.free(text),
        .assistant_presentation => |presentation| {
            var owned = presentation;
            owned.deinit(alloc);
        },
        .notification => {},
        .open_model_picker, .open_google_api_key_picker => {},
        .semantic_notice => |notice| types.freeSemanticNotice(alloc, notice),
        .launch_effort_settled => {},
        .model_call => |record| types.freeModelCallRecordStrings(alloc, record),
        .route_recovery_status => {},
        .clear_route_recovery_status => {},
        .provider_resolved => |slug| alloc.free(slug),
        .api_status_text => |text| alloc.free(text),
        .credential_refreshed => |credential| {
            var owned = credential;
            owned.deinit(alloc);
        },
        .command_output => |chunk| {
            if (chunk.lifecycle_id) |id| alloc.free(@constCast(id.call_id));
            alloc.free(chunk.text);
        },
        .command_output_complete => |lifecycle_id| {
            if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
        },
        .tool_lifecycle => |lifecycle| freeToolLifecycleEvent(alloc, lifecycle),
        .diff_block => |payload| diff_mod.freeDiffEntryPayload(alloc, payload),
        .context_compaction => |value| {
            types.freeHistoryTurn(alloc, .{ .compacted_summary = value.summary });
            if (value.active_prefix) |prefix| types.freeHistoryTurn(alloc, .{ .assistant = prefix });
        },
        .finish_prompt => |finished| types.freeFinishedPrompt(alloc, finished),
        .session_grant => |grant| {
            alloc.free(grant.tool_name);
            alloc.free(grant.target_path);
        },
        .error_text => |notice| types.freeSemanticNotice(alloc, notice),
        .restore_failed_prompt => |text| alloc.free(text),
        else => {},
    }
}

pub fn dupeToolLifecycleEvent(
    alloc: std.mem.Allocator,
    event: types.ToolLifecycleEvent,
) !types.ToolLifecycleEvent {
    return switch (event) {
        .provisional => |started| blk: {
            const call_id = try alloc.dupe(u8, started.id.call_id);
            errdefer alloc.free(call_id);
            const tool_name = if (started.tool_name) |name| try alloc.dupe(u8, name) else null;
            errdefer if (tool_name) |name| alloc.free(name);
            const arguments_json = if (started.arguments_json) |value| try alloc.dupe(u8, value) else null;
            errdefer if (arguments_json) |value| alloc.free(value);
            break :blk .{ .provisional = .{
                .id = .{ .turn_id = started.id.turn_id, .call_id = call_id },
                .presentation_group_id = started.presentation_group_id,
                .tool_name = tool_name,
                .activity_kind = started.activity_kind,
                .arguments_json = arguments_json,
                .mcp_tool = try dupeMcpToolName(alloc, started.mcp_tool),
            } };
        },
        .authoritative_started => |started| blk: {
            const call_id = try alloc.dupe(u8, started.id.call_id);
            errdefer alloc.free(call_id);
            const alias = if (started.reconciles_provisional_call_id) |value|
                try alloc.dupe(u8, value)
            else
                null;
            errdefer if (alias) |value| alloc.free(value);
            const tool_name = try alloc.dupe(u8, started.tool_name);
            errdefer alloc.free(tool_name);
            const arguments_json = if (started.arguments_json) |value|
                try alloc.dupe(u8, value)
            else
                null;
            errdefer if (arguments_json) |value| alloc.free(value);
            const own_arguments_json = if (started.own_arguments_json) |value|
                try alloc.dupe(u8, value)
            else
                null;
            errdefer if (own_arguments_json) |value| alloc.free(value);
            break :blk .{ .authoritative_started = .{
                .id = .{ .turn_id = started.id.turn_id, .call_id = call_id },
                .presentation_group_id = started.presentation_group_id,
                .reconciles_provisional_call_id = alias,
                .tool_name = tool_name,
                .activity_kind = started.activity_kind,
                .arguments_json = arguments_json,
                .own_arguments_json = own_arguments_json,
                .place_after_current_transcript = started.place_after_current_transcript,
                .mcp_tool = try dupeMcpToolName(alloc, started.mcp_tool),
                .command_placement = started.command_placement,
            } };
        },
        .progress => |progress| blk: {
            const call_id = try alloc.dupe(u8, progress.id.call_id);
            errdefer alloc.free(call_id);
            const text = try alloc.dupe(u8, progress.text);
            break :blk .{ .progress = .{
                .id = .{ .turn_id = progress.id.turn_id, .call_id = call_id },
                .text = text,
            } };
        },
        .terminal => |terminal| blk: {
            const call_id = try alloc.dupe(u8, terminal.id.call_id);
            errdefer alloc.free(call_id);
            const summary = try alloc.dupe(u8, terminal.outcome.summary);
            errdefer alloc.free(summary);
            const result = if (terminal.result) |value|
                try alloc.dupe(u8, value)
            else
                null;
            errdefer if (result) |value| alloc.free(value);
            const result_memory = try dupeToolResultMemory(alloc, terminal.result_memory);
            errdefer freeToolResultMemory(alloc, result_memory);
            const command_artifact_handle = if (terminal.command_artifact_handle) |handle|
                try alloc.dupe(u8, handle)
            else
                null;
            errdefer if (command_artifact_handle) |handle| alloc.free(handle);
            const resolved_path = if (terminal.resolved_path) |path| try alloc.dupe(u8, path) else null;
            errdefer if (resolved_path) |path| alloc.free(path);
            break :blk .{ .terminal = .{
                .id = .{ .turn_id = terminal.id.turn_id, .call_id = call_id },
                .outcome = .{
                    .kind = terminal.outcome.kind,
                    .summary = summary,
                },
                .result = result,
                .result_memory = result_memory,
                .command_artifact_handle = command_artifact_handle,
                .check_found_command_ended = terminal.check_found_command_ended,
                .resolved_path = resolved_path,
            } };
        },
        .turn_finished => |finished| .{ .turn_finished = finished },
    };
}

pub fn freeToolLifecycleEvent(
    alloc: std.mem.Allocator,
    event: types.ToolLifecycleEvent,
) void {
    switch (event) {
        .provisional => |started| {
            alloc.free(@constCast(started.id.call_id));
            if (started.tool_name) |name| alloc.free(@constCast(name));
            if (started.arguments_json) |arguments_json| alloc.free(@constCast(arguments_json));
            freeMcpToolName(alloc, started.mcp_tool);
        },
        .authoritative_started => |started| {
            alloc.free(@constCast(started.id.call_id));
            if (started.reconciles_provisional_call_id) |alias| {
                alloc.free(@constCast(alias));
            }
            alloc.free(@constCast(started.tool_name));
            if (started.arguments_json) |arguments_json| {
                alloc.free(@constCast(arguments_json));
            }
            if (started.own_arguments_json) |own| alloc.free(@constCast(own));
            freeMcpToolName(alloc, started.mcp_tool);
        },
        .progress => |progress| {
            alloc.free(@constCast(progress.id.call_id));
            alloc.free(@constCast(progress.text));
        },
        .terminal => |terminal| {
            alloc.free(@constCast(terminal.id.call_id));
            alloc.free(@constCast(terminal.outcome.summary));
            if (terminal.result) |result| alloc.free(@constCast(result));
            freeToolResultMemory(alloc, terminal.result_memory);
            if (terminal.command_artifact_handle) |handle| alloc.free(@constCast(handle));
            if (terminal.resolved_path) |path| alloc.free(@constCast(path));
        },
        .turn_finished => {},
    }
}

fn dupeMcpToolName(alloc: std.mem.Allocator, source: ?types.McpToolName) !?types.McpToolName {
    const name = source orelse return null;
    const server = try alloc.dupe(u8, name.server);
    errdefer alloc.free(server);
    return .{ .server = server, .tool = try alloc.dupe(u8, name.tool) };
}

fn freeMcpToolName(alloc: std.mem.Allocator, name: ?types.McpToolName) void {
    const value = name orelse return;
    alloc.free(@constCast(value.server));
    alloc.free(@constCast(value.tool));
}

fn dupeToolResultMemory(
    alloc: std.mem.Allocator,
    source: ?types.ToolResultMemory,
) !?types.ToolResultMemory {
    const memory = source orelse return null;
    const output_handle = if (memory.output_handle) |handle|
        try alloc.dupe(u8, handle)
    else
        null;
    errdefer if (output_handle) |handle| alloc.free(handle);
    const preview = if (memory.preview) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (preview) |value| alloc.free(value);
    const notice = if (memory.notice) |value|
        try alloc.dupe(u8, value)
    else
        null;
    errdefer if (notice) |value| alloc.free(value);
    const command_output_replay = if (memory.command_output_replay) |replay|
        try types.dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| types.freeCommandOutputReplay(alloc, replay);
    const quiet_crossing: ?types.QuietCrossing = if (memory.quiet_crossing) |crossing|
        .{ .command = try alloc.dupe(u8, crossing.command), .quiet_ms = crossing.quiet_ms, .activity = crossing.activity }
    else
        null;
    errdefer if (quiet_crossing) |crossing| alloc.free(crossing.command);
    const opened_record = try types.dupeOpenedRecord(alloc, memory.opened_record);
    errdefer types.freeOpenedRecord(alloc, opened_record);
    const display_output = if (memory.display_output) |value| try alloc.dupe(u8, value) else null;
    errdefer if (display_output) |value| alloc.free(value);
    return .{
        .output_handle = output_handle,
        .preview = preview,
        .notice = notice,
        .output_bytes = memory.output_bytes,
        .stored_output_bytes = memory.stored_output_bytes,
        .truncated = memory.truncated,
        .model_view_covers_full_file = memory.model_view_covers_full_file,
        .command_output_replay = command_output_replay,
        .command_process_presentation = memory.command_process_presentation,
        .terminal_action_presentation = memory.terminal_action_presentation,
        .quiet_crossing = quiet_crossing,
        .subagent_started = memory.subagent_started,
        .opened_record = opened_record,
        .command_placement = memory.command_placement,
        .display_output = display_output,
    };
}

fn freeToolResultMemory(
    alloc: std.mem.Allocator,
    memory: ?types.ToolResultMemory,
) void {
    const value = memory orelse return;
    if (value.output_handle) |handle| alloc.free(@constCast(handle));
    if (value.preview) |preview| alloc.free(@constCast(preview));
    if (value.notice) |notice| alloc.free(@constCast(notice));
    if (value.command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    }
    if (value.quiet_crossing) |crossing| alloc.free(@constCast(crossing.command));
    types.freeOpenedRecord(alloc, value.opened_record);
    if (value.display_output) |display| alloc.free(@constCast(display));
}

const PlacementLog = struct {
    accepted: [64]bool = @splat(false),
    delivered: [64]bool = @splat(false),
    last: ?u32 = null,

    fn deliver(self: *PlacementLog, text: []const u8) !void {
        const n = try std.fmt.parseInt(u32, text[1..], 10);
        try std.testing.expect(self.accepted[n]);
        try std.testing.expect(!self.delivered[n]);
        if (self.last) |last| try std.testing.expect(n > last);
        self.delivered[n] = true;
        self.last = n;
    }

    fn expectAllDelivered(self: *const PlacementLog) !void {
        for (self.accepted, self.delivered) |accepted, delivered| try std.testing.expect(!accepted or delivered);
    }
};
