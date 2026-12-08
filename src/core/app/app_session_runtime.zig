const std = @import("std");
const collections = @import("../shared/collections.zig");
const agents = @import("../agents/agents.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const question_answer = @import("../agent/question_answer.zig");
const config_runtime = @import("../config/config_runtime.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const tool_admission = @import("../agent/runtime/tool_admission.zig");
const tool_presentation = @import("../agent/runtime/tool_presentation.zig");
const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const host_capability = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const diff = @import("../output/diff.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const app_lifecycle = @import("app_lifecycle.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const image_attachments = @import("../images/image_attachments.zig");
const core_input_runtime = @import("../input/runtime.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const self_exe = @import("../shared/self_exe.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const session_runtime = @import("../session/session.zig");
const session_catalog = @import("../session/session_catalog.zig");
const session_codec = @import("../session/session_codec.zig");
const continuation = @import("../continuation/continuation.zig");
const js_host_session_store = @import("../session/js_host_session_store.zig");
const session_child_store = @import("../session/session_child_store.zig");
const result_store = @import("../session/result_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const tooling_presentation = @import("../tooling/tool_presentation.zig");
const tool_args = @import("../tooling/tool_args.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const toolbox = @import("../tooling/toolbox.zig");
const captured_command = @import("../tooling/captured_command.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const session_title_generation = @import("../session/session_title_generation.zig");
const session_adapter = @import("../session/session_adapter.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const session_store = @import("../session/session_store.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const subagent_reports = @import("../subagent/reports.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const recovery_prompt = @import("../shared/recovery_prompt.zig");
const subagent_authority = @import("../subagent/authority.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const builtin_tools = @import("../../builtins/tools.zig");
const types = @import("../shared/types.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const full_transcript_metadata = @import("../output/full_transcript_metadata.zig");
const history_range = @import("../shared/history_range.zig");
const permissions = @import("../permissions/permissions.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const operation_control = @import("../mcp/operation_control.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const resume_projection = @import("../../ui/transcript/resume_projection.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const ui_input = @import("../../ui/input/runtime.zig");
const ui_render = @import("../../ui/render.zig");
const update_notes = @import("../upgrade/update_notes.zig");
const update_target = @import("../upgrade/update_target.zig");
const session_persistence = @import("../session/session_persistence.zig");
const BackgroundSessionPolicy = session_persistence.BackgroundSessionPolicy;
const LiveSessionWait = session_persistence.LiveSessionWait;
pub const SessionPickerScope = session_persistence.SessionPickerScope;
pub const ResumeHandoffIntent = session_persistence.ResumeHandoffIntent;
pub const SessionPicker = session_persistence.SessionPicker;
const SessionPickerCatalogCache = session_persistence.SessionPickerCatalogCache;
const SessionPickerLoad = session_persistence.SessionPickerLoad;
const TitleGenerationLoad = session_persistence.TitleGenerationLoad;
const JsHostSessionStore = session_persistence.JsHostSessionStore;
const PendingCancelledCommand = session_persistence.PendingCancelledCommand;
pub const Persistence = session_persistence.Persistence;
pub const TranscriptArchiveBoundaries = session_persistence.TranscriptArchiveBoundaries;
const optionalStringEql = session_persistence.optionalStringEql;
const applySessionPickerCatalogPage = session_persistence.applySessionPickerCatalogPage;
const selectionAfterLoadedPage = session_persistence.selectionAfterLoadedPage;
const resumePageLimitForRows = session_persistence.resumePageLimitForRows;

pub fn forkMenuProjection(menu: *const session_persistence.ForkMenu) render_input.ForkMenuProjection {
    return .{
        .points = menu.points,
        .selected = menu.selected,
        .window_start = menu.window_start,
        .question = if (menu.question) |children| copyableCount(children) else null,
    };
}

fn copyableCount(children: []const session_adapter.Child) usize {
    var count: usize = 0;
    for (children) |child| {
        if (subagent_child_state.copyableAtFork(child)) count += 1;
    }
    return count;
}

const Allocator = std.mem.Allocator;
const live_session_handoff_timeout_ms: u64 = 2_000;
const live_session_worker_cancel_timeout_ms: u64 = 5_000;

const LiveSessionTransitionEvent = union(enum) {
    request: BackgroundSessionPolicy,
    settle,
};

const LiveSessionTransitionAction = union(enum) {
    apply_now: BackgroundSessionPolicy,
    cancel_and_defer,
    apply_pending: BackgroundSessionPolicy,
    none,
};

const LiveSessionTransitionDecision = struct {
    pending_policy: ?BackgroundSessionPolicy,
    action: LiveSessionTransitionAction,
};

const LiveSessionTimeout = enum { worker, geometry };

fn liveSessionWaitTimeout(wait: LiveSessionWait, processing: bool, now_ms: u64) ?LiveSessionTimeout {
    return switch (wait) {
        .worker => |started| if (processing and now_ms -| started >= live_session_worker_cancel_timeout_ms) .worker else null,
        .geometry => |started| if (!processing and now_ms -| started >= live_session_handoff_timeout_ms) .geometry else null,
    };
}

fn savedNoticePainted(rows: anytype, entry_id: u32) bool {
    const tail_entry_id = @import("../../ui/transcript/store.zig").tail_entry_id;
    for (rows) |row| {
        const painted_id: ?u32 = switch (row.source) {
            .entry => |entry| entry.entry_id,
            .folded_command_output => |folded| folded.entry_id,
            else => null,
        };
        if (painted_id) |id| {
            if (id != tail_entry_id and id >= entry_id) return true;
        }
    }
    return false;
}

fn decideLiveSessionTransition(
    cooperative: bool,
    processing: bool,
    pending_policy: ?BackgroundSessionPolicy,
    event: LiveSessionTransitionEvent,
) LiveSessionTransitionDecision {
    return switch (event) {
        .request => |policy| if (!cooperative or !processing)
            .{
                .pending_policy = null,
                .action = .{ .apply_now = policy },
            }
        else if (pending_policy == null)
            .{
                .pending_policy = policy,
                .action = .cancel_and_defer,
            }
        else
            .{
                .pending_policy = policy,
                .action = .none,
            },
        .settle => if (processing)
            .{
                .pending_policy = pending_policy,
                .action = .none,
            }
        else if (pending_policy) |policy|
            .{
                .pending_policy = null,
                .action = .{ .apply_pending = policy },
            }
        else
            .{
                .pending_policy = null,
                .action = .none,
            },
    };
}

fn nextImageIdForResume(alloc: Allocator, history: []const types.HistoryTurn) !usize {
    const restored_catalog = try session_runtime.collect_image_catalog(
        alloc,
        history,
        &.{},
    );
    defer types.freeImageAttachmentSlice(alloc, restored_catalog);
    return (try image_attachments.calculate_next_image_id(restored_catalog)).next_id;
}

const UpgradeNotice = struct {
    version: []const u8,
    channel: update_target.Channel,
    previous_revision: []const u8,
    revision: []const u8,
};

const ResumeNotice = union(enum) {
    session,
    upgrade: UpgradeNotice,
    fork: []const u8,
};

fn writeUpgradeNoticeBody(writer: *std.Io.Writer, upgrade: UpgradeNotice) !void {
    try writer.writeAll("fx has been updated to ");
    if (upgrade.channel == .dev and update_target.isValidRevision(upgrade.revision)) {
        try writer.print("dev {s} (v{s})", .{
            upgrade.revision[0..@min(upgrade.revision.len, 12)],
            update_target.normalizeVersion(upgrade.version),
        });
    } else {
        try writer.print("v{s}", .{update_target.normalizeVersion(upgrade.version)});
    }
    if (update_notes.destination(
        upgrade.channel,
        upgrade.version,
        upgrade.previous_revision,
        upgrade.revision,
    )) |notes| {
        try writer.writeByte(' ');
        try notes.writeHyperlinkLabel(writer);
    }
}

pub const ResumeHandoffState = struct {
    intent: ResumeHandoffIntent,
    has_writable_session: bool,
    is_pristine: bool,
};

pub fn shouldCreateResumeHandoff(state: ResumeHandoffState) bool {
    return state.intent != .none and
        state.has_writable_session and
        (!state.is_pristine or state.intent == .upgrade_requested);
}

const InterruptedTurnEnd = enum { none, cancellation, notice };

fn interruptedTurnEnd(entry: types.InterruptedHistoryTurn, wrote_cancelled_call: bool) InterruptedTurnEnd {
    if (entry.yielded) return .none;
    return switch (entry.terminal_reason) {
        .cancelled => if (entry.cancelled_command == null and !wrote_cancelled_call and entry.cancellation_origin == .turn) .cancellation else .none,
        .failed => .notice,
    };
}

const CheckpointAction = union(enum) {
    keep,
    clear,
    set: struct {
        checkpoint: *const session_codec.RecoveryCheckpoint,
        turn: session_persistence.SavedTurnKey,
    },
};

fn turnCheckpoint(
    alloc: Allocator,
    user: types.UserTurn,
    execution: types.ExecutionMemory,
    provider: model_provider.ProviderId,
    model: []const u8,
) !session_codec.RecoveryCheckpoint {
    return session_codec.unsentTurnCheckpoint(user, execution, provider, model).dupe(alloc);
}

pub const ResumeHandoff = struct {
    session_id: []u8,

    pub fn deinit(self: *ResumeHandoff, alloc: Allocator) void {
        alloc.free(self.session_id);
        self.* = undefined;
    }
};

pub const ShutdownOutcome = struct {
    handoff: ?ResumeHandoff = null,
    failure: ?anyerror = null,

    pub fn deinit(self: *ShutdownOutcome, alloc: Allocator) void {
        if (self.handoff) |*handoff| handoff.deinit(alloc);
        self.* = undefined;
    }
};

pub const SessionPreferencePatch = struct {
    provider: ?model_provider.ProviderId = null,
    model: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,
    fast_mode: ?bool = null,
    ultrafast_mode: ?bool = null,

    pub fn userSettingsPatch(self: SessionPreferencePatch) config_runtime.UserSettingsPatch {
        var patch = config_runtime.UserSettingsPatch{
            .provider = self.provider,
            .effort = self.effort,
            .fast_mode = self.fast_mode,
            .ultrafast_mode = self.ultrafast_mode,
        };
        if (self.model) |model| patch.model_preference = .{
            .provider = self.provider orelse .gateway,
            .model = model,
        };
        return patch;
    }
};

pub const PreferenceCommitResult = struct {
    settings_outcome: ?config_runtime.CommitOutcome = null,
    settings_error: ?anyerror = null,
    settings_failure_cleanup: config_runtime.LegacyCleanup = .{},
    session_error: ?anyerror = null,

    pub fn deinit(self: *PreferenceCommitResult, alloc: Allocator) void {
        if (self.settings_outcome) |*outcome| outcome.deinit(alloc);
        self.settings_failure_cleanup.deinit(alloc);
        self.* = undefined;
    }
};

fn showsCommittedFilePresentation(call: types.ToolCall, result: types.PersistedToolResult) bool {
    return result.status == .success and
        (std.mem.eql(u8, call.name, "write_file") or std.mem.eql(u8, call.name, "edit_file"));
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn captureImageAttachment(
            app: *App,
            agent: *AppAgent,
            attachment: *types.ImageAttachment,
        ) !void {
            const snapshot_dir = try imageSnapshotStorageDir(app, agent);
            defer app.alloc.free(snapshot_dir);
            try image_attachments.captureImageSnapshot(
                app.alloc,
                attachment,
                snapshot_dir,
            );
            if (agent.session_persistence.v2 != null) try image_attachments.inlineCapturedSnapshot(app.alloc, attachment);
        }

        fn imageSnapshotStorageDir(app: *App, agent: *AppAgent) ![]u8 {
            return session_store.imageSnapshotTempDir(app.alloc, &agent.session_persistence.image_snapshot_temp_dir);
        }

        pub fn configureStartupPreferences(
            app: *App,
            agent: *AppAgent,
            provider: model_provider.ProviderId,
            configured_model: []const u8,
            model_source: config_runtime.ModelSource,
            selected_model: []const u8,
            effort: types.ReasoningEffort,
            fast_mode: bool,
            fast_mode_model_bound: bool,
            configured_ultrafast_mode: bool,
            ultrafast_process_override: ?bool,
            effort_process_override: ?types.ReasoningEffort,
            fast_process_override: ?bool,
            provider_process_override: ?model_provider.ProviderId,
        ) !void {
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.workspace_preferences,
                .{
                    .provider = provider,
                    .model = @constCast(configured_model),
                    .effort = effort,
                    .fast_mode = fast_mode,
                    .ultrafast_mode = configured_ultrafast_mode,
                },
            );
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                agent.session_persistence.workspace_preferences.?,
            );
            agent.session_persistence.fast_mode_model_bound = fast_mode_model_bound;
            if (agent.session_persistence.process_model_override) |model| {
                app.alloc.free(model);
                agent.session_persistence.process_model_override = null;
            }
            if (model_source == .process_override) {
                agent.session_persistence.process_model_override =
                    try app.alloc.dupe(u8, selected_model);
            }
            agent.session_persistence.process_effort_override = effort_process_override;
            agent.session_persistence.process_fast_override = fast_process_override;
            agent.session_persistence.process_ultrafast_override = ultrafast_process_override;
            agent.session_persistence.process_provider_override = provider_process_override;
            if (provider_process_override != null and
                agent.session_persistence.process_model_override == null)
            {
                agent.session_persistence.process_model_override =
                    try app.alloc.dupe(u8, selected_model);
            }
        }

        pub fn applyProcessModelOverride(app: *App, agent: *AppAgent) !void {
            const model = agent.session_persistence.process_model_override orelse return;
            const preferences = if (agent.session_persistence.session_preferences) |*value| value else return;
            const owned = try app.alloc.dupe(u8, model);
            app.alloc.free(preferences.model);
            preferences.model = owned;
            if (agent.session_persistence.process_provider_override) |provider| preferences.provider = provider;
        }

        fn conversionNotice(context: ?*anyopaque, text: []const u8) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            const app: *App = @ptrCast(@alignCast(context.?));
            const safe = text_utils.dupeTerminalSafeText(app.alloc, text) catch |err| {
                debug_trace.logf("convert", "action=NoticeDropped err={s}", .{@errorName(err)});
                return;
            };
            defer app.alloc.free(safe);
            app.writeDomainNotice(.{ .topic = "session", .tone = .information, .body = safe }, true) catch |err|
                debug_trace.logf("convert", "action=NoticeDropped err={s}", .{@errorName(err)});
        }

        pub fn conversionRefusal(agent: *AppAgent, alloc: Allocator, err: anyerror) ?[]u8 {
            if (err != error.InvalidSessionFormat) return null;
            const store = agent.session_persistence.v2_store orelse return null;
            const problem = store.conversionProblem() orelse return null;
            return text_utils.dupeTerminalSafeText(alloc, problem) catch null;
        }

        fn noteConversionProblem(app: *App, store: *const session_adapter.Store, err: anyerror) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            if (err != error.InvalidSessionFormat) return;
            const problem = store.conversionProblem() orelse return;
            var buffer: [640]u8 = undefined;
            const body = std.mem.print(&buffer, "This session can't be converted (InvalidSessionFormat): {f}", .{text_utils.terminalSafeText(problem)}) catch "This session can't be converted (InvalidSessionFormat).";
            app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |write_err|
                debug_trace.logf("convert", "action=NoticeDropped err={s}", .{@errorName(write_err)});
        }

        pub fn writeSessionsUnsavedNotice(app: *App, agent: *AppAgent) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            const err = agent.session_persistence.open_failure orelse return;
            const body = if (err == error.HomeNotSet)
                try app.alloc.dupe(u8, "Sessions are not saved: HOME is not set, so fx has no folder to keep them in. This chat cannot be resumed.")
            else
                try app.alloc.print(
                    "Sessions are not saved: fx could not open {s}/sessions ({s}). This chat cannot be resumed.",
                    .{ profile_paths.displayRoot(), @errorName(err) },
                );
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "session", .tone = .warning, .body = body }, true);
        }

        pub fn initializePersistence(
            app: *App,
            agent: *AppAgent,
            required: bool,
        ) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            const opened = session_adapter.Store.openFromEnv(app.alloc) catch |err| {
                if (required) return err;
                debug_trace.logf("session", "event=sessions_v2_unavailable err={s}", .{@errorName(err)});
                agent.session_persistence.open_failure = err;
                return;
            };
            const store = try agent.session_persistence.adoptStore(app.alloc, opened);
            store.notice = .{ .context = app, .emit = conversionNotice };
        }

        pub fn enableSessionStores(app: *App, agent: *AppAgent) void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                clearAcceptedInputHooks(agent);
                return;
            }
            const v2 = agent.session_persistence.v2 orelse {
                clearAcceptedInputHooks(agent);
                return;
            };
            if (comptime @hasDecl(@TypeOf(agent.session), "configureWebFetchArtifactBlobs")) {
                if (v2.childCapability()) |capability| {
                    agent.session.configureWebFetchArtifactBlobs(app.alloc, capability, v2.id());
                } else |err| {
                    debug_trace.logf("session", "event=sessions_v2_web_fetch_store_unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                    agent.session.clearWebFetchArtifacts();
                }
            }
            enableSubagentHostV2(app, agent, v2);
            syncAcceptedInputHooks(agent);
        }

        fn syncAcceptedInputHooks(agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "worker") or
                !@hasField(@FieldType(AppAgent, "worker"), "accepted_input_hooks") or
                !@hasDecl(@FieldType(AppAgent, "worker"), "setAcceptedInputHooks"))
            {
                return;
            }
            if (comptime !runtime_profile.allows(App, .durable_sessions)) {
                agent.worker.setAcceptedInputHooks(null);
                return;
            }
            if (agent.session_persistence.v2 != null) {
                agent.worker.setAcceptedInputHooks(.{
                    .ctx = &agent.session_persistence,
                    .record_accepted = recordAcceptedInputHook,
                    .record_withdrawn = recordWithdrawnInputHook,
                });
            } else {
                agent.worker.setAcceptedInputHooks(null);
            }
        }

        fn clearAcceptedInputHooks(agent: *AppAgent) void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            if (comptime !agents.hasAgentField(App, "worker") or
                !@hasField(@FieldType(AppAgent, "worker"), "accepted_input_hooks") or
                !@hasDecl(@FieldType(AppAgent, "worker"), "setAcceptedInputHooks"))
            {
                return;
            }
            agent.worker.setAcceptedInputHooks(null);
        }

        fn recordAcceptedInputHook(ctx: *anyopaque, text: []const u8, images: []const types.ImageAttachment) ?u64 {
            const persistence: *Persistence = @ptrCast(@alignCast(ctx));
            persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = persistence.v2 orelse {
                debug_trace.logf("session", "event=input_accepted_write_failed kind=user bytes={d} reason=no_session", .{text.len});
                return null;
            };
            return v2.recordInputAcceptedWithImages(text, images) catch |err| {
                debug_trace.logf("session", "event=input_accepted_write_failed kind=user bytes={d} err={s}", .{ text.len, @errorName(err) });
                return null;
            };
        }

        fn recordWithdrawnInputHook(ctx: *anyopaque, input_id: u64) void {
            const persistence: *Persistence = @ptrCast(@alignCast(ctx));
            persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = persistence.v2 orelse return;
            v2.recordInputWithdrawn(input_id) catch |err| {
                debug_trace.logf("session", "event=input_withdrawn_write_failed id={d} err={s}", .{ input_id, @errorName(err) });
            };
        }

        pub fn withdrawAcceptedInput(agent: *AppAgent, input_id: u64) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            try v2.recordInputWithdrawn(input_id);
        }

        pub fn beginInstanceSession(app: *App, agent: *AppAgent) !void {
            return beginFresh(app, agent, .instance_start, null);
        }

        const FreshStart = enum { instance_start, later };

        fn beginFresh(app: *App, agent: *AppAgent, start: FreshStart, carried: ?session_codec.DurableSessionPreferences) !void {
            closeWritableSession(app, agent);
            agent.session_persistence.conversation +%= 1;
            agent.total_input_tokens = 0;
            agent.total_output_tokens = 0;
            agent.total_web_search_requests = 0;
            if (comptime runtime_profile.allows(App, .js_host_sessions)) {
                try beginFreshJsHostSession(app, agent, carried);
            }
            defer syncTranscriptWindowSaveMode(app, agent);
            defer syncTranscriptArchiveAvailable(app, agent);
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            if (agent.session_persistence.v2_store) |v2_store| try beginFreshV2Session(app, agent, v2_store, start, carried);
        }

        fn savedPreferences(app: *App, agent: *AppAgent) ?session_codec.DurableSessionPreferences {
            if (comptime runtime_profile.allows(App, .js_host_sessions)) {
                if (jsHostSavedPreferences(app, agent)) |preferences| return preferences;
            }
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return null;
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return null;
            return v2.currentPreferences(app.alloc) catch |err| {
                debug_trace.logf("session", "saved preferences unavailable session={s} err={s}; the new session starts from the workspace's", .{ v2.id(), @errorName(err) });
                return null;
            };
        }

        pub fn syncTranscriptWindowSaveMode(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "shell")) return;
            if (comptime !@hasDecl(@TypeOf(app.shell), "setTranscriptWindowSaved")) return;
            if (!transcriptInContext(app, agent)) return;
            const saved = if (comptime @hasField(@TypeOf(agent.session_persistence), "v2")) agent.session_persistence.v2 != null else false;
            app.shell.setTranscriptWindowSaved(app.alloc, saved) catch |err| {
                debug_trace.logf("transcript_window", "save mode not set saved={} err={s}", .{ saved, @errorName(err) });
            };
        }

        pub fn ensureTranscriptWindow(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "shell")) return;
            if (comptime !@hasField(@TypeOf(app.shell), "transcript_window")) return;
            if (app.shell.transcript_window != null) return;
            syncTranscriptWindowSaveMode(app, agent);
        }

        fn beginFreshV2Session(
            app: *App,
            agent: *AppAgent,
            v2_store: *session_adapter.Store,
            start: FreshStart,
            carried: ?session_codec.DurableSessionPreferences,
        ) !void {
            const seed = carried orelse agent.session_persistence.workspace_preferences orelse
                return error.SessionPreferencesUnavailable;
            var preferences = try seed.dupe(app.alloc);
            defer preferences.deinit(app.alloc);
            if (comptime agents.hasAgentField(App, "profile")) {
                if (start == .instance_start) {
                    const profile = &agent.profile.profile;
                    if (profile.model) |model| {
                        const owned = try app.alloc.dupe(u8, model);
                        app.alloc.free(preferences.model);
                        preferences.model = owned;
                    }
                    if (profile.effort) |effort| preferences.effort = effort;
                }
            }
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                preferences,
            );
            var permission_state = try agent.session.snapshotPermissionState(app.alloc);
            defer permission_state.deinit(app.alloc);
            agent.session_persistence.v2 = session_adapter.Session.create(app.alloc, v2_store, app.workspace_root, .app, .{
                .preferences = preferences,
                .language = agent.session.languageSnapshot(),
                .permission_state = permission_state,
            }) catch |err| {
                try warnNonDurable(app, "session creation failed", err);
                return;
            };
        }

        fn jsHostSavedPreferences(app: *App, agent: *AppAgent) ?session_codec.DurableSessionPreferences {
            const owner = if (agent.session_persistence.js_host_session) |*value| value else return null;
            return owner.state.preferences.dupe(app.alloc) catch |err| {
                debug_trace.logf("session", "saved preferences unavailable session={s} err={s}; the new session starts from the workspace's", .{ owner.state.id, @errorName(err) });
                return null;
            };
        }

        fn beginFreshJsHostSession(app: *App, agent: *AppAgent, carried: ?session_codec.DurableSessionPreferences) !void {
            const preferences = carried orelse agent.session_persistence.workspace_preferences orelse
                return error.SessionPreferencesUnavailable;
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                preferences,
            );
            var state = try freshState(app, agent, preferences);
            errdefer state.deinit(app.alloc);
            if (agent.session_persistence.js_host_session) |*owner| owner.deinit(app.alloc);
            agent.session_persistence.js_host_session = .{
                .state = state,
                .revision = null,
            };
            state = undefined;
        }

        pub fn clearSession(app: *App, agent: *AppAgent) !void {
            try resetSessionWithBackgroundPolicy(app, agent, .carry_forward);
        }

        pub fn newSession(app: *App, agent: *AppAgent) !void {
            try resetSessionWithBackgroundPolicy(app, agent, .carry_forward);
        }

        pub fn resetSession(app: *App, agent: *AppAgent) !void {
            try resetSessionWithBackgroundPolicy(app, agent, .stop_forget);
        }

        fn resetSessionWithBackgroundPolicy(
            app: *App,
            agent: *AppAgent,
            background_policy: BackgroundSessionPolicy,
        ) !void {
            if (comptime @hasDecl(@TypeOf(agent.worker), "holdSessionTransition")) {
                agent.worker.holdSessionTransition();
            }
            errdefer {
                agent.session_persistence.pending_live_session_wait = null;
                releaseLiveSessionTransitionHold(app, agent);
            }
            const previous_policy = agent.session_persistence.pending_live_session_policy;
            const processing = agent.worker.isProcessing();
            const decision = decideLiveSessionTransition(
                runtime_profile.allows(App, .cooperative_agent),
                processing,
                previous_policy,
                .{ .request = background_policy },
            );
            if (previous_policy == null) {
                const now = operation_control.monotonicMillis(io_mod.getIo());
                agent.session_persistence.pending_live_session_wait = if (processing) .{ .worker = now } else .{ .geometry = now };
            }
            if (previous_policy) |previous| {
                if (decision.pending_policy) |next| {
                    if (previous != next) {
                        debug_trace.logf(
                            "session",
                            "event=live_session_transition_coalesced previous={s} next={s}",
                            .{ @tagName(previous), @tagName(next) },
                        );
                    }
                }
            }
            agent.session_persistence.pending_live_session_policy = decision.pending_policy;
            switch (decision.action) {
                .apply_now => |policy| {
                    if (!freshSessionResizeReady(app)) {
                        agent.session_persistence.pending_live_session_policy = policy;
                        if (processing) agent.worker.requestCancel();
                        debug_trace.logf("session", "event=live_session_transition_deferred reason=resize_pending", .{});
                        return;
                    }
                    applyLiveSessionTransition(app, agent, policy) catch |err| {
                        if (handleScrollbackHandoffError(app, agent, policy, err)) return;
                        return err;
                    };
                },
                .cancel_and_defer => agent.worker.requestCancel(),
                .none => if (decision.pending_policy == null) {
                    agent.session_persistence.pending_live_session_wait = null;
                    releaseLiveSessionTransitionHold(app, agent);
                },
                .apply_pending => unreachable,
            }
        }

        fn freshSessionResizeReady(app: *App) bool {
            if (comptime @hasField(@TypeOf(app.shell), "has_committed_frame")) {
                if (!app.shell.has_committed_frame) return true;
            }
            if (comptime @hasDecl(App, "admitPendingResizeSignal")) {
                _ = app.admitPendingResizeSignal("session_handoff");
            }
            if (!shell_runtime.resizeLifecycleIdle(&app.shell)) return false;
            if (comptime !host_target.is_wasm and @hasField(App, "terminal")) {
                const actual = app.terminal.queryLayout(app.shell.layout.rows -| app.shell.layout.content_bottom) catch return false;
                if (actual.cols != app.shell.layout.cols or actual.rows != app.shell.layout.rows) return false;
            }
            return true;
        }

        fn handleScrollbackHandoffError(app: *App, agent: *AppAgent, policy: BackgroundSessionPolicy, err: anyerror) bool {
            switch (err) {
                error.SessionScrollbackHandoffUnavailable,
                error.SessionScrollbackHandoffIncomplete,
                => {
                    agent.session_persistence.pending_live_session_policy = policy;
                    debug_trace.logf("session", "event=live_session_transition_deferred reason=scrollback_handoff err={s}", .{@errorName(err)});
                    return true;
                },
                error.SessionScrollbackHandoffGeometryChanged => {
                    agent.session_persistence.pending_live_session_policy = null;
                    agent.session_persistence.pending_live_session_wait = null;
                    app.shell.cancelSessionScrollbackHandoff("geometry_changed");
                    releaseLiveSessionTransitionHold(app, agent);
                    debug_trace.logf("session", "event=live_session_transition_cancelled reason=scrollback_handoff_geometry_changed", .{});
                    noteSwitchSaveFailure(app, agent);
                    if (comptime @hasDecl(App, "writeDomainNotice")) {
                        app.writeDomainNotice(.{
                            .topic = "session",
                            .tone = .warning,
                            .body = "Session change cancelled after a terminal resize. The old session was kept; an active turn may have been cancelled. Retry the command.",
                        }, true) catch |notice_err| {
                            debug_trace.logf("session", "event=transition_cancel_notice_dropped err={s}", .{@errorName(notice_err)});
                        };
                    }
                    return true;
                },
                else => return false,
            }
        }

        pub fn cancelPendingLiveSessionForInputLimit(app: *App, agent: *AppAgent) !void {
            try cancelPendingLiveSessionForInput(app, agent, "deferred_input_limit", "Session change cancelled because input arrived faster than it could finish. Your input is still being delivered to the old session; retry the command.");
        }

        pub fn cancelPendingLiveSessionForTimeout(app: *App, agent: *AppAgent) !void {
            try cancelPendingLiveSessionForInput(app, agent, "resize_timeout", "Session change cancelled because the terminal resize did not settle. Continuing in the old session; retry the command.");
        }

        fn cancelPendingLiveSessionForWorkerTimeout(app: *App, agent: *AppAgent) !void {
            try cancelPendingLiveSessionForInput(app, agent, "worker_timeout", "Session change cancelled because the active turn did not stop. Continuing in the old session; retry the command.");
        }

        fn cancelPendingLiveSessionForInput(app: *App, agent: *AppAgent, reason: []const u8, notice: []const u8) !void {
            if (agent.session_persistence.pending_live_session_policy == null) return;
            agent.session_persistence.pending_live_session_policy = null;
            agent.session_persistence.pending_live_session_wait = null;
            try giveUpScrollbackHandoff(app, reason);
            releaseLiveSessionTransitionHold(app, agent);
            debug_trace.logf("session", "event=live_session_transition_cancelled reason={s}", .{reason});
            noteSwitchSaveFailure(app, agent);
            try app.writeDomainNotice(.{ .topic = "session", .tone = .warning, .body = notice }, true);
        }

        fn giveUpScrollbackHandoff(app: *App, reason: []const u8) !void {
            if (comptime !@hasField(@TypeOf(app.shell), "pending_session_scrollback_handoff") or !@hasField(App, "metrics")) return;
            const pending = app.shell.pending_session_scrollback_handoff orelse return;
            app.shell.cancelSessionScrollbackHandoff(reason);
            if (pending.remaining_rows < pending.total_rows) {
                try app.shell.requestTerminalReset(&app.metrics);
                debug_trace.logf("session", "event=scrollback_handoff_reset reason={s} pushed_rows={d}", .{ reason, pending.total_rows - pending.remaining_rows });
            }
        }

        pub fn settlePendingLiveSessionTransition(app: *App, agent: *AppAgent) !void {
            if (agent.session_persistence.pending_live_session_policy == null) return;
            const processing = agent.worker.isProcessing();
            if (processing) try giveUpScrollbackHandoff(app, "agent_busy");
            const now = operation_control.monotonicMillis(io_mod.getIo());
            var wait = agent.session_persistence.pending_live_session_wait orelse if (processing) LiveSessionWait{ .worker = now } else LiveSessionWait{ .geometry = now };
            if (wait == .worker and !processing) wait = .{ .geometry = now };
            agent.session_persistence.pending_live_session_wait = wait;
            if (liveSessionWaitTimeout(wait, processing, now)) |timeout| {
                switch (timeout) {
                    .worker => try cancelPendingLiveSessionForWorkerTimeout(app, agent),
                    .geometry => try cancelPendingLiveSessionForTimeout(app, agent),
                }
                return;
            }
            errdefer {
                agent.session_persistence.pending_live_session_wait = null;
                releaseLiveSessionTransitionHold(app, agent);
            }
            const decision = decideLiveSessionTransition(
                runtime_profile.allows(App, .cooperative_agent),
                processing,
                agent.session_persistence.pending_live_session_policy,
                .settle,
            );
            agent.session_persistence.pending_live_session_policy = decision.pending_policy;
            switch (decision.action) {
                .apply_pending => |policy| {
                    if (comptime @hasDecl(@TypeOf(app.shell), "sessionScrollbackHandoffPending")) {
                        if (app.shell.sessionScrollbackHandoffPending()) {
                            if (comptime @hasDecl(App, "admitPendingResizeSignal")) {
                                _ = app.admitPendingResizeSignal("session_handoff");
                            }
                            if (!shell_runtime.resizeLifecycleIdle(&app.shell)) {
                                _ = handleScrollbackHandoffError(app, agent, policy, error.SessionScrollbackHandoffGeometryChanged);
                                return;
                            }
                        }
                    }
                    applyIdleLiveSessionTransition(app, agent, policy, true) catch |err| {
                        if (handleScrollbackHandoffError(app, agent, policy, err)) return;
                        return err;
                    };
                    try installFreshLiveSession(app, agent);
                },
                .none => {},
                .apply_now, .cancel_and_defer => unreachable,
            }
        }

        fn applyLiveSessionTransition(
            app: *App,
            agent: *AppAgent,
            background_policy: BackgroundSessionPolicy,
        ) !void {
            try prepareLiveSessionTransition(app, agent, background_policy, true);
            try installFreshLiveSession(app, agent);
        }

        fn installFreshLiveSession(app: *App, agent: *AppAgent) !void {
            defer {
                agent.session_persistence.pending_live_session_wait = null;
                releaseLiveSessionTransitionHold(app, agent);
            }
            errdefer noteSwitchSaveFailure(app, agent);
            var carried = agent.session_persistence.next_session_preferences;
            agent.session_persistence.next_session_preferences = null;
            defer if (carried) |*value| value.deinit(app.alloc);
            const keeps_process_model = runsProcessModel(app, agent);
            try beginFresh(app, agent, .later, carried);
            enableSessionStores(app, agent);
            if (keeps_process_model) try applyProcessModelOverride(app, agent);
            try finishLiveSessionTransition(app);
            try noteStoppedSubagentTasks(app, agent);
            try noteKeptQueuedPrompts(app, agent);
            noteSwitchSaveFailure(app, agent);
        }

        fn noteSwitchSaveFailure(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "switch_deferred_save_failure"))
            {
                return;
            }
            const failure = agent.session_persistence.switch_deferred_save_failure orelse return;
            agent.session_persistence.switch_deferred_save_failure = null;
            writeDroppedSaveFailureNotice(app, failure, "session_switch");
        }

        fn noteKeptQueuedPrompts(app: *App, agent: *AppAgent) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "switch_kept_queued_prompts"))
            {
                return;
            }
            const kept = agent.session_persistence.switch_kept_queued_prompts;
            agent.session_persistence.switch_kept_queued_prompts = 0;
            if (kept == 0) return;
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var buf: [128]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            const body = if (kept == 1)
                "1 queued prompt was not sent. It comes back when you reopen this session."
            else blk: {
                try w.print("{d} queued prompts were not sent. They come back when you reopen this session.", .{kept});
                break :blk w.buffered();
            };
            try app.writeDomainNotice(.{ .topic = "session", .tone = .neutral, .body = body }, true);
        }

        fn stopSubagentsForSwitch(app: *App, agent: *AppAgent) !usize {
            if (comptime !@hasField(App, "child_agents")) return 0;
            return @import("app_agents_runtime.zig").Runtime(App).stopSubagentsForSwitch(app, agent);
        }

        fn noteStoppedSubagentTasks(app: *App, agent: *AppAgent) !void {
            const stopped = agent.session_persistence.switch_stopped_tasks;
            agent.session_persistence.switch_stopped_tasks = 0;
            if (stopped == 0) return;
            var buf: [128]u8 = undefined;
            const body = if (stopped == 1)
                "stopped 1 running subagent task; the subagent stays in the previous session"
            else
                try std.mem.print(&buf, "stopped {d} running subagent tasks; the subagents stay in the previous session", .{stopped});
            try app.writeDomainNotice(.{ .topic = "session", .tone = .neutral, .body = body }, true);
        }

        fn runsProcessModel(app: *App, agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "role")) return false;
            if (agent == &app.main_agent or agent.role != .instance) return false;
            if (agent.session_persistence.session_preferences == null) return false;
            return provider_runtime.runsProcessModel(app, agent);
        }

        fn releaseLiveSessionTransitionHold(app: *App, agent: *AppAgent) void {
            if (comptime @hasField(App, "terminal_input_runtime")) {
                if (comptime @hasDecl(@TypeOf(app.terminal_input_runtime), "hasDeferredSessionInput") and
                    @hasDecl(@TypeOf(app.terminal_input_runtime), "allowCurrentDeferredSessionInputForReplay"))
                {
                    if (app.terminal_input_runtime.hasDeferredSessionInput()) {
                        app.terminal_input_runtime.allowCurrentDeferredSessionInputForReplay();
                        return;
                    }
                }
            }
            if (comptime @hasDecl(@TypeOf(agent.worker), "releaseSessionTransitionHold")) {
                agent.worker.releaseSessionTransitionHold();
            }
        }

        pub fn finishDeferredSessionInputReplay(app: *App, agent: *AppAgent) void {
            if (agent.session_persistence.pending_live_session_policy != null) return;
            releaseLiveSessionTransitionHold(app, agent);
        }

        pub fn prepareLiveSessionResume(app: *App, agent: *AppAgent) !void {
            try prepareLiveSessionTransition(app, agent, .stop_forget, false);
        }

        pub fn finishLiveSessionResume(app: *App) !void {
            debug_trace.logf("session", "event=live_session_resume_redraw dropped=terminal_screen_and_scrollback reason=switched_session_redraws_conversation", .{});
            try app.shell.requestTerminalReset(&app.metrics);
            app.shell.render_requests.request(.footer);
        }

        fn prepareLiveSessionTransition(
            app: *App,
            agent: *AppAgent,
            background_policy: BackgroundSessionPolicy,
            preserve_scrollback: bool,
        ) !void {
            if (preserve_scrollback) {
                agent.worker.requestCancel();
            } else {
                beginLiveSessionCancellation(app, agent);
            }
            errdefer noteSwitchSaveFailure(app, agent);
            agent.worker.waitUntilIdle();
            try applyIdleLiveSessionTransition(app, agent, background_policy, preserve_scrollback);
        }

        fn beginLiveSessionCancellation(app: *App, agent: *AppAgent) void {
            agent.worker.requestCancel();
            if (comptime runtime_profile.allows(App, .durable_sessions) and
                agents.hasAgentField(App, "session_persistence") and
                @hasField(@TypeOf(agent.session_persistence), "switch_kept_queued_prompts") and
                @hasDecl(@TypeOf(agent.worker), "countPendingAcceptedUserPrompts"))
            {
                agent.session_persistence.switch_kept_queued_prompts = agent.worker.countPendingAcceptedUserPrompts();
            }
            if (comptime agents.hasAgentField(App, "session_persistence") and
                @hasField(@TypeOf(agent.session_persistence), "switch_deferred_save_failure"))
            {
                if (app.pacer.takeDeferredSaveFailure()) |failure| {
                    if (agent.session_persistence.switch_deferred_save_failure) |previous| {
                        debug_trace.logf(
                            "session",
                            "save failure notice dropped kind=semantic_notice size=1 reason=superseded_switch save_err={s}",
                            .{@errorName(previous)},
                        );
                    }
                    agent.session_persistence.switch_deferred_save_failure = failure;
                }
            }
            app_worker_runtime.Runtime(App).clearPacer(app, agent, "session_switch");
            if (comptime @hasDecl(App, "clearPendingSubmissionForSessionTransition")) {
                App.clearPendingSubmissionForSessionTransition(app, agent);
            } else {
                if (comptime @hasDecl(App, "clearPendingSubmission")) {
                    App.clearPendingSubmission(app, "session_transition");
                }
                agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
            }
        }

        fn retireLiveSessionCompaction(agent: *AppAgent) void {
            const observed = agent.worker.compactionActivitySnapshot();
            if (observed.operation) |op| {
                _ = agent.worker.dismissCompactionActivity(op.id, observed.revision);
            }
        }

        fn applyIdleLiveSessionTransition(
            app: *App,
            agent: *AppAgent,
            background_policy: BackgroundSessionPolicy,
            preserve_scrollback: bool,
        ) !void {
            const unpainted_save_failure = unpaintedSaveFailure(agent);
            if (preserve_scrollback) {
                if (comptime @hasField(App, "terminal")) {
                    if (comptime @hasField(@TypeOf(app.terminal), "alternate_screen_owner")) {
                        if (app.terminal.alternate_screen_owner != .none) return error.SessionScrollbackHandoffUnavailable;
                    }
                }
                if (!freshSessionResizeReady(app)) return error.SessionScrollbackHandoffUnavailable;
                try app.shell.commitVisibleTranscriptBeforeFreshSession(app.alloc, &app.metrics);
                beginLiveSessionCancellation(app, agent);
            }
            if (comptime @hasDecl(App, "markHeldModelQueryStale")) app.markHeldModelQueryStale();
            carryUnpaintedSaveFailure(agent, unpainted_save_failure);
            errdefer noteSwitchSaveFailure(app, agent);
            retireLiveSessionCompaction(agent);
            clearCachedSessionTitle(app, agent);
            agent.worker.discardEvents(std.heap.c_allocator);

            if (comptime @hasField(App, "subagents") and
                @hasDecl(@TypeOf(app.subagents), "clearProjection"))
            {
                app.subagents.clearProjection(app.alloc);
            }

            if (agent.session_persistence.next_session_preferences) |*previous| previous.deinit(app.alloc);
            agent.session_persistence.next_session_preferences = savedPreferences(app, agent);
            agent.session_persistence.switch_stopped_tasks = try stopSubagentsForSwitch(app, agent);
            closeWritableSession(app, agent);
            app.stopStream(agent);
            app.shell.clearTranscript(app.alloc);
            agent.session.reset(app.alloc);
            app.input_runtime.inputResetState().resetForSession(app.alloc);
            app.terminal_input_runtime.resetEscapeDecoder();
            app_permission_runtime.Runtime(App).clearSessionGrants(app, agent);
            app.clearPendingImages(agent);
            agent.change_tracker.clear(std.heap.c_allocator);
            diagnostics.resetSession();
            _ = background_policy;
            agent.context_snapshot.deinit(app.alloc);
            agent.approval_prompt.clear(app.alloc);
            if (comptime @hasField(App, "approval_screen")) {
                app.approval_screen.clear();
            }
            if (comptime @hasDecl(App, "returnLentQuestion")) app.returnLentQuestion();
            agent.question_prompt.discard(app.alloc, "session_reset");
            cancelSessionPicker(app, agent);
            agent.session_persistence.fork_menu.close(app.alloc);
            invalidateSessionPickerCaches(agent);
        }

        fn finishLiveSessionTransition(app: *App) !void {
            const welcome = try ui_render.welcomeMessage(app.alloc);
            defer app.alloc.free(welcome);
            try app.writeTranscriptClassified(welcome, true, .welcome);
            app.shell.render_requests.request(.footer);
            try shell_runtime.requestRedraw(&app.shell, &app.metrics, .replay_viewport);
        }

        pub fn resumeRequestedSession(app: *App, agent: *AppAgent) !void {
            return resumeRequestedSessionWithNotice(app, agent, .session);
        }

        pub fn writeUpgradeNotice(
            app: *App,
            version: []const u8,
            channel: update_target.Channel,
            previous_revision: []const u8,
            revision: []const u8,
        ) !void {
            try requestUpgradeRelaunchRedraw(app);
            var body: std.Io.Writer.Allocating = .init(app.alloc);
            defer body.deinit();
            try writeUpgradeNoticeBody(&body.writer, .{
                .version = version,
                .channel = channel,
                .previous_revision = previous_revision,
                .revision = revision,
            });
            try app.writeDomainNotice(.{ .topic = "", .tone = .success, .body = body.written() }, true);
        }

        pub fn queueInterruptedTurnHint(app: *App) void {
            app.main_agent.session_persistence.interrupted_turn_hint_pending = true;
        }

        pub fn collectInterruptedTurnHint(app: *App) void {
            const first = &app.main_agent;
            if (!first.session_persistence.interrupted_turn_hint_pending) return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            first.session_persistence.interrupted_turn_hint_pending = false;
            if (!@import("app_agents_runtime.zig").Runtime(App).firstOpen(app)) {
                debug_trace.logf("session", "event=interrupted_turn_hint_dropped reason=first_instance_closed", .{});
                return;
            }
            const v2_store = first.session_persistence.v2_store orelse return;
            if (!session_adapter.hasInterruptedTurn(v2_store, app.alloc, app.workspace_root)) return;
            debug_trace.logf("session", "event=interrupted_turn_hint", .{});
            app_worker_runtime.Runtime(App).pushSemanticNotice(app, first, .{
                .topic = "session",
                .tone = .neutral,
                .body = "Interrupted turn · /resume to continue",
            }) catch |err| {
                debug_trace.logf("session", "event=interrupted_turn_hint_failed err={s}", .{@errorName(err)});
            };
        }

        pub fn resumeRequestedSessionAfterUpgrade(
            app: *App,
            agent: *AppAgent,
            version: []const u8,
            channel: update_target.Channel,
            previous_revision: []const u8,
            revision: []const u8,
        ) !void {
            return resumeRequestedSessionWithNotice(app, agent, .{ .upgrade = .{
                .version = version,
                .channel = channel,
                .previous_revision = previous_revision,
                .revision = revision,
            } });
        }

        pub fn resumeSessionById(app: *App, agent: *AppAgent, session_id: []const u8) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return error.SessionPersistenceUnavailable;
            const v2_store = agent.session_persistence.v2_store orelse return error.SessionPersistenceUnavailable;
            const v2 = try session_adapter.Session.resumeSession(app.alloc, v2_store, .{ .id = session_id }, app.workspace_root, .app);
            try installResumedV2Session(app, agent, v2, .session);
        }

        fn resumeRequestedSessionWithNotice(
            app: *App,
            agent: *AppAgent,
            notice: ResumeNotice,
        ) !void {
            if (comptime runtime_profile.allows(App, .js_host_sessions) and
                !runtime_profile.allows(App, .durable_sessions))
            {
                return resumeRequestedJsHostSessionWithNotice(app, agent, notice);
            }
            var target = app.requested_resume orelse return;
            app.requested_resume = null;
            defer target.deinit(app.alloc);

            const v2_store = agent.session_persistence.v2_store orelse return error.SessionStoreUnavailable;
            const v2_target: session_adapter.Target = switch (target) {
                .pick => return openSessionPicker(app, agent),
                .last => .last,
                .remembered => .last_opened,
                .id => |session_id| .{ .id = session_id },
                .folder => return error.ResumeFolderUnresolved,
            };
            const v2 = try session_adapter.Session.resumeSession(app.alloc, v2_store, v2_target, app.workspace_root, .app);
            try installResumedV2Session(app, agent, v2, notice);
            errdefer closeWritableSession(app, agent);
            if (notice == .upgrade) try requestUpgradeRelaunchRedraw(app);
            try app.commitStartupResumeReplayAnchor();
        }

        fn requestUpgradeRelaunchRedraw(app: *App) !void {
            debug_trace.logf("session", "event=upgrade_relaunch_redraw dropped=terminal_screen_and_scrollback reason=relaunched_build_redraws_conversation", .{});
            try app.shell.requestTerminalReset(&app.metrics);
        }

        fn resumeRequestedJsHostSession(app: *App, agent: *AppAgent) !void {
            return resumeRequestedJsHostSessionWithNotice(app, agent, .session);
        }

        fn resumeRequestedJsHostSessionWithNotice(
            app: *App,
            agent: *AppAgent,
            notice: ResumeNotice,
        ) !void {
            var target = app.requested_resume orelse return;
            app.requested_resume = null;
            defer target.deinit(app.alloc);

            if (target == .pick) {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_restore outcome=dropped reason=picker_unsupported",
                    .{},
                );
                try continueWithFreshJsHostSession(app, agent);
                try app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .neutral,
                    .body = "session picker is unavailable in this host; use --resume last or a session ID",
                }, true);
                return;
            }

            var listed: ?[]js_host_session_store.Metadata = null;
            defer if (listed) |entries| {
                for (entries) |*entry| entry.deinit(app.alloc);
                app.alloc.free(entries);
            };
            const session_id = switch (target) {
                .pick => unreachable,
                .id => |id| id,
                .folder => return error.ResumeFolderUnresolved,
                .remembered, .last => latest: {
                    const entries = agent.session_persistence.js_host_store.list(app.alloc) catch |err| {
                        traceJsHostRestoreFailure("list", null, err);
                        try continueWithFreshJsHostSession(app, agent);
                        return;
                    };
                    listed = entries;
                    if (entries.len == 0) {
                        debug_trace.logf(
                            "session",
                            "event=js_host_session_restore outcome=dropped reason=missing_record target=last",
                            .{},
                        );
                        try continueWithFreshJsHostSession(app, agent);
                        return;
                    }
                    var latest_index: usize = 0;
                    for (entries[1..], 1..) |entry, index| {
                        if (entry.updated_at_ms > entries[latest_index].updated_at_ms) {
                            latest_index = index;
                        }
                    }
                    break :latest entries[latest_index].id;
                },
            };

            var loaded = (agent.session_persistence.js_host_store.load(app.alloc, session_id) catch |err| {
                traceJsHostRestoreFailure(jsHostLoadFailureStage(err), session_id, err);
                try continueWithFreshJsHostSession(app, agent);
                return;
            }) orelse {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_restore outcome=dropped reason=missing_record id={s}",
                    .{session_id},
                );
                try continueWithFreshJsHostSession(app, agent);
                return;
            };
            var loaded_owned = true;
            defer if (loaded_owned) loaded.deinit(app.alloc);

            const resend = loaded.state.recovery_checkpoint != null;
            if (resend) {
                appendCheckpointInterruptedTurn(app, &loaded.state) catch |err| {
                    traceJsHostRestoreFailure("checkpoint", session_id, err);
                    try continueWithFreshJsHostSession(app, agent);
                    return;
                };
            }

            var display = session_display_metadata.deriveFromHistory(
                app.alloc,
                loaded.state.history,
            ) catch |err| {
                traceJsHostRestoreFailure("display", session_id, err);
                try continueWithFreshJsHostSession(app, agent);
                return;
            };
            defer display.deinit(app.alloc);
            hydrateResumedSession(app, agent, loaded.state, &display, notice) catch |err| {
                traceJsHostRestoreFailure("hydrate", session_id, err);
                try continueWithFreshJsHostSession(app, agent);
                return;
            };

            if (agent.session_persistence.js_host_session) |*owner| owner.deinit(app.alloc);
            agent.session_persistence.js_host_session = .{
                .state = loaded.state,
                .revision = loaded.revision,
            };
            loaded_owned = false;
            loaded = undefined;
            try app.commitStartupResumeReplayAnchor();
            if (resend) {
                agent.session_persistence.pending_request_resume = .{
                    .record = null,
                    .continues = false,
                };
            }
        }

        fn appendCheckpointInterruptedTurn(app: *App, state: *session_codec.DurableSessionState) !void {
            if (state.recovery_checkpoint == null) return;
            const checkpoint = &state.recovery_checkpoint.?;
            var turn: types.HistoryTurn = .{ .interrupted = .{
                .user = try types.dupeUserTurn(app.alloc, checkpoint.user),
                .terminal_reason = .failed,
                .stopped_by_exit = true,
            } };
            errdefer types.freeHistoryTurn(app.alloc, turn);
            turn.interrupted.execution = try types.dupeExecutionMemory(app.alloc, checkpoint.execution);
            const grown = try app.alloc.alloc(types.HistoryTurn, state.history.len + 1);
            @memcpy(grown[0..state.history.len], state.history);
            grown[state.history.len] = turn;
            app.alloc.free(state.history);
            state.history = grown;
            checkpoint.deinit(app.alloc);
            state.recovery_checkpoint = null;
        }

        fn continueWithFreshJsHostSession(app: *App, agent: *AppAgent) !void {
            agent.session.reset(app.alloc);
            app.shell.clearTranscript(app.alloc);
            clearCachedSessionTitle(app, agent);
            try beginFreshJsHostSession(app, agent, null);
            try finishLiveSessionTransition(app);
        }

        fn jsHostLoadFailureStage(err: anyerror) []const u8 {
            return switch (err) {
                error.InvalidDurableField,
                error.InvalidDurableBytes,
                error.InvalidSessionFormat,
                error.InvalidSessionId,
                => "decode",
                else => "load",
            };
        }

        fn traceJsHostRestoreFailure(stage: []const u8, id: ?[]const u8, err: anyerror) void {
            if (id) |session_id| {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_restore outcome=dropped stage={s} id={s} err={s}",
                    .{ stage, session_id, @errorName(err) },
                );
            } else {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_restore outcome=dropped stage={s} err={s}",
                    .{ stage, @errorName(err) },
                );
            }
        }

        pub fn startResumedSessionWarmup(app: *App) void {
            if (comptime @hasDecl(App, "startModelCacheWarmup")) app.startModelCacheWarmup();
            if (comptime @hasField(App, "child_agents")) @import("app_agents_runtime.zig").Runtime(App).listRestoredSubagents(app);
        }

        pub fn resumeSelectedSession(app: *App, agent: *AppAgent) !bool {
            const picker = &agent.session_persistence.session_picker;
            const selected_id = picker.selectedId() orelse return false;
            const v2_store = agent.session_persistence.v2_store orelse return false;
            const open = &agent.session_persistence.session_picker_open;
            if (open.openingId() != null) {
                debug_trace.logf("session", "event=picker_open_ignored reason=open_in_flight session={s}", .{selected_id});
                return true;
            }
            picker.selection_failure = null;
            const request = try session_persistence.SessionPickerOpen.Request.init(selected_id, app.workspace_root);
            _ = try open.enter(v2_store, request);
            requestPickerFrame(app);
            return true;
        }

        fn openingSessionId(agent: *const AppAgent) ?[]const u8 {
            return agent.session_persistence.session_picker_open.openingId();
        }

        pub fn cancelSessionPickerOpen(app: *App, agent: *AppAgent) bool {
            const open = &agent.session_persistence.session_picker_open;
            if (open.openingId() == null) return false;
            open.cancel("escape");
            requestPickerFrame(app);
            return true;
        }

        fn requestPickerFrame(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        pub fn pollSessionPickerOpen(app: *App, agent: *AppAgent) !void {
            const open = &agent.session_persistence.session_picker_open;
            if (open.replaying()) |task| {
                advancePickerReplay(app, agent, task) catch |err| failPickerOpen(app, agent, task, err);
                return;
            }
            const task = open.completed() orelse return;
            switch (session_persistence.SessionPickerOpen.planDone(task.abandoned, task.stage, task.failure)) {
                .drop => {
                    debug_trace.logf("session", "event=picker_open_dropped reason=cancelled stage={s} session={s}", .{ @tagName(task.stage), task.request.session_id });
                    finishPickerOpen(app, agent);
                },
                .fail => failPickerOpen(app, agent, task, task.failure.?),
                .replay => {
                    if (comptime !@hasDecl(App, "beginResumeProjection")) {
                        return installDetached(app, agent, null);
                    }
                    _ = open.beginReplay();
                    const replay = PickerReplay.create(app, agent, task) catch |err| return failPickerOpen(app, agent, task, err);
                    task.replay = .{ .state = replay, .finalize_fn = PickerReplay.finalize, .deinit_fn = PickerReplay.destroy };
                    advancePickerReplay(app, agent, task) catch |err| failPickerOpen(app, agent, task, err);
                },
                .install => installDetached(app, agent, @ptrCast(@alignCast(task.replay.?.state))),
            }
        }

        fn installDetached(app: *App, agent: *AppAgent, replay: ?*PickerReplay) void {
            const task = agent.session_persistence.session_picker_open.detach();
            defer task.destroy();
            installPickedSession(app, agent, task, replay) catch |err| reportPickerOpenFailure(app, agent, task, err);
            requestPickerFrame(app);
        }

        fn finishPickerOpen(app: *App, agent: *AppAgent) void {
            agent.session_persistence.session_picker_open.finish() catch |err| {
                debug_trace.logf("session", "event=picker_open_failed stage=start err={s}", .{@errorName(err)});
                const picker = &agent.session_persistence.session_picker;
                if (picker.active) picker.selection_failure = session_catalog.classifyResumeFailure(err);
            };
            requestPickerFrame(app);
        }

        fn failPickerOpen(app: *App, agent: *AppAgent, task: *session_persistence.SessionPickerOpen.Task, err: anyerror) void {
            reportPickerOpenFailure(app, agent, task, err);
            finishPickerOpen(app, agent);
        }

        fn reportPickerOpenFailure(app: *App, agent: *AppAgent, task: *const session_persistence.SessionPickerOpen.Task, err: anyerror) void {
            debug_trace.logf("session", "event=picker_open_failed stage={s} session={s} err={s}", .{ @tagName(task.stage), task.request.session_id, @errorName(err) });
            noteConversionProblem(app, task.store, err);
            const picker = &agent.session_persistence.session_picker;
            const failure = session_catalog.classifyResumeFailure(err);
            const still_selected = if (picker.selectedId()) |selected| std.mem.eql(u8, selected, task.request.session_id) else false;
            if (still_selected) {
                picker.selection_failure = failure;
                return;
            }
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            const moved: ?[]u8 = if (picker.active) movedSelectionFailureNotice(app.alloc, picker, task.request.session_id, failure) catch null else null;
            defer if (moved) |text| app.alloc.free(text);
            const body = if (picker.active)
                moved orelse session_catalog.resumeFailureText(failure)
            else
                config_runtime.sessionConnectionNotice(err) orelse "Unable to resume selected session.";
            app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |write_err|
                debug_trace.logf("session", "event=picker_open_notice_dropped err={s}", .{@errorName(write_err)});
        }

        fn movedSelectionFailureNotice(alloc: Allocator, picker: *const session_persistence.SessionPicker, session_id: []const u8, failure: session_catalog.ResumeFailure) ![]u8 {
            const title = for (picker.summaries.items) |summary| {
                if (std.mem.eql(u8, summary.id, session_id)) break session_catalog.displayTitle(summary);
            } else session_id;
            const safe_title = try text_utils.dupeTerminalSafeText(alloc, title);
            defer alloc.free(safe_title);
            return alloc.print("{s}: {s}", .{ safe_title, session_catalog.resumeFailureText(failure) });
        }

        const PickerReplay = struct {
            alloc: Allocator,
            projection: resume_projection.ResumeProjection,
            labels: HistoricalSessionLabels,
            display: session_display_metadata.DisplayMetadata,
            first_diff_id: u32,
            notice_written: bool = false,
            has_prior_turns: bool = false,
            next: usize = 0,
            replay_ns: i128 = 0,
            longest_slice_ns: i128 = 0,

            fn create(app: *App, agent: *AppAgent, task: *session_persistence.SessionPickerOpen.Task) !*PickerReplay {
                const resumed = &task.resumed.?;
                const self = try app.alloc.create(PickerReplay);
                errdefer app.alloc.destroy(self);
                var display: session_display_metadata.DisplayMetadata = if (resumed.title) |title|
                    .{ .present = true, .title = try app.alloc.dupe(u8, title) }
                else
                    try session_display_metadata.deriveFromHistory(app.alloc, resumed.state.history);
                errdefer display.deinit(app.alloc);
                var projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, io_mod.milliTimestamp(), agent.next_diff_id);
                errdefer projection.deinit();
                try projection.runtime.setTranscriptWindowSaved(app.alloc, true);
                self.* = .{
                    .alloc = app.alloc,
                    .projection = projection,
                    .labels = .{ .workspace_root = app.workspace_root },
                    .display = display,
                    .first_diff_id = agent.next_diff_id,
                };
                return self;
            }

            fn finalize(state: *anyopaque) anyerror!void {
                const self: *PickerReplay = @ptrCast(@alignCast(state));
                try self.projection.finalize();
            }

            fn destroy(state: *anyopaque) void {
                const self: *PickerReplay = @ptrCast(@alignCast(state));
                self.projection.deinit();
                self.labels.deinit(self.alloc);
                self.display.deinit(self.alloc);
                self.alloc.destroy(self);
            }
        };

        fn advancePickerReplay(app: *App, agent: *AppAgent, task: *session_persistence.SessionPickerOpen.Task) !void {
            if (comptime !@hasDecl(App, "beginResumeProjection")) return;
            const replay: *PickerReplay = @ptrCast(@alignCast(task.replay.?.state));
            var sink = DetachedHistorySink(resume_projection.ResumeProjection){
                .app = app,
                .projection = &replay.projection,
                .labels = &replay.labels,
                .agent = agent,
                .session = task.session,
            };
            setSavedCallsRoot(app, if (task.ran_only_here) app.workspace_root else null);
            defer setSavedCallsRoot(app, null);
            const slice_started_ns = io_mod.nanoTimestamp();
            if (!replay.notice_written) {
                try writeResumeNotice(app, &sink, &replay.display, .session);
                for (task.notices.items) |text| try sink.appendNotice(.{ .topic = "session", .tone = .information, .body = text });
                task.clearNotices();
                replay.notice_written = true;
            }
            const turns = task.cycle.items;
            while (replay.next < turns.len) {
                try replayHistoryToSinkIncremental(app, agent, &sink, turns[replay.next..][0..1], &replay.has_prior_turns, &replay.labels);
                replay.next += 1;
                if (io_mod.nanoTimestamp() - slice_started_ns >= archive_replay_slice_ns) break;
            }
            const slice_ns = io_mod.nanoTimestamp() - slice_started_ns;
            replay.replay_ns += slice_ns;
            replay.longest_slice_ns = @max(replay.longest_slice_ns, slice_ns);
            if (replay.next < turns.len) return;
            try agent.session_persistence.session_picker_open.startFinalize();
        }

        fn installPickedSession(app: *App, agent: *AppAgent, task: *session_persistence.SessionPickerOpen.Task, replay: ?*PickerReplay) !void {
            if (comptime @hasDecl(App, "beginResumeProjection")) {
                if (replay.?.first_diff_id != agent.next_diff_id) return error.SessionPickerOpenStale;
            }
            const startup_pick = if (comptime @hasDecl(App, "takeStartupPickerGroupRestore")) app.takeStartupPickerGroupRestore(agent) else false;
            try app.prepareLiveSessionResume(agent);
            errdefer noteSwitchSaveFailure(app, agent);
            var resumed = task.resumed.?;
            task.resumed = null;
            defer resumed.deinit(std.heap.c_allocator);
            const v2 = task.takeSession();
            closeWritableSession(app, agent);
            agent.session_persistence.v2 = v2;
            errdefer closeWritableSession(app, agent);
            syncTranscriptWindowSaveMode(app, agent);
            setSavedCallsRoot(app, if (task.ran_only_here) app.workspace_root else null);
            defer setSavedCallsRoot(app, null);
            const previous_provider = provider_runtime.providerOf(app, agent);
            try restoreResumedAgentState(app, agent, resumed.state);
            if (comptime @hasDecl(App, "beginResumeProjection")) {
                const held = replay.?;
                if (held.display.present) try setCachedSessionTitle(app, agent, held.display.title);
                try app.installResumeProjection(agent, &held.projection, task.holds_previous_cycle);
                setResumedArchiveBoundary(app, agent, task.holds_previous_cycle);
                debug_trace.logf("session", "event=picker_open_installed session={s} turns={d} read_us={d} replay_us={d} longest_slice_us={d} finalize_us={d} total_us={d}", .{
                    v2.id(),
                    task.cycle.items.len,
                    @divTrunc(task.read_ns, std.time.ns_per_us),
                    @divTrunc(held.replay_ns, std.time.ns_per_us),
                    @divTrunc(held.longest_slice_ns, std.time.ns_per_us),
                    @divTrunc(task.finalize_ns, std.time.ns_per_us),
                    @divTrunc(io_mod.nanoTimestamp() - task.started_ns, std.time.ns_per_us),
                });
            } else {
                var display: session_display_metadata.DisplayMetadata = if (resumed.title) |title|
                    .{ .present = true, .title = try app.alloc.dupe(u8, title) }
                else
                    try session_display_metadata.deriveFromHistory(app.alloc, resumed.state.history);
                defer display.deinit(app.alloc);
                var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
                defer labels.deinit(app.alloc);
                var sink = LiveHistorySink(App){ .app = app, .agent = agent };
                _ = try replayWithResumeNotice(app, agent, &sink, &display, .session, resumed.state.history, &labels);
            }
            if (comptime @hasDecl(App, "restoreSessionCredential")) {
                try app.restoreSessionCredential(previous_provider);
            }
            enableSessionStores(app, agent);
            syncTranscriptArchiveAvailable(app, agent);
            noteInterruptedRequest(agent, v2);
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                try schedulePendingAcceptedInputsRestore(agent, v2);
            }
            startResumedSessionWarmup(app);
            try app.finishLiveSessionResume();
            try noteStoppedSubagentTasks(app, agent);
            try noteKeptQueuedPrompts(app, agent);
            noteSwitchSaveFailure(app, agent);
            task.showNotices(.{ .context = app, .emit = conversionNotice });
            startPendingResume(app, agent);
            if (startup_pick) {
                if (comptime @hasDecl(App, "restoreStartupPickerGroup")) app.restoreStartupPickerGroup();
            }
        }

        pub fn openForkMenu(app: *App, agent: *AppAgent) !void {
            const v2 = agent.session_persistence.v2 orelse return app.writeDomainNotice(.{
                .topic = "session",
                .tone = .warning,
                .body = "/fork needs a saved session",
            }, true);
            if (agent.stream.active) return app.writeDomainNotice(.{
                .topic = "session",
                .tone = .neutral,
                .body = "/fork is available once the current turn finishes",
            }, true);
            const points = try v2.forkPoints(app.alloc);
            if (points.len == 0) {
                session_adapter.Session.freeForkPoints(app.alloc, points);
                return app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .neutral,
                    .body = "nothing to fork yet",
                }, true);
            }
            const menu = &agent.session_persistence.fork_menu;
            menu.close(app.alloc);
            menu.* = .{ .points = points, .selected = points.len - 1 };
            app.shell.render_requests.request(.footer);
        }

        pub fn submitForkMenu(app: *App, agent: *AppAgent, bring: ?bool) !?[]u8 {
            const menu = &agent.session_persistence.fork_menu;
            if (menu.question) |children| {
                const yes = bring orelse return null;
                if (!yes) return try forkBeforeSelectedPrompt(app, agent, &.{});
                var arena = std.heap.ArenaAllocator.init(app.alloc);
                defer arena.deinit();
                var copies: std.ArrayList(session_adapter.Session.ChildCopy) = .empty;
                for (children) |child| {
                    if (!subagent_child_state.copyableAtFork(child)) continue;
                    try copies.append(arena.allocator(), try subagent_child_state.forkCopy(arena.allocator(), child));
                }
                return try forkBeforeSelectedPrompt(app, agent, copies.items);
            }
            const source = agent.session_persistence.v2 orelse return error.SessionStoreUnavailable;
            const children = try source.forkChildren(app.alloc, menu.points[menu.selected].turn);
            if (copyableCount(children) == 0) {
                session_adapter.freeChildren(app.alloc, children);
                return try forkBeforeSelectedPrompt(app, agent, &.{});
            }
            menu.question = children;
            app.shell.render_requests.request(.footer);
            return null;
        }

        fn forkBeforeSelectedPrompt(app: *App, agent: *AppAgent, copies: []const session_adapter.Session.ChildCopy) ![]u8 {
            const menu = &agent.session_persistence.fork_menu;
            const points = menu.points;
            const point = points[menu.selected];
            const question = menu.question;
            menu.* = .{};
            defer session_adapter.Session.freeForkPoints(app.alloc, points);
            defer if (question) |children| session_adapter.freeChildren(app.alloc, children);
            const source = agent.session_persistence.v2 orelse return error.SessionStoreUnavailable;
            const source_id = try app.alloc.dupe(u8, source.id());
            defer app.alloc.free(source_id);
            const prompt = try app.alloc.dupe(u8, point.prompt);
            errdefer app.alloc.free(prompt);
            const fork = try source.fork(app.alloc, .{
                .before_turn = point.turn,
                .workspace = app.workspace_root,
                .host = .app,
                .title = cachedSessionTitle(agent),
                .children = copies,
            });
            var fork_owned = true;
            errdefer if (fork_owned) fork.close();
            try app.prepareLiveSessionResume(agent);
            errdefer noteSwitchSaveFailure(app, agent);
            fork_owned = false;
            if (comptime turn_capture.supported) {
                if (agent.session_persistence.workspace_capture) agent.session_persistence.startForkCaptureCopy(app.alloc, fork.store.home, source_id, fork, copies);
            }
            try installResumedV2Session(app, agent, fork, .{ .fork = source_id });
            startResumedSessionWarmup(app);
            try app.finishLiveSessionResume();
            try noteStoppedSubagentTasks(app, agent);
            try noteKeptQueuedPrompts(app, agent);
            noteSwitchSaveFailure(app, agent);
            return prompt;
        }

        fn installResumedV2Session(app: *App, agent: *AppAgent, v2: *session_adapter.Session, notice: ResumeNotice) !void {
            var v2_owned = true;
            errdefer if (v2_owned) v2.close();
            var resumed = try v2.durableState(app.alloc, app.workspace_root);
            defer resumed.deinit(app.alloc);
            var display: session_display_metadata.DisplayMetadata = if (resumed.title) |title|
                .{ .present = true, .title = try app.alloc.dupe(u8, title) }
            else
                try session_display_metadata.deriveFromHistory(app.alloc, resumed.state.history);
            defer display.deinit(app.alloc);

            closeWritableSession(app, agent);
            agent.session_persistence.v2 = v2;
            v2_owned = false;
            errdefer closeWritableSession(app, agent);
            syncTranscriptWindowSaveMode(app, agent);
            setSavedCallsRoot(app, if (notice != .fork and try v2.ranOnlyIn(app.workspace_root)) app.workspace_root else null);
            defer setSavedCallsRoot(app, null);
            try hydrateResumedSession(app, agent, resumed.state, &display, notice);
            enableSessionStores(app, agent);
            syncTranscriptArchiveAvailable(app, agent);
            if (notice != .fork) {
                noteInterruptedRequest(agent, v2);
                if (comptime runtime_profile.allows(App, .durable_sessions)) {
                    try schedulePendingAcceptedInputsRestore(agent, v2);
                }
            }
        }

        fn schedulePendingAcceptedInputsRestore(agent: *AppAgent, v2: *session_adapter.Session) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            const reader = v2.pendingInputsReader();
            try agent.session_persistence.pending_input_restore.queue(v2.id(), reader);
        }

        fn resumeHandoffPending(app: *const App) bool {
            if (comptime !@hasField(App, "shell")) return false;
            const Shell = @TypeOf(app.shell);
            if (comptime @hasField(Shell, "installed_flow_unwritten")) {
                if (app.shell.installed_flow_unwritten) return true;
            }
            if (comptime @hasDecl(Shell, "transcriptCommitDiagnostic")) {
                if (app.shell.transcriptCommitDiagnostic().state == .recovering) return true;
            }
            return false;
        }

        pub fn pollPendingInputRestore(app: *App, agent: *AppAgent) !void {
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            const restore = &agent.session_persistence.pending_input_restore;
            restore.reapRetired();
            if (restore.state == .queued) {
                if (comptime @hasField(App, "shell")) {
                    if (app.shell.render_requests.hasReason(.first_frame)) return;
                }
                restore.startQueued() catch |err| {
                    debug_trace.logf("session", "event=pending_input_restore_start_failed err={s}", .{@errorName(err)});
                    return;
                };
            }
            const ready_session_id = restore.readySessionId() orelse return;
            const active_id = activeSessionId(agent);
            if (active_id == null or !std.mem.eql(u8, active_id.?, ready_session_id)) {
                const stale = restore.takeCompleted() orelse return;
                defer stale.deinit();
                try applyPendingInputRestore(app, agent, stale);
                return;
            }
            if (resumeHandoffPending(app)) return;
            const task = restore.takeCompleted() orelse return;
            defer task.deinit();
            try applyPendingInputRestore(app, agent, task);
        }

        fn applyPendingInputRestore(
            app: *App,
            agent: *AppAgent,
            task: *session_persistence.PendingInputRestore.Task,
        ) !void {
            const active_id = activeSessionId(agent) orelse {
                debug_trace.logf("session", "event=pending_input_restore_dropped reason=no_active_session session={s}", .{task.session_id});
                return;
            };
            if (!std.mem.eql(u8, active_id, task.session_id)) {
                debug_trace.logf(
                    "session",
                    "event=pending_input_restore_dropped reason=session_changed session={s} active={s}",
                    .{ task.session_id, active_id },
                );
                return;
            }
            if (task.failure) |err| {
                debug_trace.logf("session", "event=pending_input_restore_failed session={s} err={s}", .{ task.session_id, @errorName(err) });
                if (err != error.PendingInputRestoreCancelled) {
                    if (comptime @hasDecl(App, "writeDomainNotice")) {
                        const body = try session_adapter.formatPendingRestoreFailedNotice(app.alloc, err);
                        defer app.alloc.free(body);
                        app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |notice_err| {
                            debug_trace.logf("session", "event=restore_notice_failed err={s}", .{@errorName(notice_err)});
                        };
                    }
                }
                return;
            }
            const v2 = agent.session_persistence.v2 orelse {
                debug_trace.logf("session", "event=pending_input_restore_dropped reason=not_writable session={s}", .{task.session_id});
                return;
            };
            const pending = &(task.pending orelse return);
            if (pending.ids.len == 0 and pending.unreadable_ids.len == 0) return;

            var combined_text: std.ArrayList(u8) = .empty;
            defer combined_text.deinit(app.alloc);
            var staged_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty;
            defer staged_tokens.deinit(app.alloc);
            var staged_attachments: std.ArrayList(types.ImageAttachment) = .empty;
            defer {
                for (staged_attachments.items) |image| types.freeImageAttachment(app.alloc, image);
                staged_attachments.deinit(app.alloc);
            }

            const has_composer = comptime @hasField(App, "input_runtime");
            const has_images_owner = comptime agents.hasAgentField(App, "pending_images") and
                agents.hasAgentField(App, "next_image_id");
            var next_image_id: usize = if (has_images_owner) agent.next_image_id else 1;
            var failed_images: usize = 0;

            if (pending.ids.len > 0) {
                if (has_composer) {
                    if (app_worker_runtime.Runtime(App).giveBackBorrowedComposer(app, "pending_input_restored")) {
                        if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                    }
                    try returnToBrowsedDraft(app, agent, has_images_owner);
                }
                const existing_len = if (has_composer) app.input_runtime.edit_state.input.items.len else 0;
                const base_offset: usize = if (existing_len > 0) existing_len + 2 else 0;
                for (pending.texts, pending.images, 0..) |prompt_text, prompt_images, prompt_index| {
                    if (prompt_index > 0) try combined_text.appendSlice(app.alloc, "\n\n");
                    const prompt_verified: []const bool = if (prompt_index < task.image_verified.len)
                        task.image_verified[prompt_index]
                    else
                        &.{};
                    try stageAcceptedPromptRestore(
                        app.alloc,
                        prompt_text,
                        prompt_images,
                        prompt_verified,
                        base_offset,
                        has_composer and has_images_owner,
                        &next_image_id,
                        &failed_images,
                        &combined_text,
                        &staged_tokens,
                        &staged_attachments,
                    );
                }

                if (has_composer) {
                    if (has_images_owner) {
                        try app.input_runtime.entities.image_tokens.ensureUnusedCapacity(app.alloc, staged_tokens.items.len);
                        try agent.pending_images.ensureUnusedCapacity(app.alloc, staged_attachments.items.len);
                    }
                    if (existing_len == 0) {
                        try app.input_runtime.textReplacementState().replace(app.alloc, combined_text.items);
                    } else {
                        _ = app.input_runtime.edit_state.setCursor(existing_len);
                        const suffix = try std.mem.concat(app.alloc, u8, &.{ "\n\n", combined_text.items });
                        defer app.alloc.free(suffix);
                        try app.input_runtime.insertionState().insertSlice(app.alloc, suffix, .preserve);
                    }
                    if (has_images_owner) {
                        for (staged_tokens.items) |token| {
                            app.input_runtime.entities.registerImageTokenAssumeCapacity(token);
                        }
                        for (staged_attachments.items) |image| {
                            agent.pending_images.appendAssumeCapacity(image);
                            _ = image_attachments.allocateImageId(&agent.next_image_id);
                        }
                        staged_attachments.clearRetainingCapacity();
                    }
                    if (comptime @hasField(App, "shell")) {
                        app.shell.render_requests.request(.footer);
                    }
                }
            }
            if (comptime @hasDecl(App, "writeDomainNotice")) {
                var notice_buf: [288]u8 = undefined;
                if (formatRestoreNotice(&notice_buf, pending.texts.len, failed_images, pending.unreadable_ids.len)) |body| {
                    app.writeDomainNotice(.{ .topic = "session", .tone = .information, .body = body }, true) catch |err| {
                        debug_trace.logf("session", "event=restore_notice_failed err={s}", .{@errorName(err)});
                    };
                } else |err| {
                    debug_trace.logf("session", "event=restore_notice_failed err={s}", .{@errorName(err)});
                }
            }
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            if (pending.ids.len > 0) {
                v2.recordInputsWithdrawn(pending.ids) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_batch_failed count={d} err={s}", .{ pending.ids.len, @errorName(err) });
                };
            }
            if (pending.unreadable_ids.len > 0) {
                v2.recordInputsWithdrawn(pending.unreadable_ids) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_unreadable_failed count={d} err={s}", .{ pending.unreadable_ids.len, @errorName(err) });
                };
            }
        }

        fn returnToBrowsedDraft(app: *App, agent: *AppAgent, comptime has_images_owner: bool) !void {
            const input = &app.input_runtime;
            const index = input.composer_history.activeIndex() orelse return;
            const shown = input.edit_state.input.items;
            const recalled = input.composer_history.entryText(index) orelse "";
            const dropped_edit_bytes: usize = if (std.mem.eql(u8, shown, recalled)) 0 else shown.len;
            const result = try input.composer_history.returnToDraft(app.alloc, .{
                .edit = &input.edit_state,
                .entities = &input.entities,
                .picker = &input.picker,
                .vertical_navigation = &input.vertical_navigation,
                .input_limit_rejection = &input.input_limit_rejection,
                .images = if (has_images_owner) &agent.pending_images else null,
            }, std.math.maxInt(usize));
            if (result == .unchanged) return;
            debug_trace.logf("session", "event=pending_input_restore_ended_history_browsing draft_bytes={d} dropped_recall_edit_bytes={d}", .{ input.edit_state.input.items.len, dropped_edit_bytes });
        }

        const MappedAcceptedImage = struct {
            old_id: usize,
            new_id: usize,
            used: bool = false,
        };

        fn stageAcceptedPromptRestore(
            alloc: Allocator,
            prompt_text: []const u8,
            prompt_images: []const session_adapter.Session.PendingAcceptedImage,
            prompt_verified: []const bool,
            base_offset: usize,
            attach_images: bool,
            next_image_id: *usize,
            failed_images: *usize,
            combined_text: *std.ArrayList(u8),
            staged_tokens: *std.ArrayList(entity_spans.ImageTokenSpan),
            staged_attachments: *std.ArrayList(types.ImageAttachment),
        ) !void {
            if (prompt_images.len == 0) {
                try combined_text.appendSlice(alloc, prompt_text);
                return;
            }
            var mapped: std.ArrayList(MappedAcceptedImage) = .empty;
            defer mapped.deinit(alloc);

            for (prompt_images, 0..) |img, img_idx| {
                const verified = img_idx < prompt_verified.len and prompt_verified[img_idx];
                if (!verified) {
                    failed_images.* += 1;
                    continue;
                }
                if (!attach_images) continue;
                const new_id = next_image_id.*;
                next_image_id.* = try std.math.add(usize, new_id, 1);
                try mapped.append(alloc, .{ .old_id = img.id, .new_id = new_id });
                const attachment = try cloneAcceptedImageAttachment(alloc, new_id, img);
                errdefer types.freeImageAttachment(alloc, attachment);
                try staged_attachments.append(alloc, attachment);
            }

            if (mapped.items.len == 0) {
                try combined_text.appendSlice(alloc, prompt_text);
                return;
            }

            var cursor: usize = 0;
            while (cursor < prompt_text.len) {
                if (image_attachments.matchImagePlaceholder(prompt_text, cursor)) |match| {
                    if (claimMappedImageId(mapped.items, match.id)) |new_id| {
                        var ph_buf: [32]u8 = undefined;
                        const ph = try image_attachments.formatImagePlaceholder(&ph_buf, new_id);
                        const rel_start = base_offset + combined_text.items.len;
                        try combined_text.appendSlice(alloc, ph);
                        try staged_tokens.append(alloc, .{
                            .id = new_id,
                            .span = .{ .raw_start = rel_start, .raw_end = rel_start + ph.len },
                        });
                        cursor += match.length;
                        continue;
                    }
                }
                try combined_text.append(alloc, prompt_text[cursor]);
                cursor += 1;
            }
            for (mapped.items) |*entry| {
                if (entry.used) continue;
                entry.used = true;
                if (combined_text.items.len > 0 and combined_text.items[combined_text.items.len - 1] != '\n') {
                    try combined_text.append(alloc, ' ');
                }
                var ph_buf: [32]u8 = undefined;
                const ph = try image_attachments.formatImagePlaceholder(&ph_buf, entry.new_id);
                const rel_start = base_offset + combined_text.items.len;
                try combined_text.appendSlice(alloc, ph);
                try staged_tokens.append(alloc, .{
                    .id = entry.new_id,
                    .span = .{ .raw_start = rel_start, .raw_end = rel_start + ph.len },
                });
            }
        }

        fn claimMappedImageId(mapped: []MappedAcceptedImage, old_id: usize) ?usize {
            for (mapped) |*entry| {
                if (!entry.used and entry.old_id == old_id) {
                    entry.used = true;
                    return entry.new_id;
                }
            }
            return null;
        }

        fn cloneAcceptedImageAttachment(
            alloc: Allocator,
            new_id: usize,
            img: session_adapter.Session.PendingAcceptedImage,
        ) !types.ImageAttachment {
            const path = try alloc.dupe(u8, img.path);
            errdefer alloc.free(path);
            const media_type = try alloc.dupe(u8, img.media_type);
            errdefer alloc.free(media_type);
            const snapshot_path = try alloc.dupe(u8, img.snapshot_path);
            errdefer alloc.free(snapshot_path);
            const snapshot_sha256 = try alloc.dupe(u8, img.snapshot_sha256);
            return .{
                .id = new_id,
                .path = path,
                .media_type = media_type,
                .snapshot_path = snapshot_path,
                .snapshot_sha256 = snapshot_sha256,
            };
        }

        fn formatRestoreNotice(
            buf: []u8,
            prompt_count: usize,
            failed_images: usize,
            unreadable_prompts: usize,
        ) ![]const u8 {
            var w = std.Io.Writer.fixed(buf);
            if (prompt_count > 0) {
                try session_adapter.writeUndeliveredPromptPrefix(&w, prompt_count);
                if (prompt_count == 1) {
                    try w.writeAll(". It is back in the composer.");
                } else {
                    try w.writeAll(". They are back in the composer.");
                }
            }
            if (unreadable_prompts > 0) {
                if (prompt_count > 0) try w.writeByte(' ');
                if (unreadable_prompts == 1) {
                    try w.writeAll("1 prompt could not be restored.");
                } else {
                    try w.print("{d} prompts could not be restored.", .{unreadable_prompts});
                }
            }
            if (failed_images > 0) {
                if (prompt_count > 0 or unreadable_prompts > 0) try w.writeByte(' ');
                if (failed_images == 1) {
                    try w.writeAll("1 image could not be restored.");
                } else {
                    try w.print("{d} images could not be restored.", .{failed_images});
                }
            }
            return w.buffered();
        }

        fn setSavedCallsRoot(app: *App, root: ?[]const u8) void {
            if (comptime !@hasField(App, "shell")) return;
            if (comptime !@hasField(@TypeOf(app.shell), "saved_calls_root")) return;
            app.shell.saved_calls_root = root;
        }

        pub fn noteInterruptedRequest(agent: *AppAgent, v2: *session_adapter.Session) void {
            agent.session_persistence.pending_request_resume = null;
            agent.session_persistence.pending_resume_yielded = false;
            const found = (v2.interruptedRequest() catch |err| {
                debug_trace.logf("recovery", "event=resume_check_failed err={s}", .{@errorName(err)});
                return;
            }) orelse return;
            const now_ms = io_mod.milliTimestamp();
            agent.session_persistence.pending_request_resume = .{ .record = found.record, .crashes = found.crashes };
            agent.session_persistence.pending_resume_yielded = found.yielded;
            debug_trace.logf("recovery", "event=resume_pending record={} yielded={} saved_ms={d} now_ms={d}", .{ found.record != null, found.yielded, found.saved_ms, now_ms });
        }

        pub fn startPendingResume(app: *App, agent: *AppAgent) void {
            if (comptime !@hasDecl(App, "queueContinuedTurn")) return;
            const resumed = agent.session_persistence.pending_request_resume orelse return;
            agent.session_persistence.pending_request_resume = null;
            const yielded = agent.session_persistence.pending_resume_yielded;
            agent.session_persistence.pending_resume_yielded = false;
            debug_trace.logf("recovery", "event=resume_start yielded={}", .{yielded});
            const stop: continuation.Stop = if (yielded) .yielded else .interrupted;
            continueStoppedTurn(app, agent, resumed, stop) catch |err| {
                debug_trace.logf("recovery", "event=resume_dropped reason=continue_failed stop={s} err={s}", .{ @tagName(stop), @errorName(err) });
                noteResumeDropped(app, err);
            };
        }

        fn noteResumeDropped(app: *App, err: anyerror) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var buffer: [256]u8 = undefined;
            const body = std.mem.print(&buffer, "fx could not send the interrupted request again ({s}). The turn's work is saved; send a message to go on from it.", .{@errorName(err)}) catch "fx could not send the interrupted request again. The turn's work is saved; send a message to go on from it.";
            app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |write_err|
                debug_trace.logf("recovery", "event=resume_drop_notice_failed err={s}", .{@errorName(write_err)});
        }

        pub fn continueStoppedTurn(app: *App, agent: *AppAgent, resumed: types.RecoveryResume, stop: continuation.Stop) !void {
            if (comptime !@hasDecl(App, "queueContinuedTurn")) return error.ContinuedTurnUnsupported;
            if (agent.session_persistence.v2 == null and agent.session_persistence.js_host_session == null) {
                return error.SessionPersistenceUnavailable;
            }
            const taken = agent.session.takeNewestTurn() orelse return error.StoppedTurnMissing;
            var taken_owned_elsewhere = false;
            errdefer if (!taken_owned_elsewhere) agent.session.returnNewestTurn(taken);
            const entry = switch (taken.turn) {
                .interrupted => |value| value,
                else => return error.StoppedTurnMissing,
            };
            var checkpoint = try session_codec.stoppedTurnCheckpoint(
                app.alloc,
                entry,
                provider_runtime.providerOf(app, agent),
                provider_runtime.modelOf(app, agent),
                stop,
            );
            defer checkpoint.deinit(app.alloc);
            const v2 = agent.session_persistence.v2;
            if (v2) |v2_session| v2_session.setContinuesYielded(&entry.execution, resumed.crashes);
            app.queueContinuedTurn(agent, &checkpoint, resumed, stop) catch |err| {
                if (v2) |v2_session| v2_session.setContinuesYielded(null, 0);
                return err;
            };
            taken_owned_elsewhere = true;
            debug_trace.logf("recovery", "event=turn_continued stop={s} tool_steps={d}", .{ @tagName(stop), entry.execution.tool_steps.len });
            types.freeHistoryTurn(app.alloc, taken.turn);
        }

        pub fn saveRecoveryRecord(agent: *AppAgent, record: types.RecoveryRecordWrite) !bool {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return false;
            return v2.saveRecovery(record);
        }

        pub fn saveBridgeCall(agent: *AppAgent, record: types.BridgeCallRecord) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            try v2.saveBridgeCall(record);
        }

        pub fn markTurnYielded(agent: *AppAgent) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return error.NoSession;
            if (!try v2.markYielded()) return error.NoOpenTurn;
        }

        pub fn saveModelRecovery(agent: *AppAgent, status: types.RouteRecoveryStatus) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            try v2.saveModelRecovery(status);
        }

        fn updateStaleShellHandles(app: *App, agent: *AppAgent, history: []const session_runtime.HistoryTurn) void {
            if (comptime !agents.hasAgentField(App, "managed_executions")) return;
            agent.session.has_stale_shell_handles = session_runtime.detectStaleShellHandles(
                app.alloc,
                history,
                &agent.managed_executions,
            ) catch |err| blk: {
                debug_trace.logf(
                    "session",
                    "event=stale_shell_handle_scan outcome=skipped err={s}",
                    .{@errorName(err)},
                );
                break :blk false;
            };
        }

        pub fn attachChildV2Session(app: *App, agent: *AppAgent, v2: *session_adapter.Session) !void {
            var v2_owned = true;
            errdefer if (v2_owned) v2.close();
            var resumed = try v2.durableState(app.alloc, app.workspace_root);
            defer resumed.deinit(app.alloc);
            agent.session_persistence.v2 = v2;
            agent.session_persistence.workspace_capture = app.main_agent.session_persistence.workspace_capture;
            v2_owned = false;
            errdefer {
                clearAcceptedInputHooks(agent);
                agent.session_persistence.v2 = null;
                v2.close();
            }
            try restoreChildState(app, agent, resumed.state);
            if (resumed.title) |title| if (cachedSessionTitle(agent) == null) try setCachedSessionTitle(app, agent, title);
            if (comptime @hasDecl(@TypeOf(agent.session), "configureWebFetchArtifactBlobs")) {
                if (v2.childCapability()) |capability| {
                    agent.session.configureWebFetchArtifactBlobs(app.alloc, capability, v2.id());
                } else |err| {
                    debug_trace.logf("session", "event=child_web_fetch_store_unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                    agent.session.clearWebFetchArtifacts();
                }
            }
            enableSubagentHostV2(app, agent, v2);
            syncAcceptedInputHooks(agent);
        }

        fn restoreChildState(app: *App, agent: *AppAgent, state: session_codec.DurableSessionState) !void {
            if (comptime agents.hasAgentField(App, "next_image_id")) {
                agent.next_image_id = try nextImageIdForResume(app.alloc, state.history);
            }
            try agent.session.restoreWithPermissionState(
                app.alloc,
                state.conversation_language,
                state.history,
                state.permission_state,
            );
            updateStaleShellHandles(app, agent, state.history);
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                state.preferences,
            );
            agent.effort = state.preferences.effort;
            if (comptime @hasField(App, "fast_mode")) {
                app.fast_mode = state.preferences.fast_mode;
                agent.worker.syncQueuedPromptFastMode(state.preferences.fast_mode);
            }
            agents.storeTotal(&agent.total_input_tokens, state.total_input_tokens);
            agents.storeTotal(&agent.total_output_tokens, state.total_output_tokens);
            agents.storeTotal(&agent.total_web_search_requests, 0);
        }

        fn restoreResumedAgentState(app: *App, agent: *AppAgent, state: session_codec.DurableSessionState) !void {
            if (comptime agents.hasAgentField(App, "next_image_id")) {
                agent.next_image_id = try nextImageIdForResume(app.alloc, state.history);
            }
            try agent.session.restoreWithPermissionState(
                app.alloc,
                state.conversation_language,
                state.history,
                state.permission_state,
            );
            updateStaleShellHandles(app, agent, state.history);
            try replacePreferences(
                app.alloc,
                &agent.session_persistence.session_preferences,
                state.preferences,
            );
            try restoreRuntimePreferences(app, agent, state.preferences);

            agents.storeTotal(&agent.total_input_tokens, state.total_input_tokens);
            agents.storeTotal(&agent.total_output_tokens, state.total_output_tokens);
            agents.storeTotal(&agent.total_web_search_requests, 0);
        }

        fn hydrateResumedSession(
            app: *App,
            agent: *AppAgent,
            loaded_state: session_codec.DurableSessionState,
            display: *const session_display_metadata.DisplayMetadata,
            notice: ResumeNotice,
        ) !void {
            const state = loaded_state;
            const previous_provider = provider_runtime.providerOf(app, agent);
            try restoreResumedAgentState(app, agent, state);

            var historical_labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer historical_labels.deinit(app.alloc);

            if (comptime @hasDecl(App, "beginResumeProjection")) {
                const projection_started_ns = io_mod.nanoTimestamp();
                var projection = try app.beginResumeProjection(agent);
                defer projection.deinit();
                var sink = DetachedHistorySink(@TypeOf(projection)){
                    .app = app,
                    .projection = &projection,
                    .labels = &historical_labels,
                    .agent = agent,
                };
                const holds_previous = try replayWithResumeNotice(app, agent, &sink, display, notice, state.history, &historical_labels);
                const projection_finished_ns = io_mod.nanoTimestamp();
                try projection.finalize();
                const finalization_finished_ns = io_mod.nanoTimestamp();
                try app.installResumeProjection(agent, &projection, holds_previous);
                setResumedArchiveBoundary(app, agent, holds_previous);
                const install_finished_ns = io_mod.nanoTimestamp();
                debug_trace.logf(
                    "session",
                    "event=resume_projection turns={d} project_us={d} finalize_us={d} install_us={d}",
                    .{
                        state.history.len,
                        @divTrunc(projection_finished_ns - projection_started_ns, std.time.ns_per_us),
                        @divTrunc(finalization_finished_ns - projection_finished_ns, std.time.ns_per_us),
                        @divTrunc(install_finished_ns - finalization_finished_ns, std.time.ns_per_us),
                    },
                );
            } else {
                var sink = LiveHistorySink(App){ .app = app, .agent = agent };
                _ = try replayWithResumeNotice(app, agent, &sink, display, notice, state.history, &historical_labels);
            }
            if (comptime @hasDecl(App, "restoreSessionCredential")) {
                try app.restoreSessionCredential(previous_provider);
            }
        }

        fn pickerSource(app: *App, agent: *AppAgent) ?SessionPickerLoad.Source {
            if (agent.session_persistence.v2_store) |store| {
                return .{ .store = store, .workspace_root = app.workspace_root };
            }
            return null;
        }

        fn pickerActiveId(agent: *AppAgent) ?[]const u8 {
            return if (agent.session_persistence.v2) |v2| v2.id() else null;
        }

        pub fn openSessionPicker(app: *App, agent: *AppAgent) !void {
            return openSessionPickerWithScope(app, agent, .current_workspace);
        }

        pub fn openAllSessionPicker(app: *App, agent: *AppAgent) !void {
            return openSessionPickerWithScope(app, agent, .all_workspaces);
        }

        fn openSessionPickerWithScope(app: *App, agent: *AppAgent, scope: SessionPickerScope) !void {
            if (agent.stream.active) {
                try app.writeDomainNotice(.{
                    .topic = "session",
                    .tone = .neutral,
                    .body = "resume is unavailable until the response finishes",
                }, true);
                return;
            }
            try listSessionPicker(app, agent, scope);
        }

        pub fn searchSessionPicker(app: *App, agent: *AppAgent) !void {
            const picker = &agent.session_persistence.session_picker;
            if (!picker.active) return;
            if (picker.load_state != .ready) {
                picker.setQuery(app.input_runtime.edit_state.input.items);
                return;
            }
            listSessionPicker(app, agent, picker.scope) catch |err| {
                picker.load_state = .failed;
                return err;
            };
        }

        fn listSessionPicker(app: *App, agent: *AppAgent, scope: SessionPickerScope) !void {
            var picker = &agent.session_persistence.session_picker;
            const previous_generation = picker.generation;
            picker.deinit(app.alloc);
            picker.active = true;
            picker.load_state = .loading;
            picker.scope = scope;
            picker.setQuery(app.input_runtime.edit_state.input.items);
            const source = pickerSource(app, agent) orelse {
                picker.load_state = .failed;
                try writeSessionPickerError(app, error.SessionStoreUnavailable);
                app.shell.render_requests.request(.footer);
                return;
            };
            const active_id = pickerActiveId(agent);
            const limit = if (comptime @hasField(App, "shell"))
                resumePageLimitForRows(app.shell.layout.rows)
            else
                session_store.default_resume_page_limit;
            const loader = &agent.session_persistence.session_picker_load;
            const matching = loader.matchingInitialGeneration(active_id);
            if (matching != previous_generation) loader.cancelGeneration(previous_generation);
            const cache = &agent.session_persistence.session_picker_cache;
            var cache_visible = false;
            if (cache.matches(active_id)) {
                try applySessionPickerCatalogPage(
                    picker,
                    app.alloc,
                    cache,
                    source.workspace_root,
                    null,
                    limit,
                    false,
                );
                cache_visible = true;
                if (cache.isFresh()) {
                    picker.generation = agent.session_persistence.session_picker_load.allocateGeneration();
                    return;
                }
            }

            if (matching) |generation| {
                picker.generation = generation;
                return;
            }
            const request = SessionPickerLoad.PageRequest.init(
                loader.allocateGeneration(),
                active_id,
            ) catch |err| {
                if (!cache_visible) picker.load_state = .failed;
                try writeSessionPickerError(app, err);
                return;
            };
            picker.generation = request.generation;
            loader.schedule(source, request) catch |err| {
                if (!cache_visible) picker.load_state = .failed;
                try writeSessionPickerError(app, err);
                return;
            };
        }

        pub fn toggleSessionPickerScope(app: *App, agent: *AppAgent) !bool {
            const picker = &agent.session_persistence.session_picker;
            if (!picker.active) return false;
            const next: SessionPickerScope = switch (picker.scope) {
                .current_workspace => .all_workspaces,
                .all_workspaces => .current_workspace,
            };
            try openSessionPickerWithScope(app, agent, next);
            return true;
        }

        pub fn pollSessionPicker(app: *App, agent: *AppAgent) !void {
            try pollSessionPickerOpen(app, agent);
            const loader = &agent.session_persistence.session_picker_load;
            if (loader.takeFirstPart()) |running| showFirstListingPart(app, agent, running);
            const task = loader.takeCompleted() orelse return;
            var task_owned = true;
            defer if (task_owned) task.deinit();

            const active_id = pickerActiveId(agent);
            const valid = pickerSource(app, agent) != null and
                !task.abandoned and optionalStringEql(task.request.active_id, active_id);
            var cache_installed = false;
            if (valid and task.failure == null) {
                if (task.catalog) |*catalog| {
                    const cache = &agent.session_persistence.session_picker_cache;
                    cache.install(catalog, task.request.active_id) catch |err| {
                        task.failure = err;
                    };
                    cache_installed = task.failure == null;
                }
            }

            const picker = &agent.session_persistence.session_picker;
            const current = valid and picker.active and picker.generation == task.request.generation;
            if (!current) {
                debug_trace.logf(
                    "core",
                    "session picker completion {s} generation={d}",
                    .{
                        if (cache_installed) "cached" else "dropped",
                        task.request.generation,
                    },
                );
            } else if (task.failure) |err| {
                if (picker.load_state != .ready) picker.load_state = .failed;
                try writeSessionPickerError(app, err);
            } else {
                const cache = &agent.session_persistence.session_picker_cache;
                const limit = if (comptime @hasField(App, "shell"))
                    resumePageLimitForRows(app.shell.layout.rows)
                else
                    session_store.default_resume_page_limit;
                applySessionPickerCatalogPage(
                    picker,
                    app.alloc,
                    cache,
                    pickerSource(app, agent).?.workspace_root,
                    null,
                    limit,
                    false,
                ) catch |err| {
                    picker.load_state = .failed;
                    try writeSessionPickerError(app, err);
                };
            }

            task.deinit();
            task_owned = false;

            const source = pickerSource(app, agent) orelse return;
            const pending_generation = loader.pendingGeneration();
            _ = loader.startPending(source) catch |err| {
                if (pending_generation) |generation| {
                    if (picker.active and picker.generation == generation) {
                        if (picker.loading_more) {
                            picker.loading_more = false;
                        } else {
                            picker.load_state = .failed;
                        }
                        try writeSessionPickerError(app, err);
                    }
                }
                return;
            };
            if (comptime @hasField(App, "shell")) {
                if (picker.active) app.shell.render_requests.request(.footer);
            }
        }

        fn showFirstListingPart(app: *App, agent: *AppAgent, task: *SessionPickerLoad.Task) void {
            const alloc = std.heap.c_allocator;
            var part = task.first_part orelse return;
            task.first_part = null;
            defer part.deinit(alloc);
            const picker = &agent.session_persistence.session_picker;
            const source = pickerSource(app, agent) orelse return;
            const current = !task.abandoned and picker.active and
                picker.generation == task.request.generation and
                optionalStringEql(task.request.active_id, pickerActiveId(agent));
            if (!current or picker.load_state == .ready) return;
            const cache = &agent.session_persistence.session_picker_cache;
            cache.installFirstPart(&part, task.request.active_id) catch |err| {
                debug_trace.logf("core", "session picker first part not shown err={s}", .{@errorName(err)});
                return;
            };
            const limit = if (comptime @hasField(App, "shell"))
                resumePageLimitForRows(app.shell.layout.rows)
            else
                session_store.default_resume_page_limit;
            applySessionPickerCatalogPage(picker, app.alloc, cache, source.workspace_root, null, limit, false) catch |err| {
                debug_trace.logf("core", "session picker first part not shown err={s}", .{@errorName(err)});
                return;
            };
            requestPickerFrame(app);
        }

        fn writeSessionPickerError(app: *App, err: anyerror) !void {
            const notice = try app.alloc.print(
                "unable to list saved sessions: {s}",
                .{@errorName(err)},
            );
            defer app.alloc.free(notice);
            try app.writeDomainNotice(.{
                .topic = "session",
                .tone = .@"error",
                .body = notice,
            }, true);
        }

        pub fn loadMoreSessionPicker(app: *App, agent: *AppAgent) !bool {
            const picker = &agent.session_persistence.session_picker;
            if (!picker.isLoadMoreSelected()) return false;
            if (picker.loading_more) return true;
            try scheduleMoreSessions(app, agent);
            return true;
        }

        fn scheduleMoreSessions(app: *App, agent: *AppAgent) !void {
            const picker = &agent.session_persistence.session_picker;
            const picker_continuation = picker.continuation orelse
                return error.SessionStoreUnavailable;
            const source = pickerSource(app, agent) orelse return error.SessionStoreUnavailable;
            const active_id = pickerActiveId(agent);
            const cache = &agent.session_persistence.session_picker_cache;
            if (!cache.matches(active_id)) return error.SessionStoreUnavailable;
            const limit = if (comptime @hasField(App, "shell"))
                resumePageLimitForRows(app.shell.layout.rows)
            else
                session_store.default_resume_page_limit;

            picker.loading_more = true;
            applySessionPickerCatalogPage(
                picker,
                app.alloc,
                cache,
                source.workspace_root,
                picker_continuation.view(),
                limit,
                true,
            ) catch |err| {
                picker.loading_more = false;
                return err;
            };
            try input_completion_runtime.CompletionRuntime(App).syncSessionPickerWindowStart(app, agent);
            if (comptime @hasField(App, "shell")) {
                app.shell.render_requests.request(.footer);
            }
        }

        fn maybePrefetchMoreSessions(app: *App, agent: *AppAgent) void {
            const picker = &agent.session_persistence.session_picker;
            if (!picker.active or picker.load_state != .ready) return;
            if (!picker.has_more or picker.loading_more) return;
            if (picker.summaries.items.len == 0) return;
            if (picker.selected + 1 < picker.filteredItemCount()) return;
            scheduleMoreSessions(app, agent) catch |err| {
                debug_trace.logf(
                    "core",
                    "session picker prefetch failed err={s}",
                    .{@errorName(err)},
                );
            };
        }

        pub fn cancelSessionPicker(app: *App, agent: *AppAgent) void {
            const picker = &agent.session_persistence.session_picker;
            const loader = &agent.session_persistence.session_picker_load;
            if (loader.task) |task| loader.cancelGeneration(task.request.generation);
            if (loader.pending) |pending| loader.cancelGeneration(pending.generation);
            agent.session_persistence.session_picker_open.cancel("picker_closed");
            picker.deinit(app.alloc);
        }

        pub fn cancelSessionPickerToComposer(app: *App, agent: *AppAgent) void {
            cancelSessionPicker(app, agent);
            if (comptime !agents.hasAgentField(App, "session")) return;
            if (agent.session_persistence.v2 != null) return;
            if (agent.session_persistence.conversation != 0) return;
            beginInstanceSession(app, agent) catch |err| {
                debug_trace.logf(
                    "session",
                    "fresh session after picker cancel unavailable err={s}",
                    .{@errorName(err)},
                );
                return;
            };
            enableSessionStores(app, agent);
        }

        fn invalidateSessionPickerCaches(agent: *AppAgent) void {
            const loader = &agent.session_persistence.session_picker_load;
            if (loader.task) |task| loader.cancelGeneration(task.request.generation);
            if (loader.pending) |pending| loader.cancelGeneration(pending.generation);
            agent.session_persistence.session_picker_cache.deinit();
        }

        pub fn moveSessionPicker(app: *App, agent: *AppAgent, delta: i32, visible_items: u16) bool {
            const moved = agent.session_persistence.session_picker.moveVisibleItems(delta, visible_items);
            maybePrefetchMoreSessions(app, agent);
            return moved;
        }

        pub fn recordToolTerminal(
            app: *App,
            agent: *AppAgent,
            event: types.ToolLifecycleEvent,
            captured_command_call: bool,
        ) void {
            const terminal = switch (event) {
                .terminal => |value| value,
                .provisional, .authoritative_started, .progress, .turn_finished => return,
            };
            if (!captured_command_call) {
                discardPendingCancelledCommand(app, agent, terminal.id, "non_command_terminal");
                return;
            }
            if (terminal.outcome.kind != .cancelled) {
                discardPendingCancelledCommand(app, agent, terminal.id, "ordinary_command_terminal");
                return;
            }
            const pending = ensurePendingCancelledCommand(app, agent, terminal.id) orelse return;
            if (pending.command_artifact_handle) |handle| {
                app.alloc.free(handle);
                pending.command_artifact_handle = null;
            }
            if (terminal.command_artifact_handle) |handle| {
                pending.command_artifact_handle = app.alloc.dupe(u8, handle) catch |err| {
                    debug_trace.logf(
                        "session",
                        "cancelled command artifact capture unavailable call_id={s} err={s}",
                        .{ terminal.id.call_id, @errorName(err) },
                    );
                    return;
                };
            }
        }

        pub fn appendHistoryTurn(app: *App, agent: *AppAgent, turn: types.HistoryTurn) !void {
            _ = try appendHistoryTurnWithPendingPresentation(app, agent, turn, .strict, null, 0, false);
        }

        fn acknowledgeFinishCommitted(
            agent: *AppAgent,
            committed: ?types.HistoryTurn,
            ownership: ?types.SnapshotFileOwnership,
        ) void {
            if (comptime agents.hasAgentField(App, "worker") and
                @hasDecl(@TypeOf(agent.worker), "acknowledgeFinishCommitted"))
            {
                if (comptime @hasDecl(@TypeOf(agent.worker), "acknowledgeFinishCommittedTurn")) {
                    if (committed) |turn| {
                        agent.worker.acknowledgeFinishCommittedTurn(std.heap.c_allocator, turn, ownership, agent.session.max_history_turns);
                        return;
                    }
                }
                agent.worker.acknowledgeFinishCommitted();
            }
        }

        pub fn appendFinishedPrompt(
            app: *App,
            agent: *AppAgent,
            finished: types.FinishedPrompt,
        ) !void {
            _ = try appendFinishedPromptWithNoticeMode(app, agent, finished, false);
        }

        pub fn appendFinishedPromptDeferringNotice(
            app: *App,
            agent: *AppAgent,
            finished: types.FinishedPrompt,
        ) !?anyerror {
            return appendFinishedPromptWithNoticeMode(app, agent, finished, true);
        }

        fn appendFinishedPromptWithNoticeMode(
            app: *App,
            agent: *AppAgent,
            finished: types.FinishedPrompt,
            defer_save_notice: bool,
        ) !?anyerror {
            var committed: ?types.HistoryTurn = null;
            defer acknowledgeFinishCommitted(agent, committed, finished.snapshot_file_ownership);
            var turn = finished.turn;
            if (finished.summary) |summary| {
                types.setHistoryTurnSummary(&turn, summary);
            }
            const save_failure = try appendHistoryTurnWithPendingPresentation(
                app,
                agent,
                turn,
                .finished_prompt,
                finished.snapshot_file_ownership,
                finished.capture_turn,
                defer_save_notice,
            );
            committed = turn;
            if (comptime agents.hasAgentField(App, "child_run")) {
                @import("app_agents_runtime.zig").Runtime(App).commitChildTurn(app, agent, finished);
            }
            return save_failure;
        }

        pub fn writeSaveFailureNotice(app: *App, failure: anyerror) !void {
            const entry_id_before = nextTranscriptEntryId(app);
            defer rememberWrittenSaveFailure(app, entry_id_before, failure);
            if (comptime @hasDecl(App, "writeDomainNotice")) {
                var plain_buf: [96]u8 = undefined;
                const body = try app.alloc.print(
                    "Couldn't save this turn: {s}. It may be missing when you reopen this session.",
                    .{types.plainErrorText(@errorName(failure), &plain_buf)},
                );
                defer app.alloc.free(body);
                app.writeDomainNotice(.{ .topic = "session", .tone = .@"error", .body = body }, true) catch |err| {
                    debug_trace.logf(
                        "session",
                        "save failure notice dropped kind=semantic_notice size=1 reason=write_failed err={s} save_err={s}",
                        .{ @errorName(err), @errorName(failure) },
                    );
                };
            }
        }

        pub fn writeFinishedSaveFailureNotice(app: *App, failure: anyerror) !void {
            if (comptime agents.hasAgentField(App, "session_persistence") and
                @hasField(@TypeOf(agents.screenAgentOf(app).session_persistence), "switch_deferred_save_failure"))
            {
                const persistence = &agents.screenAgentOf(app).session_persistence;
                if (persistence.pending_live_session_policy != null) {
                    if (persistence.switch_deferred_save_failure) |previous| {
                        debug_trace.logf(
                            "session",
                            "save failure notice dropped kind=semantic_notice size=1 reason=superseded_switch save_err={s}",
                            .{@errorName(previous)},
                        );
                    }
                    persistence.switch_deferred_save_failure = failure;
                    debug_trace.logf("session", "save failure notice deferred reason=pending_session_switch save_err={s}", .{@errorName(failure)});
                    return;
                }
            }
            try writeSaveFailureNotice(app, failure);
        }

        fn nextTranscriptEntryId(app: *App) ?u32 {
            if (comptime !@hasField(App, "shell") or !@hasField(@TypeOf(app.shell), "notebook")) return null;
            return app.shell.notebook.next_entry_id;
        }

        fn rememberWrittenSaveFailure(app: *App, entry_id_before: ?u32, failure: anyerror) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agents.screenAgentOf(app).session_persistence), "written_save_failure"))
            {
                return;
            }
            const entry_id = entry_id_before orelse return;
            if (nextTranscriptEntryId(app) == entry_id) return;
            agents.screenAgentOf(app).session_persistence.written_save_failure = .{ .entry_id = entry_id, .failure = failure };
        }

        pub fn notePaintedSaveFailure(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "shell") or !@hasDecl(@TypeOf(app.shell), "committedRowProvenance")) return;
            forgetPaintedSaveFailure(agent, app.shell.committedRowProvenance());
        }

        fn forgetPaintedSaveFailure(agent: *AppAgent, painted_rows: anytype) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "written_save_failure"))
            {
                return;
            }
            const written = agent.session_persistence.written_save_failure orelse return;
            if (savedNoticePainted(painted_rows, written.entry_id)) agent.session_persistence.written_save_failure = null;
        }

        fn unpaintedSaveFailure(agent: *AppAgent) ?anyerror {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "written_save_failure"))
            {
                return null;
            }
            const written = agent.session_persistence.written_save_failure orelse return null;
            return written.failure;
        }

        pub fn takeUnpaintedSaveFailure(app: *App) ?anyerror {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agents.screenAgentOf(app).session_persistence), "written_save_failure"))
            {
                return null;
            }
            const agent = agents.screenAgentOf(app);
            const failure = unpaintedSaveFailure(agent) orelse return null;
            agent.session_persistence.written_save_failure = null;
            return failure;
        }

        fn carryUnpaintedSaveFailure(agent: *AppAgent, unpainted: ?anyerror) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or
                !@hasField(@TypeOf(agent.session_persistence), "written_save_failure"))
            {
                return;
            }
            agent.session_persistence.written_save_failure = null;
            const failure = unpainted orelse return;
            if (agent.session_persistence.switch_deferred_save_failure != null) {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason=superseded_switch save_err={s}",
                    .{@errorName(failure)},
                );
                return;
            }
            agent.session_persistence.switch_deferred_save_failure = failure;
            debug_trace.logf("session", "save failure notice carried reason=unpainted_at_switch save_err={s}", .{@errorName(failure)});
        }

        pub fn writeDroppedSaveFailureNotice(app: *App, failure: anyerror, reason: []const u8) void {
            writeSaveFailureNotice(app, failure) catch |err| {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason={s} err={s} save_err={s}",
                    .{ reason, @errorName(err), @errorName(failure) },
                );
            };
        }

        const AppendHistoryMode = enum {
            strict,
            finished_prompt,
        };

        fn appendHistoryTurnWithPendingPresentation(
            app: *App,
            agent: *AppAgent,
            turn: types.HistoryTurn,
            mode: AppendHistoryMode,
            snapshot_file_ownership: ?types.SnapshotFileOwnership,
            capture_turn: u64,
            defer_save_notice: bool,
        ) !?anyerror {
            if (comptime !agents.hasAgentField(App, "session_persistence")) {
                return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, capture_turn, defer_save_notice);
            }
            const interrupted = switch (turn) {
                .interrupted => |entry| entry,
                else => return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, capture_turn, defer_save_notice),
            };
            var pending = agent.session_persistence.pending_cancelled_command orelse {
                return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, capture_turn, defer_save_notice);
            };
            agent.session_persistence.pending_cancelled_command = null;
            const call = interrupted.tool_call orelse {
                pending.discard(app.alloc);
                return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, capture_turn, defer_save_notice);
            };
            const is_command = try captured_command.isToolCall(
                app.alloc,
                call.name,
                call.arguments_json,
            );
            if (!is_command or
                !std.mem.eql(u8, call.id, pending.lifecycle_id.call_id))
            {
                pending.discard(app.alloc);
                return appendHistoryTurnWithOutcome(app, agent, turn, mode, snapshot_file_ownership, capture_turn, defer_save_notice);
            }
            defer pending.discard(app.alloc);

            if (interrupted.cancelled_command) |authoritative| {
                var enriched_presentation = authoritative;
                if (enriched_presentation.command_artifact_handle == null) {
                    enriched_presentation.command_artifact_handle =
                        pending.command_artifact_handle;
                }
                var enriched_interrupted = interrupted;
                enriched_interrupted.cancelled_command = enriched_presentation;
                return appendHistoryTurnWithOutcome(
                    app,
                    agent,
                    .{ .interrupted = enriched_interrupted },
                    mode,
                    snapshot_file_ownership,
                    capture_turn,
                    defer_save_notice,
                );
            }

            var enriched_interrupted = interrupted;
            enriched_interrupted.cancelled_command = .{
                .command_artifact_handle = pending.command_artifact_handle,
            };
            const enriched: types.HistoryTurn = .{ .interrupted = enriched_interrupted };
            return appendHistoryTurnWithOutcome(app, agent, enriched, mode, snapshot_file_ownership, capture_turn, defer_save_notice);
        }

        fn ensurePendingCancelledCommand(
            app: *App,
            agent: *AppAgent,
            id: types.ToolLifecycleId,
        ) ?*PendingCancelledCommand {
            if (agent.session_persistence.pending_cancelled_command) |*pending| {
                if (pending.matches(id)) return pending;
                discardAnyPendingCancelledCommand(app, agent, "lifecycle_replaced");
            }

            const call_id = app.alloc.dupe(u8, id.call_id) catch |err| {
                debug_trace.logf(
                    "session",
                    "cancelled command metadata identity unavailable call_id={s} err={s}",
                    .{ id.call_id, @errorName(err) },
                );
                return null;
            };
            agent.session_persistence.pending_cancelled_command = .{
                .lifecycle_id = .{
                    .turn_id = id.turn_id,
                    .call_id = call_id,
                },
            };
            return &agent.session_persistence.pending_cancelled_command.?;
        }

        fn discardPendingCancelledCommand(
            app: *App,
            agent: *AppAgent,
            id: types.ToolLifecycleId,
            reason: []const u8,
        ) void {
            const pending = if (agent.session_persistence.pending_cancelled_command) |*value|
                value
            else
                return;
            if (!pending.matches(id)) return;
            discardAnyPendingCancelledCommand(app, agent, reason);
        }

        fn discardAnyPendingCancelledCommand(app: *App, agent: *AppAgent, reason: []const u8) void {
            const pending = if (agent.session_persistence.pending_cancelled_command) |*value|
                value
            else
                return;
            debug_trace.logf(
                "session",
                "cancelled command metadata discarded call_id={s} reason={s}",
                .{ pending.lifecycle_id.call_id, reason },
            );
            pending.discard(app.alloc);
            agent.session_persistence.pending_cancelled_command = null;
        }

        fn appendHistoryTurnWithOutcome(
            app: *App,
            agent: *AppAgent,
            turn: types.HistoryTurn,
            mode: AppendHistoryMode,
            snapshot_file_ownership: ?types.SnapshotFileOwnership,
            capture_turn: u64,
            defer_save_notice: bool,
        ) !?anyerror {
            var prepared = try (if (comptime @hasDecl(@TypeOf(agent.session), "prepareHistoryEntry"))
                agent.session.prepareHistoryEntry(app.alloc, turn)
            else
                types.dupeHistoryTurn(app.alloc, turn));
            var prepared_owned = true;
            defer if (prepared_owned) types.freeHistoryTurn(app.alloc, prepared);
            if (comptime !agents.hasAgentField(App, "session_persistence")) {
                if (comptime @hasDecl(@TypeOf(agent.session), "commitPreparedHistoryEntry")) {
                    agent.session.commitPreparedHistoryEntry(app.alloc, prepared);
                    prepared_owned = false;
                } else {
                    try agent.session.appendHistoryEntry(app.alloc, prepared);
                }
                if (snapshot_file_ownership) |ownership| ownership.transfer();
                ensureCachedSessionTitle(app, agent) catch {};
                commitJsHostSnapshot(app, agent, "history_turn", .clear);
                return null;
            }
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            if (agent.session_persistence.v2) |v2| {
                defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
                const save_failure = try commitV2HistoryTurn(app, agent, v2, &prepared, mode, capture_turn, defer_save_notice);
                if (comptime @hasDecl(@TypeOf(agent.session), "commitPreparedHistoryEntry")) {
                    agent.session.commitPreparedHistoryEntry(app.alloc, prepared);
                    prepared_owned = false;
                } else {
                    try agent.session.appendHistoryEntry(app.alloc, prepared);
                }
                if (snapshot_file_ownership) |ownership| ownership.transfer();
                ensureCachedSessionTitle(app, agent) catch {};
                return save_failure;
            }
            agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            if (comptime @hasDecl(@TypeOf(agent.session), "commitPreparedHistoryEntry")) {
                agent.session.commitPreparedHistoryEntry(app.alloc, prepared);
                prepared_owned = false;
            } else {
                try agent.session.appendHistoryEntry(app.alloc, prepared);
            }
            if (snapshot_file_ownership) |ownership| ownership.transfer();
            ensureCachedSessionTitle(app, agent) catch {};
            commitJsHostSnapshot(app, agent, "history_turn", .clear);
            return null;
        }

        fn commitV2HistoryTurn(
            app: *App,
            agent: *AppAgent,
            v2: *session_adapter.Session,
            prepared: *types.HistoryTurn,
            mode: AppendHistoryMode,
            capture_turn: u64,
            defer_save_notice: bool,
        ) !?anyerror {
            const failure: anyerror = saved: {
                v2.prepareTurn(prepared) catch |err| break :saved err;
                const captures = &agent.session_persistence.turn_capture;
                const capture_token: ?session_adapter.Session.CaptureTurn = if (capture_turn != 0) @fromBackingInt(capture_turn) else null;
                if (comptime turn_capture.supported) {
                    if (agent.session_persistence.workspace_capture) debug_trace.logf("workspace", "event=workspace_capture_commit session={s} held={} thread={d}", .{ v2.id(), capture_token != null, std.Thread.getCurrentId() });
                }
                const committed = if (capture_token) |token|
                    v2.commitTurnWithCaptures(prepared.*, agent.session.languageSnapshot(), token)
                else
                    v2.commitTurn(prepared.*, agent.session.languageSnapshot());
                committed catch |err| break :saved err;
                captures.committed(capture_token);
                return null;
            };
            if (failure == error.TurnEndHeld) return null;
            switch (mode) {
                .strict => return failure,
                .finished_prompt => {
                    recordShutdownFailure(agent, failure);
                    if (!defer_save_notice) {
                        try writeSaveFailureNotice(app, failure);
                    }
                    return @as(?anyerror, failure);
                },
            }
        }

        pub fn appendTurnPiece(agent: *AppAgent, progress: agent_runtime.TurnProgress) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            try v2.appendProgressWithRecord(progress.user, progress.execution, progress.saved_execution, .{ .calls = progress.running_calls, .assistant = progress.running_assistant }, progress.recovery_record);
        }

        pub fn recordUsage(agent: *AppAgent, usage: types.Usage) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            try v2.recordUsage(usage);
        }

        fn workspaceCaptureContext(app: *App, agent: *AppAgent) ?turn_capture.Context {
            if (comptime !@hasField(App, "workspace_root")) return null;
            const persistence = &agent.session_persistence;
            if (!persistence.workspace_capture) return null;
            const v2 = persistence.v2 orelse return null;
            return .{ .session = v2, .home = v2.store.home, .path = app.workspace_root, .alloc = std.heap.c_allocator, .cancel = captureCancelFlag(agent) };
        }

        fn captureCancelFlag(agent: *AppAgent) ?*const std.atomic.Value(bool) {
            if (comptime !agents.hasAgentField(App, "worker") or !@hasField(@FieldType(AppAgent, "worker"), "turn_cancel_requested")) return null;
            return &agent.worker.turn_cancel_requested;
        }

        pub fn reachWorkspace(app: *App, agent: *AppAgent, dir: []const u8, tool_name: []const u8) void {
            const context = workspaceCaptureContext(app, agent) orelse return;
            agent.session_persistence.turn_capture.reach(context, dir, tool_name, &agent.session_persistence.write_mutex);
        }

        pub fn startWorkspaceCapture(app: *App, agent: *AppAgent, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
            const captures = &agent.session_persistence.turn_capture;
            if (step == .settle) return captures.settle();
            const context = workspaceCaptureContext(app, agent) orelse return;
            switch (step) {
                .begin => captures.begin(context, fresh),
                .capture => captures.start(context, &agent.session_persistence.write_mutex),
                .settle => unreachable,
            }
        }

        pub fn endWorkspaceCapture(app: *App, agent: *AppAgent) ?session_adapter.Session.CaptureTurn {
            if (comptime !turn_capture.supported) return null;
            const context = workspaceCaptureContext(app, agent) orelse return null;
            return agent.session_persistence.turn_capture.end(context, &agent.session_persistence.write_mutex);
        }

        pub fn savePromptImages(agent: *AppAgent, alloc: std.mem.Allocator, images: []types.ImageAttachment) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return;
            v2.savePromptImages(alloc, images) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_prompt_images_inline session={s} err={s}", .{ v2.id(), @errorName(err) });
            };
        }

        pub fn commitRuntimePreferences(
            app: *App,
            agent: *AppAgent,
            patch: SessionPreferencePatch,
        ) PreferenceCommitResult {
            var result = PreferenceCommitResult{};
            applySessionPreferencePatch(app, agent, patch) catch |err| {
                result.session_error = err;
            };
            if (patch.model != null or patch.fast_mode != null) {
                agent.session_persistence.fast_mode_model_bound =
                    patch.model != null and patch.fast_mode != null;
            }
            const subagent = if (comptime @hasField(App, "screen_owner")) agent.role == .subagent else false;

            if (!subagent) {
                var settings_attempt = config_runtime.attemptUserPreferences(
                    app.alloc,
                    patch.userSettingsPatch(),
                );
                switch (settings_attempt) {
                    .outcome => |outcome| {
                        result.settings_outcome = outcome;
                        settings_attempt = undefined;
                    },
                    .failure => |failure| {
                        result.settings_error = failure.err;
                        result.settings_failure_cleanup = failure.cleanup;
                        settings_attempt = undefined;
                    },
                }
            }
            if (result.settings_error == null and !subagent) {
                applyPreferencePatch(
                    app.alloc,
                    &agent.session_persistence.workspace_preferences,
                    patch,
                ) catch |err| {
                    result.session_error = err;
                };
            }

            if (result.session_error == null) {
                commitJsHostSnapshot(app, agent, "preferences", .keep);
            }

            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            if (agent.session_persistence.v2) |v2| {
                if (result.session_error != null) return result;
                const preferences = agent.session_persistence.session_preferences orelse return result;
                var without_run_model: ?session_codec.DurableSessionPreferences = null;
                defer if (without_run_model) |*value| value.deinit(app.alloc);
                if (patch.model == null and runsProcessModel(app, agent)) {
                    without_run_model = withSavedModel(app.alloc, v2, preferences) catch |err| {
                        result.session_error = err;
                        warnDegraded(app, agent, err) catch {};
                        return result;
                    };
                }
                v2.setPreferences(without_run_model orelse preferences) catch |err| {
                    result.session_error = err;
                    warnDegraded(app, agent, err) catch {};
                };
                return result;
            }
            return result;
        }

        fn withSavedModel(
            alloc: Allocator,
            v2: *session_adapter.Session,
            preferences: session_codec.DurableSessionPreferences,
        ) !session_codec.DurableSessionPreferences {
            var saved = try v2.currentPreferences(alloc);
            defer saved.deinit(alloc);
            var copy = try preferences.dupe(alloc);
            errdefer copy.deinit(alloc);
            const model = try alloc.dupe(u8, saved.model);
            alloc.free(copy.model);
            copy.model = model;
            copy.provider = saved.provider;
            return copy;
        }

        pub fn activeSessionId(agent: *AppAgent) ?[]const u8 {
            if (agent.session_persistence.v2) |v2| return v2.id();
            if (agent.session_persistence.js_host_session) |*owner| return owner.state.id;
            return null;
        }

        pub fn savedSessionId(agent: *AppAgent) ?[]const u8 {
            const v2 = agent.session_persistence.v2 orelse return null;
            if (!v2.saved()) return null;
            return v2.id();
        }

        pub fn reportProgramResume(app: *App) void {
            if (comptime (!@hasField(App, "program_resume") or !@hasDecl(App, "programResumeToken"))) return;
            const token = App.programResumeToken() orelse return;
            const agent = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("program_resume", "report dropped reason=no_open_instance", .{});
                return;
            };
            const session_id = savedSessionId(agent) orelse return;
            if (!app.program_resume.changed(session_id)) return;
            const folder = sessionFolderRealPath(app.alloc, agent) catch |err| blk: {
                debug_trace.logf("program_resume", "reason=folder_unavailable err={s}", .{@errorName(err)});
                break :blk null;
            };
            defer if (folder) |path| app.alloc.free(path);
            const report = programResumeBytes(app, token, session_id, folder) orelse return;
            const resumed = app.program_resume.reported;
            const kind: []const u8 = if (resumed) "resume" else "clear";
            debug_trace.logf("program_resume", "report kind={s} bytes={d}", .{ kind, report.bytes.len });
            app.writeProgramResume(report.bytes);
            if (resumed and report.names_folder) {
                if (folder) |path| startRexRule(app, path);
            }
        }

        pub fn noticeRexRule(app: *App) void {
            if (comptime !@hasField(App, "rex_rule")) return;
            const outcome = app.rex_rule.takeOutcome() orelse return;
            if (outcome != .added) {
                debug_trace.logf("rex_rule", "outcome={s}", .{@tagName(outcome)});
                return;
            }
            const agent = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("rex_rule", "notice dropped reason=no_open_instance", .{});
                return;
            };
            app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "rex",
                .tone = .information,
                .body = "fx added its Rex resume rule",
            }) catch |err| debug_trace.logf("rex_rule", "notice dropped err={s}", .{@errorName(err)});
        }

        const ProgramResumeReport = struct {
            bytes: []const u8,
            names_folder: bool,
        };

        fn programResumeBytes(app: *App, token: []const u8, session_id: []const u8, folder: ?[]const u8) ?ProgramResumeReport {
            const Reporter = @TypeOf(app.program_resume);
            var path_buffer: [2 * std.Io.Dir.max_path_bytes]u8 = undefined;
            const executable: []const u8 = App.programResumeExecutable(&path_buffer) orelse "fx";
            const process = Reporter.Process{
                .pid = @intCast(std.c.getpid()),
                .time_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s),
                .executable = executable,
                .cwd = app.workspace_root,
            };
            if (folder) |path| {
                if (Reporter.resumeValueFits(token, process, path)) {
                    const bytes = app.program_resume.update(token, process, session_id, path) orelse return null;
                    return .{ .bytes = bytes, .names_folder = true };
                }
                debug_trace.logf("program_resume", "reason=folder_does_not_fit", .{});
            }
            const bytes = app.program_resume.update(token, process, session_id, session_id) orelse return null;
            return .{ .bytes = bytes, .names_folder = false };
        }

        fn startRexRule(app: *App, session_folder: []const u8) void {
            if (comptime !@hasField(App, "rex_rule")) return;
            const agent = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("rex_rule", "start dropped reason=no_open_instance", .{});
                return;
            };
            const sessions_dir = std.Io.Dir.path.dirname(session_folder) orelse return;
            var scratch = std.heap.ArenaAllocator.init(app.alloc);
            defer scratch.deinit();
            const alloc = scratch.allocator();
            const state_dir = rexStateDir(alloc, agent) catch |err| {
                debug_trace.logf("rex_rule", "state dir unavailable err={s}", .{@errorName(err)});
                return;
            };
            app.rex_rule.start(app.alloc, .{
                .env = .{
                    .rex_bin_dir = io_mod.getenv("REX_BIN_DIR"),
                    .rex_block = io_mod.getenv("REX_BLOCK"),
                    .rex_server = io_mod.getenv("REX_SERVER"),
                    .xdg_config_home = io_mod.getenv("XDG_CONFIG_HOME"),
                    .home = io_mod.getenv("HOME"),
                    .token_ok = true,
                },
                .workspace_root = app.workspace_root,
                .state_dir = state_dir,
                .sessions_dir = sessions_dir,
                .exe_path = ownExePath(alloc),
                .setting_on = app.rex_resume_rule_enabled,
                .pid = @intCast(std.c.getpid()),
            });
        }

        fn ownExePath(alloc: Allocator) ?[]const u8 {
            const path = self_exe.pathForPeerReexec(alloc) catch return null;
            if (std.mem.startsWith(u8, path, "/proc/")) {
                alloc.free(path);
                return null;
            }
            return path;
        }

        const rex_state_dir_name = "rex";

        fn rexStateDir(alloc: Allocator, agent: *AppAgent) ![]u8 {
            const v2 = agent.session_persistence.v2 orelse return error.NoActiveSession;
            return profile_paths.rootPath(alloc, v2.store.home, &.{rex_state_dir_name});
        }

        fn sessionFolderRealPath(alloc: Allocator, agent: *AppAgent) ![]u8 {
            const v2 = agent.session_persistence.v2 orelse return error.NoActiveSession;
            const folder = try v2.folderPath(alloc);
            defer alloc.free(folder);
            return io_mod.realpathAlloc(alloc, folder);
        }

        pub fn clearProgramResume(app: *App) void {
            if (comptime (!@hasField(App, "program_resume") or !@hasDecl(App, "programResumeToken"))) return;
            const token = App.programResumeToken() orelse return;
            const pid: u32 = @intCast(std.c.getpid());
            const time_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
            const bytes = app.program_resume.clear(token, pid, time_s) orelse return;
            debug_trace.logf("program_resume", "report kind=clear bytes={d}", .{bytes.len});
            app.writeProgramResume(bytes);
        }

        pub fn setCachedSessionTitle(app: *App, agent: *AppAgent, title: []const u8) !void {
            if (comptime !agents.hasAgentField(App, "session_title")) return;
            agent.session_title.clearRetainingCapacity();
            try appendTitleWithoutControlBytes(app, agent, title);
            syncTerminalTitle(app, agent);
            renameRexSession(app, agent);
        }

        fn renameRexSession(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "rex_rename") or !@hasField(App, "main_agent")) return;
            const first = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("rex_rename", "rename dropped reason=no_open_instance", .{});
                return;
            };
            if (agent != first) return;
            if (firstFramePending(app)) return app.rex_rename.deferUntilFirstFrame();
            requestRexRename(app, agent);
        }

        pub fn renameRexSessionAfterFirstFrame(app: *App) void {
            if (comptime !@hasField(App, "rex_rename") or !@hasField(App, "main_agent")) return;
            if (firstFramePending(app)) return;
            if (!app.rex_rename.takeDeferred()) return;
            const first = @import("app_agents_runtime.zig").Runtime(App).firstInstance(app) orelse {
                debug_trace.logf("rex_rename", "rename dropped reason=no_open_instance", .{});
                return;
            };
            requestRexRename(app, first);
        }

        fn firstFramePending(app: *App) bool {
            if (comptime !@hasField(App, "shell")) return false;
            if (comptime !@hasField(@TypeOf(app.shell), "render_requests")) return false;
            return app.shell.render_requests.hasReason(.first_frame);
        }

        fn requestRexRename(app: *App, agent: *AppAgent) void {
            const title = cachedSessionTitle(agent) orelse return;
            app.rex_rename.request(app.alloc, .{
                .env = .{
                    .rex_bin_dir = io_mod.getenv("REX_BIN_DIR"),
                    .rex_block = io_mod.getenv("REX_BLOCK"),
                    .rex_server = io_mod.getenv("REX_SERVER"),
                },
                .workspace_root = app.workspace_root,
                .setting_on = app.rex_session_rename_enabled,
                .title = title,
            });
        }

        pub fn clearCachedSessionTitle(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "session_title")) return;
            agent.session_title.clearRetainingCapacity();
            syncTerminalTitle(app, agent);
        }

        fn appendTitleWithoutControlBytes(app: *App, agent: *AppAgent, title: []const u8) !void {
            var start: usize = 0;
            for (title, 0..) |byte, index| {
                if (byte >= 0x20 and byte != 0x7f) continue;
                try agent.session_title.appendSlice(app.alloc, title[start..index]);
                start = index + 1;
            }
            try agent.session_title.appendSlice(app.alloc, title[start..]);
        }

        fn terminalTitle(app: *App) host_capability.TerminalTitle {
            if (comptime @hasDecl(App, "terminalTitle")) {
                return app.terminalTitle();
            }
            if (comptime builtin.is_test) return host_capability.unavailable_terminal_title;
            @compileError("interactive session runtime requires a terminal title host capability");
        }

        pub fn syncTerminalTitle(app: *App, agent: *AppAgent) void {
            if (comptime !provider_runtime.supported(App)) return;
            if (comptime @hasField(App, "agent_on_screen")) {
                const on_screen: *const AppAgent = if (app.agent_on_screen) |child| &child.agent else &app.main_agent;
                if (agent != on_screen) return;
            }
            syncTerminalTitleWith(app, agent, terminalTitle(app));
        }

        pub fn syncTerminalTitleWith(
            app: *App,
            agent: *AppAgent,
            provider: host_capability.TerminalTitle,
        ) void {
            if (comptime !provider_runtime.supported(App)) return;
            if (cachedSessionTitle(agent)) |title| {
                provider.set(title);
                return;
            }
            const basename = if (comptime @hasField(App, "workspace_root"))
                std.Io.Dir.path.basename(app.workspace_root)
            else
                "";
            const folder = if (basename.len == 0) "workspace" else basename;
            const prefix = "fx v" ++ build_options.app_version ++ " | ";
            var label_buffer: [prefix.len + std.Io.Dir.max_path_bytes]u8 = undefined;
            const label = std.mem.print(&label_buffer, "{s}{s}", .{ prefix, folder }) catch |err| {
                debug_trace.logf("session", "terminal title workspace omitted err={s}", .{@errorName(err)});
                provider.set("fx v" ++ build_options.app_version);
                return;
            };
            provider.set(label);
        }

        pub fn cachedSessionTitle(agent: *AppAgent) ?[]const u8 {
            if (comptime !agents.hasAgentField(App, "session_title")) return null;
            return if (agent.session_title.items.len == 0) null else agent.session_title.items;
        }

        pub fn ensureCachedSessionTitle(app: *App, agent: *AppAgent) !void {
            if (comptime !agents.hasAgentField(App, "session_title")) return;
            if (agent.session_title.items.len > 0) return;
            var display = session_display_metadata.deriveFromHistory(
                app.alloc,
                agent.session.agent.history.items,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            defer display.deinit(app.alloc);
            if (!display.present) return;
            try setCachedSessionTitle(app, agent, display.title);
        }

        pub fn maybeStartSessionTitleGeneration(app: *App, agent: *AppAgent, prompt: []const u8) void {
            if (comptime host_target.is_wasm) return;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            if (comptime !@hasField(App, "session_title_generation")) return;
            if (comptime !agents.hasAgentField(App, "session_title")) return;
            if (comptime !agents.hasAgentField(App, "session")) return;
            if (comptime !@hasField(App, "auth")) return;
            if (comptime !@hasDecl(App, "agentStreamProvider")) return;
            if (comptime !@hasDecl(App, "sessionTitleModel")) return;
            if (comptime !provider_runtime.supported(App)) return;

            const excerpt = session_title_generation.promptExcerpt(prompt) orelse return;
            const title_model = titleModelFor(app, agent, app.sessionTitleModel(agent));
            const session_id = activeSessionId(agent) orelse return;
            const gate: session_title_generation.Gate = .{
                .setting_enabled = app.session_title_generation,
                .provider_supports_titles = title_model != null,
                .session_untitled = agent.session_title.items.len == 0 and
                    agent.session.agent.history.items.len == 0,
                .recovery_replay = false,
                .task_running = agent.session_persistence.title_generation.task != null,
                .title_started = agent.session_persistence.title_generation.startedFor(session_id),
            };
            if (!session_title_generation.shouldGenerate(gate)) {
                var without_record = gate;
                without_record.title_started = false;
                if (session_title_generation.shouldGenerate(without_record)) {
                    debug_trace.logf("session", "event=title_generation_skipped reason=already_started session={s}", .{session_id});
                }
                return;
            }

            const credential = app.auth.gatewayCredential() orelse return;
            const provider = provider_runtime.providerOf(app, agent);
            if (!model_provider.authorizesCredential(provider, credential.source)) {
                debug_trace.logf("session", "event=title_generation_skipped reason=sign_in_not_for_provider provider={t} source={t} session={s}", .{ provider, credential.source, session_id });
                return;
            }

            const routing: model_capabilities.GatewayRouting = if (comptime agents.hasAgentField(App, "worker")) routing: {
                const settings = agent.worker.effectiveAgentTurnSettings();
                break :routing .on(provider, settings.provider_order, settings.provider_strict);
            } else .{};
            const task = session_title_generation.Task.create(.{
                .session_id = session_id,
                .model = title_model.?,
                .prompt_excerpt = excerpt,
                .api_key = credential.api_key,
                .gateway_team = credential.gateway_team,
                .account_id = app.auth.accountId(),
                .credential_source = credential.source,
                .reads_shared_sign_in = true,
                .stream_provider = app.agentStreamProvider(agent),
                .gateway_routing = routing,
            }) catch |err| {
                agent.session_persistence.title_generation.recordSpawnFailure(session_id, title_model.?, err);
                return;
            };
            task.spawn() catch |err| {
                debug_trace.logf("session", "event=title_generation result=unavailable reason=spawn err={s}", .{@errorName(err)});
                agent.session_persistence.title_generation.recordSpawnFailure(session_id, title_model.?, err);
                task.destroy();
                return;
            };
            agent.session_persistence.title_generation.start(task);
        }

        fn titleModelFor(app: *App, agent: *AppAgent, provider_title_model: ?[]const u8) ?[]const u8 {
            const default_model = provider_title_model orelse return null;
            if (comptime !provider_runtime.supported(App)) return default_model;
            if (provider_runtime.providerOf(app, agent) != .gateway) return default_model;
            return token_pass_team.modelForSideCall(.title, provider_runtime.modelOf(app, agent), default_model);
        }

        pub fn pollSessionTitleGeneration(app: *App, agent: *AppAgent) !bool {
            if (comptime host_target.is_wasm) return false;
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (comptime !agents.hasAgentField(App, "session_title")) return false;
            if (comptime !agents.hasAgentField(App, "session")) return false;
            const task = agent.session_persistence.title_generation.takeCompleted() orelse return false;
            defer task.destroy();
            agent.session_persistence.title_generation.recordFinished(task);
            const title = task.takeTitle() orelse {
                debug_trace.logf("session", "event=title_generation_apply result=unavailable session={s}", .{task.session_id});
                return false;
            };
            defer std.heap.c_allocator.free(title);
            const active_id = activeSessionId(agent) orelse {
                debug_trace.logf("session", "event=title_generation_apply result=dropped reason=no_active_session", .{});
                agent.session_persistence.title_generation.recordDropped(.no_active_session, "");
                return false;
            };
            if (!std.mem.eql(u8, active_id, task.session_id)) {
                debug_trace.logf(
                    "session",
                    "event=title_generation_apply result=dropped reason=session_changed session={s} active={s}",
                    .{ task.session_id, active_id },
                );
                agent.session_persistence.title_generation.recordDropped(.session_changed, "");
                return false;
            }
            var installed = false;
            {
                agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
                defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
                if (agent.session_persistence.v2) |v2| {
                    installed = v2.installGeneratedTitle(agent.session.agent.history.items, title) catch |err| {
                        debug_trace.logf(
                            "session",
                            "event=title_generation_apply result=failed session={s} err={s}",
                            .{ task.session_id, @errorName(err) },
                        );
                        agent.session_persistence.title_generation.recordDropped(.install_failed, @errorName(err));
                        return false;
                    };
                    if (!installed) {
                        agent.session_persistence.title_generation.recordDropped(.user_title_present, "");
                    }
                } else {
                    debug_trace.logf(
                        "session",
                        "event=title_generation_apply result=dropped reason=not_writable session={s}",
                        .{task.session_id},
                    );
                    agent.session_persistence.title_generation.recordDropped(.not_writable, "");
                }
            }
            if (!installed) return false;
            try setCachedSessionTitle(app, agent, title);
            invalidateSessionPickerCaches(agent);
            debug_trace.logf("session", "event=title_generation_apply result=installed session={s}", .{task.session_id});
            return true;
        }

        pub const RenameError = error{
            EmptyTitle,
            TitleTooLong,
            InvalidTitle,
            MultilineTitle,
            NoActiveSession,
        };

        pub fn validateSessionTitle(raw: []const u8) RenameError![]const u8 {
            const title = std.mem.trim(u8, withoutWrappingQuotes(std.mem.trim(u8, raw, " \t\r\n")), " \t");
            if (title.len == 0) return error.EmptyTitle;
            if (title.len > session_display_metadata.max_title_bytes) return error.TitleTooLong;
            if (!std.unicode.utf8ValidateSlice(title)) return error.InvalidTitle;
            if (std.mem.findAny(u8, title, "\r\n") != null) return error.MultilineTitle;
            for (title) |byte| {
                if (byte < 0x20 or byte == 0x7f) return error.InvalidTitle;
            }
            return title;
        }

        fn withoutWrappingQuotes(text: []const u8) []const u8 {
            if (text.len < 2) return text;
            const quote = text[0];
            if (quote != '"' and quote != '\'') return text;
            if (text[text.len - 1] != quote) return text;
            const inner = text[1 .. text.len - 1];
            if (std.mem.findScalar(u8, inner, quote) != null) return text;
            return inner;
        }

        pub fn renameActiveSession(app: *App, agent: *AppAgent, raw: []const u8) !void {
            const title = try validateSessionTitle(raw);
            if (comptime !agents.hasAgentField(App, "session_persistence")) return error.NoActiveSession;
            const v2 = agent.session_persistence.v2 orelse return error.NoActiveSession;

            try setCachedSessionTitle(app, agent, title);

            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            try v2.rename(title);
            invalidateSessionPickerCaches(agent);
        }

        pub fn activeSessionDisplayPath(
            agent: *AppAgent,
            alloc: Allocator,
        ) !?[]u8 {
            const v2 = agent.session_persistence.v2 orelse return null;
            return try v2.folderPath(alloc);
        }

        pub fn childCapability(agent: *AppAgent) ?*session_child_store.SessionChildCapability {
            if (agent.session_persistence.v2 == null) return null;
            return activeChildCapability(agent) catch null;
        }

        fn activeChildCapability(agent: *AppAgent) !*session_child_store.SessionChildCapability {
            const v2 = agent.session_persistence.v2 orelse return error.SessionPersistenceUnavailable;
            return v2.childCapability();
        }

        pub fn subagentHost(app: *App) ?*subagent_tool_host.Runtime {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            return app.main_agent.session_persistence.subagent_host;
        }

        pub fn ownSubagentHost(agent: *AppAgent) ?*subagent_tool_host.Runtime {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            return agent.session_persistence.subagent_host;
        }

        pub fn rebindAfterMove(app: *App, agent: *AppAgent) void {
            syncAcceptedInputHooks(agent);
            if (agent.session_persistence.v2_store) |store| {
                if (store.notice != null) store.notice = .{ .context = app, .emit = conversionNotice };
            }
            const host = agent.session_persistence.subagent_host orelse return;
            host.rebindHost(app, subagentAuthorityResolver(app));
            bindToolboxBehind(app, host);
        }

        fn bindToolboxBehind(app: *App, host: *subagent_tool_host.Runtime) void {
            if (comptime @hasField(App, "toolbox_behind")) host.authority_resolver.toolbox_behind = &app.toolbox_behind;
        }

        pub fn disableSubagentHost(app: *App, agent: *AppAgent) void {
            if (agent.session_persistence.subagent_host) |host| {
                host.deinit();
                agent.session_persistence.subagent_host = null;
            }
            if (agent.session_persistence.v2_children) |children| {
                children.deinit();
                app.alloc.destroy(children);
                agent.session_persistence.v2_children = null;
            }
        }

        pub fn finalizePersistence(app: *App, agent: *AppAgent) void {
            agent.session_persistence.session_picker_open.deinit();
            closeWritableSession(app, agent);
        }

        pub fn recordShutdownFailure(agent: *AppAgent, err: anyerror) void {
            if (agent.session_persistence.shutdown_failure == null) {
                agent.session_persistence.shutdown_failure = err;
            }
            debug_trace.logf("session", "shutdown finished prompt persistence failed err={s}", .{@errorName(err)});
        }

        pub fn finalizePersistenceWithResumeHandoff(app: *App, agent: *AppAgent) ?ResumeHandoff {
            endHookedSession(app, agent);
            return closeWritableSessionWithResumeHandoff(app, agent);
        }

        pub fn requestResumeHandoff(agent: *AppAgent) void {
            agent.session_persistence.resume_handoff_intent = .requested;
        }

        pub fn requestUpgradeResumeHandoff(agent: *AppAgent) void {
            agent.session_persistence.resume_handoff_intent = .upgrade_requested;
        }

        pub fn cancelUpgradeResumeHandoff(agent: *AppAgent) void {
            if (agent.session_persistence.resume_handoff_intent != .upgrade_requested) return;
            agent.session_persistence.resume_handoff_intent = .none;
        }

        pub fn prepareResumeHandoff(agent: *AppAgent) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            if (agent.session_persistence.v2 == null) return error.SessionPersistenceUnavailable;
        }

        pub fn suspendToJobControl(app: *App, footer_rows: u16) !void {
            const paste_events_enabled = if (comptime @hasField(App, "terminal_input_runtime"))
                app.terminal_input_runtime.paste_events_enabled
            else
                true;
            return app_lifecycle.suspendToJobControl(
                &app.terminal,
                &app.shell,
                &app.metrics,
                footer_rows,
                paste_events_enabled,
            );
        }

        pub fn deinitPersistence(app: *App, agent: *AppAgent) void {
            if (agent.session_persistence.switch_deferred_save_failure) |failure| {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason=persistence_deinit save_err={s}",
                    .{@errorName(failure)},
                );
                agent.session_persistence.switch_deferred_save_failure = null;
            }
            closeWritableSession(app, agent);
            agent.session_persistence.deinit(app.alloc);
            finishCaptureMaintenance(app, agent);
        }

        pub fn deinitPersistenceForProcessExit(app: *App, agent: *AppAgent) void {
            if (agent.session_persistence.switch_deferred_save_failure) |failure| {
                debug_trace.logf(
                    "session",
                    "save failure notice dropped kind=semantic_notice size=1 reason=process_exit save_err={s}",
                    .{@errorName(failure)},
                );
                agent.session_persistence.switch_deferred_save_failure = null;
            }
            closeWritableSession(app, agent);
            agent.session_persistence.deinitForProcessExit(app.alloc);
            finishCaptureMaintenance(app, agent);
        }

        fn finishCaptureMaintenance(app: *App, agent: *AppAgent) void {
            if (comptime !turn_capture.supported or !@hasField(App, "main_agent")) return;
            if (agent != &app.main_agent) return;
            turn_capture.finishMaintenance();
        }

        pub fn requestPersistenceShutdown(agent: *AppAgent) void {
            agent.session_persistence.session_picker_load.requestStop();
            agent.session_persistence.session_picker_open.cancel("shutdown");
            agent.session_persistence.title_generation.requestStop();
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                agent.session_persistence.pending_input_restore.onSessionClosed();
            }
        }

        fn LiveHistorySink(comptime SinkApp: type) type {
            return struct {
                app: *SinkApp,
                agent: ?*AppAgent = null,

                const Self = @This();

                fn appendNotice(self: *Self, notice: types.SemanticNotice) !void {
                    try self.app.writeDomainNotice(notice, true);
                }

                fn setCreatedAtMs(_: *Self, _: i64) void {}

                fn materializeCommandReplay(_: *const Self) bool {
                    return true;
                }

                fn appendTurnSummary(self: *Self, summary: types.TurnSummary) !void {
                    if (comptime @hasField(SinkApp, "shell")) {
                        if (comptime @hasDecl(@TypeOf(self.app.shell), "appendTurnSummaryEntry")) {
                            _ = try self.app.shell.appendTurnSummaryEntry(self.app.alloc, summary);
                        }
                    }
                }

                fn appendUserTurn(self: *Self, user: types.UserTurn, has_prior_turns: bool) !void {
                    try self.app.writeUserPromptCardWithSpacing(user, has_prior_turns);
                }

                fn appendRaw(self: *Self, text: []const u8) !void {
                    try self.app.writeTranscript(text, true);
                }

                fn appendTurnCancellation(self: *Self) !void {
                    const line = try transcript_runtime.formatHistoricalToolStatusLine(
                        self.app.alloc,
                        .cancelled,
                        "Cancelled",
                    );
                    defer self.app.alloc.free(line);
                    try self.app.writeTranscriptClassified(
                        line,
                        true,
                        .turn_cancellation,
                    );
                }

                fn appendToolStatus(
                    self: *Self,
                    kind: types.ToolOutcomeKind,
                    status: []const u8,
                ) !u32 {
                    if (comptime @hasDecl(SinkApp, "writeCompletedToolStatusReturningEntryId")) {
                        return self.app.writeCompletedToolStatusReturningEntryId(kind, status, true);
                    }
                    try self.app.writeCompletedToolStatus(kind, status, true);
                    return 0;
                }

                fn appendCommandOutput(
                    self: *Self,
                    stream: command_output_content.Stream,
                    text: []const u8,
                ) !void {
                    try self.app.writeCommandOutputChunk(stream, text, true);
                }

                fn finishCommandOutput(self: *Self) !void {
                    try self.app.flushCommandOutputSummary(true);
                }

                fn attachHistoricalToolDetail(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalToolDetail")) {
                        try self.app.attachHistoricalToolDetail(entry_id, call, result);
                    }
                }

                fn attachHistoricalToolDetailWithLifecycle(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                    lifecycle_id: types.ToolLifecycleId,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalToolDetailWithLifecycle")) {
                        try self.app.attachHistoricalToolDetailWithLifecycle(
                            entry_id,
                            call,
                            result,
                            lifecycle_id,
                        );
                    } else {
                        try self.attachHistoricalToolDetail(entry_id, call, result);
                    }
                }

                fn attachHistoricalToolDetailAfterCommandOutput(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalToolDetailAfterCommandOutput")) {
                        try self.app.attachHistoricalToolDetailAfterCommandOutput(
                            entry_id,
                            call,
                            result,
                        );
                    } else {
                        try self.attachHistoricalToolDetail(entry_id, call, result);
                    }
                }

                fn attachHistoricalToolCallWithoutResult(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalToolCallWithoutResult")) {
                        try self.app.attachHistoricalToolCallWithoutResult(entry_id, call);
                    }
                }

                fn attachHistoricalBridgeCall(
                    self: *Self,
                    entry_id: u32,
                    tool: []const u8,
                    outcome: types.ToolOutcomeKind,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalBridgeCall")) {
                        try self.app.attachHistoricalBridgeCall(entry_id, tool, outcome);
                    }
                }

                pub fn attachHistoricalMcpToolName(self: *Self, entry_id: u32, name: types.McpToolName) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalMcpToolName")) {
                        try self.app.attachHistoricalMcpToolName(entry_id, name);
                    }
                }

                fn attachHistoricalCommandOutput(self: *Self, entry_id: u32) void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalCommandOutput")) {
                        self.app.attachHistoricalCommandOutput(entry_id);
                    }
                }

                fn attachHistoricalCancelledCommandDetail(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    command_artifact_handle: ?[]const u8,
                    replayed_output: bool,
                ) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalCancelledCommandDetail")) {
                        try self.app.attachHistoricalCancelledCommandDetail(
                            entry_id,
                            call,
                            command_artifact_handle,
                            replayed_output,
                        );
                    }
                }

                fn attachHistoricalCancelledCallDetail(self: *Self, entry_id: u32, call: types.ToolCall) !void {
                    if (comptime @hasDecl(SinkApp, "attachHistoricalCancelledCallDetail")) {
                        try self.app.attachHistoricalCancelledCallDetail(entry_id, call);
                    }
                }

                fn appendQuestionResolution(
                    self: *Self,
                    answers: []const types.QuestionAnswer,
                ) !u32 {
                    return self.app.writeHistoricalQuestionResolution(answers);
                }

                fn appendDiff(self: *Self, payload: diff.DiffEntryPayload) !void {
                    try self.app.registerAndEmitDiffBlock(payload);
                }

                fn appendAssistantText(self: *Self, text: []const u8) !void {
                    try SinkApp.pacerEmit(self.app, text);
                }

                fn appendAssistantTable(
                    self: *Self,
                    table: assistant_presentation.TablePayload,
                ) !void {
                    try self.app.appendAssistantTable(table);
                }

                fn appendAssistantCodeBlock(
                    self: *Self,
                    block: assistant_presentation.CodeBlockPayload,
                ) !void {
                    try self.app.appendAssistantCodeBlock(block);
                }

                fn appendAssistantThematicRule(self: *Self) !void {
                    try self.app.appendAssistantThematicRule();
                }
            };
        }

        fn DetachedHistorySink(comptime Projection: type) type {
            return struct {
                app: *App,
                projection: *Projection,
                labels: *const HistoricalSessionLabels,
                agent: ?*AppAgent = null,
                session: ?*session_adapter.Session = null,

                const Self = @This();

                fn activityKind(self: *Self, call: types.ToolCall) types.ToolActivityKind {
                    return self.app.historicalToolActivityKind(agents.screenAgentOf(self.app), call);
                }

                fn attachSessionCommandDisplay(self: *Self, entry_id: u32, call: types.ToolCall, label: []const u8) void {
                    var scratch_state = std.heap.ArenaAllocator.init(self.projection.alloc);
                    defer mem_utils.deinit_arena(scratch_state);
                    const scratch = scratch_state.allocator();
                    const reflow = historicalSessionReflow(scratch, self.app.toolRegistry(agents.screenAgentOf(self.app)), self.labels, call) orelse {
                        debug_trace.logf(
                            "session",
                            "historical session command unknown entry_id={d}",
                            .{entry_id},
                        );
                        return;
                    };
                    self.projection.setHistoricalToolCommandMetadata(
                        entry_id,
                        reflow,
                        label,
                    ) catch |err| debug_trace.logf(
                        "session",
                        "historical session command metadata unavailable entry_id={d} err={s}",
                        .{ entry_id, @errorName(err) },
                    );
                }

                fn attachCommandDisplay(self: *Self, entry_id: u32, call: types.ToolCall) !void {
                    switch (tooling_presentation.startedCommandRow(
                        self.projection.alloc,
                        self.app.toolRegistry(agents.screenAgentOf(self.app)),
                        self.app.workspace_root,
                        null,
                        call,
                    )) {
                        .named => |row| {
                            defer self.projection.alloc.free(row.display);
                            self.projection.setHistoricalToolCommandMetadata(
                                entry_id,
                                row.display,
                                row.action_label,
                            ) catch |err| debug_trace.logf(
                                "session",
                                "historical command metadata unavailable entry_id={d} err={s}",
                                .{ entry_id, @errorName(err) },
                            );
                        },
                        .session => |label| self.attachSessionCommandDisplay(entry_id, call, label),
                        .none, .unnamed => {},
                    }
                }

                fn appendNotice(self: *Self, notice: types.SemanticNotice) !void {
                    _ = try self.projection.appendNotice(notice);
                }

                fn setCreatedAtMs(self: *Self, created_at_ms: i64) void {
                    self.projection.setCreatedAtMs(created_at_ms);
                }

                fn materializeCommandReplay(_: *const Self) bool {
                    return false;
                }

                fn appendTurnSummary(self: *Self, summary: types.TurnSummary) !void {
                    try self.projection.appendTurnSummary(summary);
                }

                fn appendUserTurn(self: *Self, user: types.UserTurn, _: bool) !void {
                    if (try subagent_reports.row(self.projection.alloc, user)) |shown| {
                        defer shown.deinit(self.projection.alloc);
                        const entry_id = try self.projection.appendToolStatus(shown.outcome, shown.status);
                        try self.projection.attachSubagentReportDetail(entry_id, subagent_reports.Row.call, shown.result(self.projection.created_at_ms));
                        return;
                    }
                    _ = try self.projection.appendUserTurn(user);
                }

                fn appendRaw(self: *Self, text: []const u8) !void {
                    _ = try self.projection.appendRawClassified(text, .unknown_raw);
                }

                fn appendTurnCancellation(self: *Self) !void {
                    const line = try transcript_runtime.formatHistoricalToolStatusLine(
                        self.projection.alloc,
                        .cancelled,
                        "Cancelled",
                    );
                    defer self.projection.alloc.free(line);
                    _ = try self.projection.appendRawClassified(
                        line,
                        .turn_cancellation,
                    );
                }

                fn appendToolStatus(
                    self: *Self,
                    kind: types.ToolOutcomeKind,
                    status: []const u8,
                ) !u32 {
                    return self.projection.appendToolStatus(kind, status);
                }

                fn appendCommandOutput(
                    self: *Self,
                    stream: command_output_content.Stream,
                    text: []const u8,
                ) !void {
                    try self.projection.appendCommandOutput(null, stream, text);
                }

                fn finishCommandOutput(self: *Self) !void {
                    try self.projection.finishCommandOutput(null);
                }

                fn attachHistoricalToolDetail(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                ) !void {
                    try self.projection.attachHistoricalToolDetail(
                        entry_id,
                        call,
                        self.activityKind(call),
                        result,
                    );
                    try self.attachCommandDisplay(entry_id, call);
                }

                fn attachHistoricalToolDetailWithLifecycle(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                    lifecycle_id: types.ToolLifecycleId,
                ) !void {
                    try self.projection.attachHistoricalToolDetailWithLifecycle(
                        entry_id,
                        call,
                        self.activityKind(call),
                        result,
                        lifecycle_id,
                    );
                    try self.attachCommandDisplay(entry_id, call);
                }

                fn attachHistoricalToolDetailAfterCommandOutput(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    result: types.PersistedToolResult,
                ) !void {
                    try self.projection.attachHistoricalToolDetailAfterCommandOutput(
                        entry_id,
                        call,
                        self.activityKind(call),
                        result,
                    );
                    try self.attachCommandDisplay(entry_id, call);
                }

                fn attachHistoricalToolCallWithoutResult(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                ) !void {
                    try self.projection.attachHistoricalToolCallWithoutResult(entry_id, call);
                }

                fn attachHistoricalBridgeCall(
                    self: *Self,
                    entry_id: u32,
                    tool: []const u8,
                    outcome: types.ToolOutcomeKind,
                ) !void {
                    try self.projection.attachHistoricalBridgeCall(entry_id, tool, outcome);
                }

                pub fn attachHistoricalMcpToolName(self: *Self, entry_id: u32, name: types.McpToolName) !void {
                    if (comptime @hasDecl(Projection, "attachHistoricalMcpToolName")) {
                        try self.projection.attachHistoricalMcpToolName(entry_id, name);
                    }
                }

                fn attachHistoricalCommandOutput(self: *Self, entry_id: u32) void {
                    self.projection.attachHistoricalCommandOutput(entry_id);
                }

                fn attachHistoricalCancelledCommandDetail(
                    self: *Self,
                    entry_id: u32,
                    call: types.ToolCall,
                    command_artifact_handle: ?[]const u8,
                    replayed_output: bool,
                ) !void {
                    try self.projection.attachHistoricalCancelledCommandDetail(
                        entry_id,
                        call,
                        command_artifact_handle,
                        replayed_output,
                    );
                    try self.attachCommandDisplay(entry_id, call);
                }

                fn attachHistoricalCancelledCallDetail(self: *Self, entry_id: u32, call: types.ToolCall) !void {
                    try self.projection.attachHistoricalCancelledCallDetail(entry_id, call, self.activityKind(call));
                }

                fn appendQuestionResolution(
                    self: *Self,
                    answers: []const types.QuestionAnswer,
                ) !u32 {
                    return self.projection.appendQuestionAnswers(answers);
                }

                fn appendDiff(self: *Self, payload: diff.DiffEntryPayload) !void {
                    try self.projection.appendDiff(payload);
                }

                fn appendAssistantText(self: *Self, text: []const u8) !void {
                    try self.projection.appendAssistantText(text);
                }

                fn appendAssistantTable(
                    self: *Self,
                    table: assistant_presentation.TablePayload,
                ) !void {
                    try self.projection.appendAssistantTable(table);
                }

                fn appendAssistantCodeBlock(
                    self: *Self,
                    block: assistant_presentation.CodeBlockPayload,
                ) !void {
                    try self.projection.appendAssistantCodeBlock(block);
                }

                fn appendAssistantThematicRule(self: *Self) !void {
                    try self.projection.appendAssistantThematicRule();
                }
            };
        }

        const HistoricalSessionLabels = struct {
            const Label = struct {
                label: []const u8,
                reflow: ?[]const u8,
            };

            workspace_root: []const u8,
            map: collections.StringArrayMap(Label) = .empty,
            saved_output_sources: tool_presentation.ReplayedSavedOutputSources = .{},

            fn deinit(self: *HistoricalSessionLabels, alloc: Allocator) void {
                var it = self.map.iterator();
                while (it.next()) |entry| {
                    alloc.free(entry.key_ptr.*);
                    alloc.free(entry.value_ptr.label);
                    if (entry.value_ptr.reflow) |value| alloc.free(value);
                }
                self.map.deinit(alloc);
                self.saved_output_sources.deinit(alloc);
            }
        };

        fn historicalSessionTarget(
            arena: Allocator,
            registry: tool_dispatch.Registry,
            labels: *const HistoricalSessionLabels,
            call: types.ToolCall,
        ) ?[]const u8 {
            const entry = historicalSessionLabelEntry(arena, registry, labels, call) orelse return null;
            return entry.label;
        }

        fn historicalSessionReflow(
            arena: Allocator,
            registry: tool_dispatch.Registry,
            labels: *const HistoricalSessionLabels,
            call: types.ToolCall,
        ) ?[]const u8 {
            const entry = historicalSessionLabelEntry(arena, registry, labels, call) orelse return null;
            return entry.reflow;
        }

        fn historicalSessionLabelEntry(
            arena: Allocator,
            registry: tool_dispatch.Registry,
            labels: *const HistoricalSessionLabels,
            call: types.ToolCall,
        ) ?HistoricalSessionLabels.Label {
            const session_id = tooling_presentation.sessionTargetId(arena, registry, call) orelse return null;
            return labels.map.get(session_id);
        }

        fn historicalSessionIdFromOutput(
            alloc: Allocator,
            output: []const u8,
            buffer: *[128]u8,
        ) ?[]const u8 {
            if (copyParsedSessionId(alloc, output, buffer)) |session_id| return session_id;
            const key = "\"session_id\":\"";
            const start = (std.mem.find(u8, output, key) orelse return null) + key.len;
            const end = std.mem.findScalarPos(u8, output, start, '"') orelse return null;
            return copyHistoricalSessionId(output[start..end], buffer);
        }

        fn copyParsedSessionId(alloc: Allocator, output: []const u8, buffer: *[128]u8) ?[]const u8 {
            var parsed = std.json.parseFromSlice(
                std.json.Value,
                alloc,
                output,
                .{},
            ) catch return null;
            defer parsed.deinit();
            if (parsed.value != .object) return null;
            const value = parsed.value.object.get("session_id") orelse return null;
            if (value != .string) return null;
            return copyHistoricalSessionId(value.string, buffer);
        }

        fn copyHistoricalSessionId(raw: []const u8, buffer: *[128]u8) ?[]const u8 {
            if (!validHistoricalSessionId(raw)) return null;
            @memcpy(buffer[0..raw.len], raw);
            return buffer[0..raw.len];
        }

        fn validHistoricalSessionId(session_id: []const u8) bool {
            if (session_id.len == 0 or session_id.len > 128) return false;
            for (session_id) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
            }
            return true;
        }

        fn recordHistoricalSessionLabel(
            app: *App,
            labels: *HistoricalSessionLabels,
            call: types.ToolCall,
            result: types.PersistedToolResult,
        ) Allocator.Error!void {
            var scratch_state = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(scratch_state);
            const scratch = scratch_state.allocator();
            const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch return;
            if (!tooling_presentation.isCapturedCommandCall(app.toolRegistry(agents.screenAgentOf(app)), call, args)) return;
            const command = tool_args.optionalStringArg(args, "command") orelse return;
            const output = if (result.output.len > 0)
                result.output
            else
                result.preview orelse return;
            var session_id_buffer: [128]u8 = undefined;
            const session_id = historicalSessionIdFromOutput(scratch, output, &session_id_buffer) orelse return;
            const label = (try tooling_presentation.formatHistoricalTerminalDisplayTarget(
                app.alloc,
                command,
                labels.workspace_root,
            )) orelse {
                debug_trace.logf(
                    "session",
                    "historical session label withheld call_id={s} session_id={s}",
                    .{ call.id, session_id },
                );
                return;
            };
            errdefer app.alloc.free(label);
            const reflow: ?[]const u8 = (try tooling_presentation.formatRunCommandDetailBounded(
                app.alloc,
                command,
                labels.workspace_root,
                tooling_presentation.max_run_command_reflow_bytes,
            )) orelse null;
            errdefer if (reflow) |value| app.alloc.free(value);
            const owned_id = try app.alloc.dupe(u8, session_id);
            errdefer app.alloc.free(owned_id);
            const gop = try labels.map.getOrPut(app.alloc, owned_id);
            if (gop.found_existing) {
                app.alloc.free(owned_id);
                app.alloc.free(gop.value_ptr.label);
                if (gop.value_ptr.reflow) |value| app.alloc.free(value);
            }
            gop.value_ptr.* = .{ .label = label, .reflow = reflow };
        }

        pub fn loadTranscriptArchive(app: *App, agent: *AppAgent, back: u32) !void {
            if (comptime !@hasField(App, "shell") or !@hasDecl(App, "beginResumeProjection")) return error.TranscriptArchiveUnavailable;
            if (back == 0) return error.TranscriptArchiveUnavailable;
            const read = &agent.session_persistence.transcript_archive_read;
            const generation = app.shell.transcript_archive_generation;
            if (read.pendingFor(back, generation)) return;
            const v2 = agent.session_persistence.v2 orelse return error.SessionPersistenceUnavailable;
            const started_ns = io_mod.nanoTimestamp();
            const held_start = agent.session_persistence.resumed_archive_boundary orelse return error.TranscriptArchiveUnavailable;
            const cache = &agent.session_persistence.transcript_archive_boundaries;
            const stale = if (cache.key) |key| !std.meta.eql(key.newest, held_start) else true;
            if (stale) {
                cache.starts.clearRetainingCapacity();
                cache.key = .{ .newest = held_start, .holds_previous = false };
                cache.damaged_from = null;
                cache.held_start = held_start;
            }
            while (cache.starts.items.len < back) {
                const next_back: u32 = @intCast(cache.starts.items.len + 1);
                const end = (if (next_back == 1) cache.held_start else cache.starts.items[next_back - 2]) orelse
                    return if (cache.damages(next_back)) error.TranscriptArchiveDamaged else error.TranscriptArchiveUnavailable;
                try cache.starts.append(app.alloc, cache.startOf(next_back, try v2.previousCompactionCursor(app.alloc, end)));
            }
            const start = cache.starts.items[back - 1];
            const reader = try v2.cycleReader(std.heap.c_allocator);
            try read.start(reader, .{ .back = back, .start = start, .generation = generation });
            debug_trace.logf("full_transcript_cache", "archive_read_started back={d} generation={d} find_us={d}", .{
                back,
                generation,
                @divTrunc(io_mod.nanoTimestamp() - started_ns, std.time.ns_per_us),
            });
        }

        const ArchiveReplay = struct {
            alloc: Allocator,
            projection: resume_projection.ResumeProjection,
            labels: HistoricalSessionLabels,
            has_prior_turns: bool = false,
            next: usize = 0,
            replay_ns: i128 = 0,
            longest_slice_ns: i128 = 0,

            fn create(app: *App, back: u32) !*ArchiveReplay {
                const self = try app.alloc.create(ArchiveReplay);
                errdefer app.alloc.destroy(self);
                self.* = .{
                    .alloc = app.alloc,
                    .projection = try resume_projection.ResumeProjection.initEmpty(app.alloc, &app.shell, 0, 1),
                    .labels = .{ .workspace_root = app.workspace_root },
                };
                self.projection.runtime.notebook.next_entry_id = transcript_runtime.archiveEntryIdBase(back);
                return self;
            }

            fn destroy(context: *anyopaque) void {
                const self: *ArchiveReplay = @ptrCast(@alignCast(context));
                self.projection.deinit();
                self.labels.deinit(self.alloc);
                self.alloc.destroy(self);
            }
        };

        const archive_replay_slice_ns: i128 = 4 * std.time.ns_per_ms;

        pub fn pollTranscriptArchive(app: *App, agent: *AppAgent) !bool {
            if (comptime !@hasField(App, "shell") or !@hasDecl(App, "beginResumeProjection")) return false;
            const read = &agent.session_persistence.transcript_archive_read;
            if (read.dropIfStale(app.shell.transcript_archive_generation)) return false;
            const task = read.completed() orelse return false;
            const back = task.request.back;
            const outcome = advanceTranscriptArchiveReplay(app, agent, task) catch |err| {
                read.finish();
                return err;
            };
            switch (outcome) {
                .replaying => return false,
                .installed => {
                    read.finish();
                    return true;
                },
                .empty_cycle_skipped => {
                    read.finish();
                    try loadTranscriptArchive(app, agent, back);
                    return false;
                },
            }
        }

        const ArchiveReplayOutcome = enum { replaying, installed, empty_cycle_skipped };

        fn advanceTranscriptArchiveReplay(app: *App, agent: *AppAgent, task: *session_persistence.TranscriptArchiveRead.Task) !ArchiveReplayOutcome {
            if (task.failure) |err| return err;
            const back = task.request.back;
            const cache = &agent.session_persistence.transcript_archive_boundaries;
            const replay: *ArchiveReplay = if (task.replay) |held| @ptrCast(@alignCast(held.state)) else blk: {
                const created = try ArchiveReplay.create(app, back);
                task.replay = .{ .state = created, .deinit_fn = ArchiveReplay.destroy };
                break :blk created;
            };
            var sink = DetachedHistorySink(resume_projection.ResumeProjection){
                .app = app,
                .projection = &replay.projection,
                .labels = &replay.labels,
            };
            const slice_started_ns = io_mod.nanoTimestamp();
            while (replay.next < task.turns.items.len) {
                try replayHistoryToSinkIncremental(app, agent, &sink, task.turns.items[replay.next..][0..1], &replay.has_prior_turns, &replay.labels);
                replay.next += 1;
                if (io_mod.nanoTimestamp() - slice_started_ns >= archive_replay_slice_ns) break;
            }
            const slice_ns = io_mod.nanoTimestamp() - slice_started_ns;
            replay.replay_ns += slice_ns;
            replay.longest_slice_ns = @max(replay.longest_slice_ns, slice_ns);
            if (replay.next < task.turns.items.len) return .replaying;
            const projection = &replay.projection;
            if (projection.runtime.notebook.entries.items.len == 0) if (task.request.start) |empty_start| {
                const v2 = agent.session_persistence.v2 orelse return error.SessionPersistenceUnavailable;
                if (cache.starts.items.len < back) return error.TranscriptArchiveUnavailable;
                cache.starts.items[back - 1] = cache.startOf(back, try v2.previousCompactionCursor(app.alloc, empty_start));
                cache.starts.shrinkRetainingCapacity(back);
                debug_trace.logf("full_transcript_cache", "archive_empty_cycle_skipped back={d}", .{back});
                return .empty_cycle_skipped;
            };
            const archived = try projection.intoArchivedRuntime();
            const entries = archived.notebook.entries.items.len;
            const damaged = task.damaged or cache.damages(back);
            try app.shell.installTranscriptArchive(app.alloc, back, task.request.start != null, archived, damaged);
            debug_trace.logf("full_transcript_cache", "archive_loaded back={d} entries={d} damaged={} read_us={d} replay_us={d} longest_slice_us={d}", .{
                back,
                entries,
                damaged,
                @divTrunc(task.read_ns, std.time.ns_per_us),
                @divTrunc(replay.replay_ns, std.time.ns_per_us),
                @divTrunc(replay.longest_slice_ns, std.time.ns_per_us),
            });
            return .installed;
        }

        fn transcriptInContext(app: *App, agent: *AppAgent) bool {
            if (comptime @hasDecl(App, "screenAgent")) return app.screenAgent() == agent;
            return true;
        }

        fn setResumedArchiveBoundary(app: *App, agent: *AppAgent, holds_previous: bool) void {
            agent.session_persistence.resumed_archive_boundary = null;
            if (comptime !runtime_profile.allows(App, .durable_sessions)) return;
            const v2 = agent.session_persistence.v2 orelse return;
            const newest = v2.previousCompactionCursor(app.alloc, null) catch return;
            const boundary = if (!holds_previous)
                newest.cursor
            else if (newest.cursor) |cursor|
                (v2.previousCompactionCursor(app.alloc, cursor) catch return).cursor
            else
                null;
            agent.session_persistence.resumed_archive_boundary = boundary;
        }

        fn syncTranscriptArchiveAvailable(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "shell")) return;
            if (comptime !@hasField(@TypeOf(app.shell), "transcript_archive_available")) return;
            if (!transcriptInContext(app, agent)) return;
            if (agent.session_persistence.v2 == null) {
                app.shell.transcript_archive_available = false;
                return;
            }
            app.shell.transcript_archive_available = agent.session_persistence.resumed_archive_boundary != null;
        }

        pub fn rebuildChildView(app: *App, agent: *AppAgent, history: []const types.HistoryTurn) !void {
            if (comptime !@hasDecl(App, "installResumeProjectionInto")) return;
            var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer labels.deinit(app.alloc);
            var projection = try app.beginResumeProjection(agent);
            defer projection.deinit();
            var sink = DetachedHistorySink(@TypeOf(projection)){
                .app = app,
                .projection = &projection,
                .labels = &labels,
                .agent = agent,
            };
            const holds_previous = try replayResumedHistoryToSink(app, agent, &sink, history, &labels);
            try projection.finalize();
            var scratch: transcript_runtime.TranscriptRuntime = .{};
            defer scratch.deinit(app.alloc);
            scratch.adoptTranscriptView(&app.shell);
            try scratch.setTranscriptWindowSaved(app.alloc, agent.session_persistence.v2 != null);
            try app.installResumeProjectionInto(agent, &projection, &scratch, holds_previous);
            var slot: transcript_runtime.TranscriptSlot = .{};
            scratch.swapSlot(&slot);
            app.shell.swapSlot(&slot);
            transcript_runtime.TranscriptRuntime.deinitSlot(&slot, app.alloc);
            setResumedArchiveBoundary(app, agent, holds_previous);
            syncTranscriptArchiveAvailable(app, agent);
        }

        fn replayResumedHistoryToSink(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            context_history: []const types.HistoryTurn,
            labels: *HistoricalSessionLabels,
        ) !bool {
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                if (agent.session_persistence.v2) |v2| {
                    const Visitor = struct {
                        app: *App,
                        agent: *AppAgent,
                        sink: @TypeOf(sink),
                        labels: *HistoricalSessionLabels,
                        has_prior_turns: bool = false,

                        pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
                            return replayHistoryToSinkIncremental(self.app, self.agent, self.sink, &.{turn}, &self.has_prior_turns, self.labels);
                        }
                    };
                    var visitor = Visitor{ .app = app, .agent = agent, .sink = sink, .labels = labels };
                    return v2.visitHistorySinceCompaction(app.alloc, &visitor);
                }
            }
            try replayHistoryToSink(app, agent, sink, context_history, labels);
            return false;
        }

        fn replayWithResumeNotice(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            display: *const session_display_metadata.DisplayMetadata,
            notice: ResumeNotice,
            history: []const types.HistoryTurn,
            labels: *HistoricalSessionLabels,
        ) !bool {
            if (display.present) try setCachedSessionTitle(app, agent, display.title);
            if (notice != .fork) try writeResumeNotice(app, sink, display, notice);
            const holds_previous = try replayResumedHistoryToSink(app, agent, sink, history, labels);
            if (notice == .fork) try writeResumeNotice(app, sink, display, notice);
            return holds_previous;
        }

        fn writeResumeNotice(
            app: *App,
            sink: anytype,
            display: *const session_display_metadata.DisplayMetadata,
            notice: ResumeNotice,
        ) !void {
            switch (notice) {
                .session => {
                    const title = try text_utils.dupeTerminalSafeText(app.alloc, display.title);
                    defer app.alloc.free(title);
                    try sink.appendNotice(.{
                        .topic = "session resumed",
                        .tone = .neutral,
                        .body = title,
                    });
                },
                .upgrade => |upgrade| {
                    var body: std.Io.Writer.Allocating = .init(app.alloc);
                    defer body.deinit();
                    try writeUpgradeNoticeBody(&body.writer, upgrade);
                    const owned_body = try body.toOwnedSlice();
                    defer app.alloc.free(owned_body);
                    try sink.appendNotice(.{
                        .topic = "",
                        .tone = .success,
                        .body = owned_body,
                    });
                },
                .fork => |source_id| {
                    const title = try text_utils.dupeTerminalSafeText(app.alloc, display.title);
                    defer app.alloc.free(title);
                    try sink.appendNotice(.{
                        .topic = "session forked",
                        .tone = .neutral,
                        .body = title,
                    });
                    const lines = try app.alloc.print("Resume the original session with:\nfx --resume {s}\n\n", .{source_id});
                    defer app.alloc.free(lines);
                    try sink.appendRaw(lines);
                },
            }
        }

        fn appendHistoryUserTurn(sink: anytype, user: types.UserTurn, has_prior_turns: bool) !void {
            if (std.mem.eql(u8, user.text, session_runtime.resumed_request_prompt)) {
                return sink.appendNotice(session_runtime.resumed_request_notice);
            }
            return sink.appendUserTurn(user, has_prior_turns);
        }

        fn replayHistory(app: *App, agent: *AppAgent, history: []const types.HistoryTurn) !void {
            var sink = LiveHistorySink(App){ .app = app, .agent = agent };
            var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer labels.deinit(app.alloc);
            return replayHistoryToSink(app, agent, &sink, history, &labels);
        }

        fn replayHistoryToSink(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            history: []const types.HistoryTurn,
            labels: *HistoricalSessionLabels,
        ) !void {
            var has_prior_turns = false;
            return replayHistoryToSinkIncremental(app, agent, sink, history, &has_prior_turns, labels);
        }

        fn replayHistoryToSinkIncremental(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            history: []const types.HistoryTurn,
            has_prior_turns: *bool,
            labels: *HistoricalSessionLabels,
        ) !void {
            for (history) |turn| {
                switch (turn) {
                    .compacted_summary => {},
                    .assistant => |entry| {
                        if (promptTime(entry.user, entry.execution.turn_summary)) |at| sink.setCreatedAtMs(at);
                        try appendHistoryUserTurn(sink, entry.user, has_prior_turns.*);
                        has_prior_turns.* = true;
                        try writeExecutionHistoryToSink(app, agent, sink, entry.execution, labels);
                        if (entry.execution.turn_summary) |summary| {
                            sink.setCreatedAtMs(summary.completed_at_ms);
                        }
                        const final_calls = full_transcript_metadata.stepModelCalls(entry.execution.model_calls, entry.execution.tool_steps.len);
                        try writeModelCallNotices(sink, final_calls, .before);
                        if (entry.assistant.len > 0) {
                            try writeAssistantHistoryMarkdownToSink(app, sink, entry.assistant);
                        }
                        try writeModelCallNotices(sink, final_calls, .after);
                        if (entry.execution.turn_summary) |summary| {
                            try sink.appendTurnSummary(summary);
                        }
                    },
                    .interrupted => |entry| {
                        if (promptTime(entry.user, entry.execution.turn_summary)) |at| sink.setCreatedAtMs(at);
                        try appendHistoryUserTurn(sink, entry.user, has_prior_turns.*);
                        has_prior_turns.* = true;
                        try writeExecutionHistoryToSink(app, agent, sink, entry.execution, labels);
                        if (entry.execution.turn_summary) |summary| {
                            sink.setCreatedAtMs(summary.completed_at_ms);
                        }
                        const final_calls = full_transcript_metadata.stepModelCalls(entry.execution.model_calls, entry.execution.tool_steps.len);
                        try writeModelCallNotices(sink, final_calls, .before);
                        if (entry.assistant) |assistant| {
                            if (assistant.len > 0) try writeAssistantHistoryMarkdownToSink(app, sink, assistant);
                        }
                        try writeModelCallNotices(sink, final_calls, .after);
                        var wrote_cancelled_call = false;
                        if (entry.cancelled_command) |presentation| {
                            try writeCancelledCommandPresentation(app, agent, sink, entry.tool_call.?, presentation, labels);
                        } else if (try cancelledCallOf(app, agent, entry)) |call| {
                            wrote_cancelled_call = try writeCancelledCallPresentation(app, agent, sink, call, entry.cancelled_wait, labels);
                        }
                        if (entry.tool_call) |call| {
                            try writeBridgeCallRows(app, sink, entry.execution.bridge_calls, call.id);
                        }
                        switch (interruptedTurnEnd(entry, wrote_cancelled_call)) {
                            .none => {},
                            .cancellation => try sink.appendTurnCancellation(),
                            .notice => try sink.appendNotice(
                                session_runtime.interruptedTurnNotice(entry),
                            ),
                        }
                        if (entry.execution.turn_summary) |summary| {
                            try sink.appendTurnSummary(summary);
                        }
                    },
                }
            }
        }

        pub fn appendHistoryToDetachedProjection(
            app: *App,
            agent: *AppAgent,
            projection: anytype,
            history: []const types.HistoryTurn,
            has_prior_turns: *bool,
        ) !void {
            var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer labels.deinit(app.alloc);
            var sink = DetachedHistorySink(@TypeOf(projection.*)){
                .app = app,
                .projection = projection,
                .labels = &labels,
                .agent = agent,
            };
            return replayHistoryToSinkIncremental(
                app,
                agent,
                &sink,
                history,
                has_prior_turns,
                &labels,
            );
        }

        fn shownHistoricalCall(app: *App, agent: *AppAgent, arena: std.mem.Allocator, call: types.ToolCall) !types.ToolCall {
            return try toolbox.shownBuiltinRun(arena, app.toolAdvertisementSet(agent).registry, call) orelse call;
        }

        pub fn liveMcpToolName(
            app: *App,
            agent: *AppAgent,
            arena: std.mem.Allocator,
            tool_name: []const u8,
            arguments_json: ?[]const u8,
        ) !?types.McpToolName {
            const alias = try toolbox.mcpToolAlias(arena, tool_name, arguments_json) orelse return null;
            if (comptime @hasField(App, "mcp")) {
                if (try app.mcp.toolIdentity(arena, alias)) |identity| {
                    rememberMcpToolName(agent, alias, identity);
                    return .{ .server = identity.server, .tool = identity.tool };
                }
            }
            return recordedMcpToolName(agent, arena, alias);
        }

        fn attachReplayedMcpToolName(app: *App, agent: *AppAgent, sink: anytype, entry_id: u32, alias: []const u8) !void {
            if (comptime !@hasDecl(@TypeOf(sink.*), "attachHistoricalMcpToolName")) return;
            var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const name = try recordedMcpToolNameIn(agent, replaySessionOf(agent, sink), arena, alias) orelse blk: {
                if (comptime !@hasField(App, "mcp")) return;
                const identity = try app.mcp.toolIdentity(arena, alias) orelse return;
                break :blk types.McpToolName{ .server = identity.server, .tool = identity.tool };
            };
            try sink.attachHistoricalMcpToolName(entry_id, name);
        }

        fn replaySessionOf(agent: *AppAgent, sink: anytype) ?*session_adapter.Session {
            if (comptime @hasField(@TypeOf(sink.*), "session")) {
                if (sink.session) |session| return session;
            }
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            return agent.session_persistence.v2;
        }

        fn recordedMcpToolName(agent: *AppAgent, arena: std.mem.Allocator, alias: []const u8) !?types.McpToolName {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            return recordedMcpToolNameIn(agent, agent.session_persistence.v2, arena, alias);
        }

        fn recordedMcpToolNameIn(agent: *AppAgent, replayed: ?*session_adapter.Session, arena: std.mem.Allocator, alias: []const u8) !?types.McpToolName {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            const session = replayed orelse return null;
            const identity = try agent.session_persistence.tool_identities.lookup(std.heap.c_allocator, arena, session, alias) orelse return null;
            return .{ .server = identity.server, .tool = identity.tool };
        }

        fn rememberMcpToolName(agent: *AppAgent, alias: []const u8, identity: anytype) void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const session = agent.session_persistence.v2 orelse return;
            agent.session_persistence.tool_identities.remember(std.heap.c_allocator, session, alias, identity) catch |err| {
                debug_trace.logf("session", "MCP tool identity not recorded for resume tool={s} err={s}", .{ alias, @errorName(err) });
            };
        }

        fn writeCancelledCommandPresentation(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            model_call: types.ToolCall,
            presentation: types.CancelledCommandPresentation,
            labels: *HistoricalSessionLabels,
        ) !void {
            var action_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(action_arena);
            const call = try shownHistoricalCall(app, agent, action_arena.allocator(), model_call);
            const action = try app.describeToolActionDeniedWithAdvertised(
                agent,
                action_arena.allocator(),
                call,
                historicalSessionTarget(action_arena.allocator(), app.toolAdvertisementSet(agent).registry, labels, call),
                "Cancelled",
                &.{},
            );
            const entry_id = try writeCompletedToolStatus(sink, .cancelled, action);
            const replayed_output = try writeCommandReplay(
                app,
                agent,
                sink,
                presentation.output_replay,
                call.id,
            );
            try sink.attachHistoricalCancelledCommandDetail(
                entry_id,
                call,
                presentation.command_artifact_handle,
                replayed_output,
            );
        }

        fn cancelledCallOf(app: *App, agent: *AppAgent, entry: types.InterruptedHistoryTurn) !?types.ToolCall {
            if (entry.cancelled_command != null) return null;
            if (entry.terminal_reason != .cancelled or entry.cancellation_origin != .turn) return null;
            const call = entry.tool_call orelse return null;
            var shown_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer shown_arena.deinit();
            const shown = try shownHistoricalCall(app, agent, shown_arena.allocator(), call);
            return switch (app.historicalToolActivityKind(agent, shown)) {
                .command, .ask => null,
                else => call,
            };
        }

        fn writeCancelledCallPresentation(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            model_call: types.ToolCall,
            cancelled_wait: ?types.CancelledWaitPresentation,
            labels: *HistoricalSessionLabels,
        ) !bool {
            var action_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(action_arena);
            const arena = action_arena.allocator();
            const call = try shownHistoricalCall(app, agent, arena, model_call);
            const target = if (cancelled_wait) |wait|
                wait.waited_for
            else
                historicalSessionTarget(arena, app.toolAdvertisementSet(agent).registry, labels, call) orelse
                    try tool_presentation.readToolResultDisplayTarget(
                        arena,
                        app.toolAdvertisementSet(agent).registry,
                        call,
                        &labels.saved_output_sources,
                    );
            const label = "Cancelled";
            const action = try app.describeToolActionDeniedWithAdvertised(agent, arena, call, target, label, &.{});
            if (std.mem.eql(u8, std.mem.trim(u8, action, " "), label)) return false;
            const entry_id = try writeCompletedToolStatus(sink, .cancelled, action);
            try sink.attachHistoricalCancelledCallDetail(entry_id, call);
            if (try toolbox.mcpToolAlias(arena, call.name, call.arguments_json)) |alias| {
                try attachReplayedMcpToolName(app, agent, sink, entry_id, alias);
            }
            return true;
        }

        fn writeExecutionHistory(app: *App, agent: *AppAgent, execution: types.ExecutionMemory) !void {
            var sink = LiveHistorySink(App){ .app = app, .agent = agent };
            var labels = HistoricalSessionLabels{ .workspace_root = app.workspace_root };
            defer labels.deinit(app.alloc);
            return writeExecutionHistoryToSink(app, agent, &sink, execution, &labels);
        }

        fn writeExecutionHistoryToSink(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            execution: types.ExecutionMemory,
            labels: *HistoricalSessionLabels,
        ) !void {
            var steering_index: usize = 0;
            for (execution.tool_steps, 0..) |step, step_index| {
                try writePersistedSteeringAtBoundary(
                    app,
                    sink,
                    execution.steering,
                    &steering_index,
                    step_index,
                );
                const calls = full_transcript_metadata.stepModelCalls(execution.model_calls, step_index);
                try writeModelCallNotices(sink, calls, .before);
                if (step.assistant) |assistant| {
                    if (assistant.len > 0) try writeAssistantHistoryMarkdownToSink(app, sink, assistant);
                }
                try writeModelCallNotices(sink, calls, .after);

                for (step.tool_calls) |call| {
                    if (findPersistedToolResult(step.tool_results, call.id)) |result| {
                        try writeCompletedToolResult(app, agent, sink, call, result, labels);
                        try writeBridgeCallRows(app, sink, execution.bridge_calls, call.id);
                        try writePermissionFeedback(sink, result.permission_feedback);
                    } else {
                        var shown_arena = std.heap.ArenaAllocator.init(app.alloc);
                        defer shown_arena.deinit();
                        try writeUnreportedToolStatus(app, sink, try shownHistoricalCall(app, agent, shown_arena.allocator(), call));
                        try writeBridgeCallRows(app, sink, execution.bridge_calls, call.id);
                    }
                }

                for (step.tool_results) |result| {
                    if (!hasPersistedToolCall(step.tool_calls, result.tool_call_id)) {
                        try writeUnpairedToolResult(app, sink, result);
                        try writePermissionFeedback(sink, result.permission_feedback);
                    }
                }
            }
            while (steering_index < execution.steering.len) : (steering_index += 1) {
                const steering = execution.steering[steering_index];
                if (steering.assistant_prefix) |prefix| {
                    if (prefix.len > 0) try writeAssistantHistoryMarkdownToSink(app, sink, prefix);
                }
                if (steering.text.len == 0 or isRecoveryPrompt(steering.text)) continue;
                try writeSavedSteering(sink, steering.text);
            }
        }

        fn promptTime(user: types.UserTurn, summary: ?types.TurnSummary) ?i64 {
            if (user.sent_at_ms > 0) return user.sent_at_ms;
            const value = summary orelse return null;
            return value.started_at_ms;
        }

        fn writeModelCallNotices(sink: anytype, calls: full_transcript_metadata.StepCalls, part: enum { before, after }) !void {
            const records = if (part == .before) calls.before else calls.after;
            const first = if (part == .before) 0 else calls.before.len;
            for (records, first..) |saved, index| {
                var record = saved;
                if (record.next_try == null) {
                    record.next_try = full_transcript_metadata.savedNextTry(calls.all, index);
                    record.retry_cause = full_transcript_metadata.savedRetryCause(calls.all, index);
                }
                var body: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
                defer body.deinit();
                try full_transcript_metadata.writeModelCallText(&body.writer, record);
                sink.setCreatedAtMs(record.at_ms);
                try sink.appendNotice(.{
                    .topic = full_transcript_metadata.model_call_topic,
                    .tone = full_transcript_metadata.modelCallTone(record),
                    .body = body.written(),
                    .visibility = .full_only,
                });
            }
        }

        fn isRecoveryPrompt(text: []const u8) bool {
            if (recovery_prompt.fromSaved(text) == null) return false;
            debug_trace.logf("session", "replay skipped a recovery prompt bytes={d}", .{text.len});
            return true;
        }

        fn savedSteeringTurn(text: []u8) types.UserTurn {
            if (agent_frame.isFrame(text)) return .{ .text = text, .author = .child };
            if (runtime_execution_memory.parentSteeringText(text)) |own| {
                return .{ .text = text[text.len - own.len ..], .author = .user };
            }
            return .{ .text = text, .author = .user };
        }

        fn writeSavedSteering(sink: anytype, text: []u8) !void {
            if (std.mem.eql(u8, text, continuation.resume_notice)) {
                return sink.appendNotice(session_runtime.resumed_request_notice);
            }
            return sink.appendUserTurn(savedSteeringTurn(text), true);
        }

        fn writePersistedSteeringAtBoundary(
            app: *App,
            sink: anytype,
            steering: []const types.PersistedSteering,
            index: *usize,
            tool_step_count: usize,
        ) !void {
            while (index.* < steering.len and
                steering[index.*].after_tool_step_count == tool_step_count)
            {
                const item = steering[index.*];
                if (item.assistant_prefix) |prefix| {
                    if (prefix.len > 0) try writeAssistantHistoryMarkdownToSink(app, sink, prefix);
                }
                if (item.text.len > 0 and !isRecoveryPrompt(item.text)) {
                    try writeSavedSteering(sink, item.text);
                }
                index.* += 1;
            }
        }

        fn writePermissionFeedback(sink: anytype, feedback: []const []const u8) !void {
            for (feedback) |text| {
                if (text.len == 0) continue;
                try sink.appendUserTurn(.{
                    .text = @constCast(text),
                }, true);
            }
        }

        fn findPersistedToolResult(
            results: []const types.PersistedToolResult,
            tool_call_id: []const u8,
        ) ?types.PersistedToolResult {
            for (results) |result| {
                if (std.mem.eql(u8, result.tool_call_id, tool_call_id)) return result;
            }
            return null;
        }

        fn hasPersistedToolCall(
            calls: []const types.ToolCall,
            tool_call_id: []const u8,
        ) bool {
            for (calls) |call| {
                if (std.mem.eql(u8, call.id, tool_call_id)) return true;
            }
            return false;
        }

        fn writeCompletedToolResult(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            model_call: types.ToolCall,
            result: types.PersistedToolResult,
            labels: *HistoricalSessionLabels,
        ) !void {
            try labels.saved_output_sources.record(
                app.alloc,
                app.toolAdvertisementSet(agent).registry,
                labels.workspace_root,
                model_call,
                result,
            );
            var shown_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer shown_arena.deinit();
            const call = try shownHistoricalCall(app, agent, shown_arena.allocator(), model_call);
            if (try writeAnsweredQuestionResult(app, sink, call, result)) return;
            if (try writeCommittedFilePresentation(app, agent, sink, call, result)) return;

            const is_command = try captured_command.isToolCall(
                app.alloc,
                call.name,
                call.arguments_json,
            );
            const context_deferred = types.isContextDeferredToolResult(result);
            const deferred = types.isDeferredToolResult(result);
            const permission_denial_reason = tool_result_errors.toolPermissionDenialReason(result.output);

            var action_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(action_arena);
            const action_target = historicalSessionTarget(action_arena.allocator(), app.toolAdvertisementSet(agent).registry, labels, call) orelse
                try tool_presentation.readToolResultDisplayTarget(
                    action_arena.allocator(),
                    app.toolAdvertisementSet(agent).registry,
                    call,
                    &labels.saved_output_sources,
                );
            const command_decision = if (is_command)
                try tool_presentation.commandOutcomeDecision(
                    action_arena.allocator(),
                    result.command_process_presentation,
                )
            else
                null;
            const terminal_action_decision = if (std.mem.eql(u8, call.name, "terminal"))
                try tool_presentation.terminalActionOutcomeDecision(
                    action_arena.allocator(),
                    result.terminal_action_presentation,
                )
            else
                null;
            const outcome_decision = command_decision orelse terminal_action_decision orelse
                try tool_presentation.runningCommandDecision(call, result.output);
            const formatted_action_base = if (deferred)
                try app.describeToolActionDeniedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    if (context_deferred)
                        types.context_deferred_tool_status_label
                    else
                        types.deferred_tool_result_output,
                    &.{},
                )
            else if (permission_denial_reason) |reason|
                try app.describeToolActionDeniedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    tool_admission.permissionDeniedStatusLabel(reason),
                    &.{},
                )
            else if (outcome_decision) |decision|
                try app.describeToolActionDeniedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    decision.label,
                    &.{},
                )
            else if (try tooling_presentation.subagentStatusLine(action_arena.allocator(), call, result.output)) |line|
                line
            else if (result.status == .success)
                try app.describeToolActionCompletedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    &.{},
                )
            else
                try app.describeToolActionDeniedWithAdvertised(
                    agent,
                    action_arena.allocator(),
                    call,
                    action_target,
                    try tooling_presentation.subagentFailureLabel(call, result.output),
                    &.{},
                );
            const action_detail = if (outcome_decision) |decision|
                decision.detail
            else if (!deferred and permission_denial_reason == null and result.status == .failure and
                try toolbox.mcpToolAlias(action_arena.allocator(), call.name, call.arguments_json) != null)
                try tool_presentation.mcpFailureCause(action_arena.allocator(), result.display_output orelse result.output)
            else
                null;
            const formatted_action = if (action_detail) |detail|
                try action_arena.allocator().print(
                    "{s}: {s}",
                    .{ formatted_action_base, detail },
                )
            else
                formatted_action_base;
            const action = try app.alloc.dupe(u8, formatted_action);
            defer app.alloc.free(action);

            const outcome: types.ToolOutcomeKind = if (context_deferred)
                .deferred
            else if (deferred or permission_denial_reason != null)
                .denied
            else if (outcome_decision) |decision|
                decision.outcome
            else if (result.status == .success)
                .completed
            else
                .failed;
            if (outcome == .completed and (is_command or std.mem.eql(u8, call.name, "shell"))) {
                try recordHistoricalSessionLabel(app, labels, call, result);
            }
            const entry_id = try writeCompletedToolStatus(
                sink,
                outcome,
                action,
            );
            if (!is_command or deferred or permission_denial_reason != null) {
                try sink.attachHistoricalToolDetail(entry_id, call, result);
                if (try toolbox.mcpToolAlias(action_arena.allocator(), call.name, call.arguments_json)) |alias| {
                    try attachReplayedMcpToolName(app, agent, sink, entry_id, alias);
                }
                return;
            }
            if (!sink.materializeCommandReplay()) {
                try sink.attachHistoricalToolDetail(entry_id, call, result);
                return;
            }
            const wrote_command_output =
                try writeCommandReplay(
                    app,
                    agent,
                    sink,
                    result.command_output_replay,
                    result.tool_call_id,
                ) or
                try writeStoredCommandOutput(app, agent, sink, result) or
                try writeSavedCommandOutput(sink, result.output);
            if (wrote_command_output) {
                try sink.attachHistoricalToolDetailAfterCommandOutput(
                    entry_id,
                    call,
                    result,
                );
            } else {
                try sink.attachHistoricalToolDetail(entry_id, call, result);
            }
            if (wrote_command_output) {
                sink.attachHistoricalCommandOutput(entry_id);
                return;
            }

            debug_trace.logf(
                "session",
                "resume command replay fell back to raw result call_id={s}",
                .{result.tool_call_id},
            );
            try writeReplayResultFallback(sink, result.output);
        }

        fn writeCommandReplay(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            replay_value: ?types.CommandOutputReplay,
            call_id: []const u8,
        ) !bool {
            const replay = replay_value orelse return false;
            const descriptor = switch (replay) {
                .available => |value| value,
                .unavailable => {
                    debug_trace.logf(
                        "session",
                        "resume command replay unavailable call_id={s}",
                        .{call_id},
                    );
                    return false;
                },
            };
            if (agent.session_persistence.v2 == null) return false;
            const capability = activeChildCapability(agent) catch |err| {
                debug_trace.logf(
                    "session",
                    "resume command replay capability unavailable handle_bytes={d} err={s}",
                    .{ descriptor.handle.len, @errorName(err) },
                );
                return false;
            };
            if (!validateCommandReplay(app.alloc, capability, descriptor)) {
                debug_trace.logf(
                    "session",
                    "resume command replay invalid handle_bytes={d}",
                    .{descriptor.handle.len},
                );
                return false;
            }

            var reader = command_replay_store.Reader.open(
                app.alloc,
                capability,
                descriptor,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "resume command replay reopen failed handle_bytes={d} err={s}",
                    .{ descriptor.handle.len, @errorName(err) },
                );
                return false;
            };
            defer reader.deinit();
            var wrote = false;
            while (try reader.next(app.alloc)) |frame| {
                defer app.alloc.free(frame.payload);
                try sink.appendCommandOutput(frame.stream, frame.payload);
                wrote = true;
            }
            if (wrote) try sink.finishCommandOutput();
            return wrote;
        }

        fn validateCommandReplay(
            alloc: Allocator,
            capability: *session_child_store.SessionChildCapability,
            descriptor: types.CommandOutputReplayDescriptor,
        ) bool {
            var reader = command_replay_store.Reader.open(
                alloc,
                capability,
                descriptor,
            ) catch return false;
            defer reader.deinit();
            while (reader.nextByte() catch return false) |_| {}
            return true;
        }

        pub fn materializeDeferredDiff(
            app: *App,
            agent: *AppAgent,
            entry: *diff.DiffEntry,
            styles: diff.FormatStyles,
        ) void {
            const deferred = entry.deferred orelse return;
            entry.deferred = null;
            defer deferred.deinit(std.heap.c_allocator);
            const capability = childCapability(agent) orelse {
                debug_trace.logf(
                    "session",
                    "event=diff_content_unavailable call_id={s} reason=no_session",
                    .{deferred.call_id},
                );
                return;
            };
            var pack = result_store.loadDiffContentManaged(
                app.alloc,
                capability,
                deferred.call_id,
                deferred.content_handle,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "event=diff_content_unavailable call_id={s} err={s}; preview only",
                    .{ deferred.call_id, @errorName(err) },
                );
                return;
            };
            defer pack.deinit(app.alloc);
            const after = pack.after_content orelse return;
            entry.full = diff.formatFileChangeFullDiff(
                std.heap.c_allocator,
                pack.previous_content,
                .{ .after_content = after, .lifecycle_id = deferred.lifecycle_id },
                styles,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "event=diff_content_unavailable call_id={s} err={s}; preview only",
                    .{ deferred.call_id, @errorName(err) },
                );
                return;
            };
            debug_trace.logf(
                "session",
                "event=diff_content_loaded call_id={s} previous_bytes={d} after_bytes={d}",
                .{
                    deferred.call_id,
                    if (pack.previous_content) |content| content.len else 0,
                    after.len,
                },
            );
        }

        fn writeCommittedFilePresentation(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            call: types.ToolCall,
            result: types.PersistedToolResult,
        ) !bool {
            const presentation = result.committed_file_presentation orelse return false;
            if (!showsCommittedFilePresentation(call, result) or
                !@hasDecl(App, "preparePersistedFileDiff") or
                !@hasDecl(App, "registerAndEmitDiffBlock")) return false;

            var deferred: ?diff.DeferredFullDiff = null;
            if (presentation.content_handle) |handle| {
                if (presentation.lifecycle_id) |lifecycle_id| {
                    if (presentation.previous_content == null or presentation.after_content == null) {
                        deferred = try diff.DeferredFullDiff.clone(
                            std.heap.c_allocator,
                            result.tool_call_id,
                            handle,
                            lifecycle_id,
                        );
                    }
                }
            }

            var payload = app.preparePersistedFileDiff(presentation) catch |err| {
                if (deferred) |value| value.deinit(std.heap.c_allocator);
                debug_trace.logf(
                    "session",
                    "resume committed file presentation unavailable call_id={s} err={s}",
                    .{ result.tool_call_id, @errorName(err) },
                );
                return false;
            };
            payload.deferred = deferred;
            var owns_payload = true;
            errdefer if (owns_payload) diff.freeDiffEntryPayload(std.heap.c_allocator, payload);

            var action_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(action_arena);
            const base = try app.describeToolActionCompletedWithAdvertised(
                agent,
                action_arena.allocator(),
                call,
                presentation.path,
                &.{},
            );
            const action = try tool_presentation.formatToolStatusWithStats(
                action_arena.allocator(),
                base,
                presentation.additions,
                presentation.deletions,
                .{
                    .added = ui_render.diff_added_marker_style,
                    .removed = ui_render.diff_removed_marker_style,
                },
            );
            const entry_id = try writeCompletedToolStatus(sink, .completed, action);
            try sink.appendDiff(payload);
            owns_payload = false;

            if (presentation.lifecycle_id) |lifecycle_id| {
                try sink.attachHistoricalToolDetailWithLifecycle(
                    entry_id,
                    call,
                    result,
                    lifecycle_id,
                );
                return true;
            }
            try sink.attachHistoricalToolDetail(entry_id, call, result);
            return true;
        }

        fn writeAnsweredQuestionResult(
            app: *App,
            sink: anytype,
            call: types.ToolCall,
            result: types.PersistedToolResult,
        ) !bool {
            if (result.status != .success or
                !std.mem.eql(u8, call.name, "ask_user_question") or
                !@hasDecl(App, "writeHistoricalQuestionResolution")) return false;

            var answer_arena = std.heap.ArenaAllocator.init(app.alloc);
            defer mem_utils.deinit_arena(answer_arena);
            const answers = (try question_answer.decodeJson(
                answer_arena.allocator(),
                result.output,
            )) orelse return false;

            const entry_id = try sink.appendQuestionResolution(answers);
            try sink.attachHistoricalToolDetail(entry_id, call, result);
            return true;
        }

        fn writeStoredCommandOutput(
            app: *App,
            agent: *AppAgent,
            sink: anytype,
            result: types.PersistedToolResult,
        ) !bool {
            const handle = result.output_handle orelse return false;
            if (agent.session_persistence.v2 == null) return false;
            const capability = activeChildCapability(agent) catch |err| {
                debug_trace.logf(
                    "session",
                    "resume command replay could not open result handle={s} err={s}",
                    .{ handle, @errorName(err) },
                );
                return false;
            };
            const output = result_store.readForReplayManaged(
                app.alloc,
                capability,
                handle,
                result.stored_output_bytes,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "resume command replay could not read result handle={s} err={s}",
                    .{ handle, @errorName(err) },
                );
                return false;
            };
            defer app.alloc.free(output);
            return writeSavedCommandOutput(sink, output);
        }

        fn writeUnreportedToolStatus(
            app: *App,
            sink: anytype,
            call: types.ToolCall,
        ) !void {
            const status = try app.alloc.print(
                "● Tool completion was not reported: {s}",
                .{call.name},
            );
            defer app.alloc.free(status);
            const entry_id = try writeCompletedToolStatus(sink, .failed, status);
            try sink.attachHistoricalToolCallWithoutResult(entry_id, call);
        }

        fn writeUnpairedToolResult(
            app: *App,
            sink: anytype,
            result: types.PersistedToolResult,
        ) !void {
            const status = try app.alloc.print(
                "● {s} tool result: {s}",
                .{ @tagName(result.status), result.tool_name },
            );
            defer app.alloc.free(status);
            _ = try writeCompletedToolStatus(sink, switch (result.status) {
                .success => .completed,
                .failure => .failed,
            }, status);
            try writeReplayResultFallback(sink, result.output);
        }

        fn writeCompletedToolStatus(
            sink: anytype,
            kind: types.ToolOutcomeKind,
            status: []const u8,
        ) !u32 {
            return sink.appendToolStatus(kind, status);
        }

        fn writeBridgeCallRows(
            app: *App,
            sink: anytype,
            records: []const types.BridgeCallRecord,
            call_id: []const u8,
        ) !void {
            for (records) |record| {
                if (!std.mem.eql(u8, record.call_id, call_id)) continue;
                const status = try tooling_presentation.bridgeCallRowSummary(app.alloc, record.tool, record.outcome);
                defer app.alloc.free(status);
                const kind = record.outcome.toolOutcome();
                const entry_id = try writeCompletedToolStatus(sink, kind, status);
                try sink.attachHistoricalBridgeCall(entry_id, record.tool, kind);
                if (comptime @hasField(@TypeOf(sink.*), "agent")) if (sink.agent) |agent| {
                    try attachReplayedMcpToolName(app, agent, sink, entry_id, record.tool);
                };
            }
        }

        fn writeSavedCommandOutput(sink: anytype, output: []const u8) !bool {
            var wrote = false;
            wrote = try writeCommandEnvelope(sink, output, "<stdout>\n", "\n</stdout>", .stdout) or wrote;
            wrote = try writeCommandEnvelope(sink, output, "<stderr>\n", "\n</stderr>", .stderr) or wrote;
            if (wrote) try sink.finishCommandOutput();
            return wrote;
        }

        fn writeCommandEnvelope(
            sink: anytype,
            output: []const u8,
            open: []const u8,
            close: []const u8,
            stream: command_output_content.Stream,
        ) !bool {
            const text = envelopeBody(output, open, close) orelse return false;
            if (text.len == 0) return false;
            var remaining = text;
            while (std.mem.findScalar(u8, remaining, '\n')) |newline_index| {
                try sink.appendCommandOutput(stream, remaining[0 .. newline_index + 1]);
                remaining = remaining[newline_index + 1 ..];
            }
            if (remaining.len > 0) try sink.appendCommandOutput(stream, remaining);
            return true;
        }

        fn envelopeBody(output: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
            const start = std.mem.find(u8, output, open) orelse return null;
            const body = output[start + open.len ..];
            const end = std.mem.find(u8, body, close) orelse return null;
            return body[0..end];
        }

        fn writeReplayResultFallback(sink: anytype, output: []const u8) !void {
            if (output.len == 0) return;
            try sink.appendRaw(output);
            if (!std.mem.endsWith(u8, output, "\n")) try sink.appendRaw("\n");
        }

        fn AssistantHistoryMarkdownReplay(comptime Sink: type) type {
            return struct {
                sink: *Sink,

                const Self = @This();

                fn flushText(self: *Self, out: *std.ArrayList(u8)) !void {
                    if (out.items.len == 0) return;
                    try self.sink.appendAssistantText(out.items);
                    out.clearRetainingCapacity();
                }

                fn deliverTable(
                    raw: *anyopaque,
                    table: assistant_presentation.TablePayload,
                    out: *std.ArrayList(u8),
                ) anyerror!void {
                    const self: *Self = @ptrCast(@alignCast(raw));
                    try self.flushText(out);
                    try self.sink.appendAssistantTable(table);
                }

                fn deliverCodeBlock(
                    raw: *anyopaque,
                    block: assistant_presentation.CodeBlockPayload,
                    out: *std.ArrayList(u8),
                ) anyerror!void {
                    const self: *Self = @ptrCast(@alignCast(raw));
                    try self.flushText(out);
                    try self.sink.appendAssistantCodeBlock(block);
                }

                fn deliverThematicRule(
                    raw: *anyopaque,
                    out: *std.ArrayList(u8),
                ) anyerror!void {
                    const self: *Self = @ptrCast(@alignCast(raw));
                    try self.flushText(out);
                    try self.sink.appendAssistantThematicRule();
                }
            };
        }

        fn writeAssistantHistoryMarkdown(app: *App, text: []const u8) !void {
            var sink = LiveHistorySink(App){ .app = app };
            return writeAssistantHistoryMarkdownToSink(app, &sink, text);
        }

        fn writeAssistantHistoryMarkdownToSink(
            app: *App,
            sink: anytype,
            text: []const u8,
        ) !void {
            var processor = assistant_presentation.MarkdownProcessor{};
            defer processor.deinit(app.alloc);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            const Sink = @TypeOf(sink.*);
            const Replay = AssistantHistoryMarkdownReplay(Sink);
            var replay = Replay{ .sink = sink };
            var table_completion = assistant_presentation.TableCompletion{
                .ctx = &replay,
                .deliver = Replay.deliverTable,
            };
            var code_completion = assistant_presentation.CodeBlockCompletion{
                .ctx = &replay,
                .deliver = Replay.deliverCodeBlock,
            };
            var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
                .ctx = &replay,
                .deliver = Replay.deliverThematicRule,
            };
            const completions = assistant_presentation.MarkdownCompletions{
                .table = &table_completion,
                .code = &code_completion,
                .thematic_rule = &thematic_rule_completion,
            };

            try processor.pushWithCompletions(app.alloc, text, &out, completions);
            try processor.flushWithCompletions(app.alloc, &out, completions);
            try replay.flushText(&out);
            try sink.appendAssistantText("\n");
        }

        fn endHookedSession(app: *App, agent: *AppAgent) void {
            if (comptime !host_target.is_wasm and @hasField(App, "user_hooks")) {
                if (agent.session_persistence.v2) |v2| {
                    const exiting = if (comptime @hasField(App, "should_exit")) app.should_exit else false;
                    if (app.user_hooks) |*rt| rt.endSession(v2.id(), if (exiting) "exit" else "other");
                }
            }
        }

        fn closeWritableSession(app: *App, agent: *AppAgent) void {
            endHookedSession(app, agent);
            agent.session_persistence.resume_handoff_intent = .none;
            _ = closeWritableSessionWithResumeHandoff(app, agent);
        }

        fn closeWritableSessionWithResumeHandoff(app: *App, agent: *AppAgent) ?ResumeHandoff {
            clearAcceptedInputHooks(agent);
            const handoff_intent = agent.session_persistence.resume_handoff_intent;
            agent.session_persistence.resume_handoff_intent = .none;
            agent.session_persistence.resumed_archive_boundary = null;
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            agent.session_persistence.degraded_warning_emitted = false;
            discardAnyPendingCancelledCommand(app, agent, "writable_session_close");
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                agent.session_persistence.pending_input_restore.onSessionClosed();
            }
            if (agent.session_persistence.v2) |v2| return closeV2Session(app, agent, v2, handoff_intent);
            return null;
        }

        fn closeV2Session(app: *App, agent: *AppAgent, v2: *session_adapter.Session, handoff_intent: ResumeHandoffIntent) ?ResumeHandoff {
            const create_handoff = shouldCreateResumeHandoff(.{
                .intent = handoff_intent,
                .has_writable_session = true,
                .is_pristine = !v2.saved(),
            });
            const handoff: ?ResumeHandoff = if (create_handoff) blk: {
                const session_id = app.alloc.dupe(u8, v2.id()) catch |err| {
                    debug_trace.logf("session", "resume handoff unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                    break :blk null;
                };
                break :blk .{ .session_id = session_id };
            } else null;
            if (comptime @hasDecl(@TypeOf(agent.session), "clearWebFetchArtifacts")) {
                agent.session.clearWebFetchArtifacts();
            }
            disableSubagentHost(app, agent);
            v2.close();
            agent.session_persistence.v2 = null;
            return handoff;
        }

        fn enableSubagentHostV2(app: *App, agent: *AppAgent, v2: *session_adapter.Session) void {
            disableSubagentHost(app, agent);
            const children = app.alloc.create(subagent_child_state.V2Children) catch |err| {
                debug_trace.logf("session", "interactive subagent host unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                return;
            };
            children.* = subagent_child_state.V2Children.init(app.alloc, v2, app.workspace_root);
            agent.session_persistence.subagent_host = subagent_tool_host.Runtime.create(
                app.alloc,
                children,
                subagentAuthorityResolver(app),
                if (comptime @hasDecl(App, "runSubagentChild"))
                    .{
                        .context = app,
                        .bind_fn = App.bindSubagentWorker,
                        .run_fn = App.runSubagentChild,
                        .restart_waits_fn = if (comptime runtime_profile.allows(App, .auto_upgrade) and @hasDecl(App, "subagentRestartWaits")) App.subagentRestartWaits else null,
                    }
                else
                    .{},
            ) catch |err| {
                debug_trace.logf("session", "interactive subagent host unavailable session={s} err={s}", .{ v2.id(), @errorName(err) });
                children.deinit();
                app.alloc.destroy(children);
                return;
            };
            agent.session_persistence.v2_children = children;
            bindToolboxBehind(app, agent.session_persistence.subagent_host.?);
            if (comptime @hasDecl(App, "postSubagentReport")) {
                const host = agent.session_persistence.subagent_host.?;
                host.report_sink = .{ .context = app, .post_fn = App.postSubagentReport, .mail_waiting_fn = App.subagentMailWaiting };
                host.owner_has_parent = agent.role == .subagent;
                host.authority_resolver.children_nest = agent.role != .subagent;
                if (comptime runtime_profile.allows(App, .auto_upgrade)) {
                    host.continueYieldedWorks();
                }
                host.resumeReports(v2);
            }
        }

        fn subagentAuthorityResolver(app: *App) subagent_authority.HostResolver {
            return .{
                .context = app,
                .resolve_fn = resolveSubagentAuthority,
                .child_permission_mode_fn = subagentOwnPermissionMode,
                .parent_permission_mode_fn = subagentParentPermissionMode,
                .base_fn = resolveSubagentBase,
            };
        }

        fn subagentParentPermissionMode(raw: ?*anyopaque, alloc: Allocator, parent_id: []const u8) ?types.PermissionMode {
            const app: *App = @ptrCast(@alignCast(raw.?));
            if (parentResolverOf(app, parent_id)) |parent| return parent.currentMode(alloc, parent_id) catch |err| {
                debug_trace.logf("subagent", "parent permission mode unavailable parent={s} err={s}; using ask", .{ parent_id, @errorName(err) });
                return .ask;
            };
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
            defer if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
            };
            const instance = instanceWithSession(app, parent_id) orelse return null;
            return app_permission_runtime.Runtime(App).modeOf(app, instance);
        }

        fn resolveSubagentBase(
            raw: ?*anyopaque,
            alloc: Allocator,
            root_id: []const u8,
        ) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            const app: *App = @ptrCast(@alignCast(raw.?));
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
            defer if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
            };
            const integrations = if (comptime @hasDecl(App, "snapshotMcpToolNames"))
                try app.snapshotMcpToolNames(alloc)
            else
                try alloc.alloc([]u8, 0);
            defer {
                for (integrations) |name| alloc.free(name);
                alloc.free(integrations);
            }
            const rules: types.PermissionRuleSet = if (comptime @hasField(App, "permission_engine")) app.permission_engine.rules else .{};
            var mcp_view: ?mcp_access.View = if (comptime @hasDecl(App, "snapshotMcpAccessView"))
                try app.snapshotMcpAccessView(alloc, root_id, root_id)
            else
                null;
            defer if (mcp_view) |*view| view.deinit(alloc);
            return subagent_tool_host.captureHostAuthorityWithMcpView(
                alloc,
                .{
                    .tool_set = if (comptime @hasDecl(App, "baseToolSet")) app.baseToolSet() else app.toolAdvertisementSet(&app.main_agent),
                    .mode = .full,
                },
                integrations,
                rules,
                &.{},
                .{},
                if (mcp_view) |*view| view else null,
            );
        }

        fn subagentOwnPermissionMode(raw: ?*anyopaque, child_id: []const u8) ?types.PermissionMode {
            if (comptime !@hasField(App, "child_agents")) return null;
            const app: *App = @ptrCast(@alignCast(raw.?));
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent) continue;
                if (std.mem.eql(u8, child.id, child_id)) return child.agent.permission_mode;
            }
            return null;
        }

        fn parentResolverOf(app: *App, root_id: []const u8) ?*subagent_authority.Resolver {
            if (comptime !@hasField(App, "child_agents")) return null;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (app.child_agents.items) |child| {
                if (!std.mem.eql(u8, child.id, root_id)) continue;
                const host = child.parent_host orelse return null;
                return host.authorityResolver();
            }
            return null;
        }

        fn instanceWithSession(app: *App, root_id: []const u8) ?*AppAgent {
            if (app.main_agent.session_persistence.v2) |v2| if (std.mem.eql(u8, v2.id(), root_id)) return &app.main_agent;
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.role != .instance) continue;
                    const v2 = child.agent.session_persistence.v2 orelse continue;
                    if (std.mem.eql(u8, v2.id(), root_id)) return &child.agent;
                }
            }
            return null;
        }

        fn subagentRootAuthority(
            alloc: Allocator,
            parent: *subagent_authority.Resolver,
            root_id: []const u8,
        ) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            var snapshot = parent.resolveForUser(alloc, root_id, .ask) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.HostAuthorityUnavailable,
            };
            defer snapshot.deinit(alloc);
            return try subagent_authority.HostAuthority.captureWithPermissionStateAndMcpView(
                alloc,
                snapshot.tools,
                snapshot.integrations,
                snapshot.rules,
                snapshot.grants,
                snapshot.permission_state,
                if (snapshot.mcp_view) |*view| view else null,
            );
        }

        fn resolveSubagentAuthority(
            raw: ?*anyopaque,
            alloc: Allocator,
            root_id: []const u8,
        ) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
            const app: *App = @ptrCast(@alignCast(raw.?));
            if (parentResolverOf(app, root_id)) |parent| return subagentRootAuthority(alloc, parent, root_id);
            if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
            defer if (comptime @hasField(@TypeOf(app.permission_state), "authority_mutex")) {
                app.permission_state.authority_mutex.unlock(io_mod.getIo());
            };
            const instance = instanceWithSession(app, root_id) orelse return error.HostAuthorityUnavailable;
            const integrations = if (comptime @hasDecl(App, "snapshotMcpToolNames"))
                try app.snapshotMcpToolNames(alloc)
            else
                try alloc.alloc([]u8, 0);
            defer {
                for (integrations) |name| alloc.free(name);
                alloc.free(integrations);
            }
            var mcp_view: ?mcp_access.View = if (comptime @hasDecl(App, "snapshotMcpAccessView"))
                try app.snapshotMcpAccessView(alloc, root_id, root_id)
            else
                null;
            defer if (mcp_view) |*view| view.deinit(alloc);
            var permission_state = instance.session.snapshotPermissionState(alloc) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.HostAuthorityUnavailable,
            };
            defer permission_state.deinit(alloc);
            var authority = try subagent_tool_host.captureHostAuthorityWithMcpView(
                alloc,
                .{
                    .tool_set = app.toolAdvertisementSet(instance),
                    .mode = .full,
                },
                integrations,
                if (comptime @hasField(App, "permission_engine")) app.permission_engine.rules else .{},
                if (comptime @hasField(App, "permission_engine")) app_permission_runtime.Runtime(App).grantsLocked(app, instance) else &.{},
                permission_state,
                if (mcp_view) |*view| view else null,
            );
            errdefer authority.deinit(alloc);
            if (comptime agents.hasAgentField(App, "profile")) {
                try subagent_authority.narrowHostToMcpServers(alloc, &authority, &instance.profile.profile);
            }
            return authority;
        }

        pub fn commitContextCompaction(
            app: *App,
            agent: *AppAgent,
            summary: types.CompactedSummaryHistoryTurn,
            active_prefix: ?types.AssistantHistoryTurn,
            retained_from: ?types.ContextHistoryCut,
        ) !void {
            const prepared = try session_runtime.prepareCompactedHistory(app.alloc, agent.session.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(agent.session.agent.history.items) });
            var prepared_owned = true;
            defer if (prepared_owned) types.freeHistoryTurnSlice(app.alloc, prepared);
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
                defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
                if (agent.session_persistence.v2) |v2| {
                    try v2.commitCompaction(summary, active_prefix != null, retained_from);
                } else if (agent.session_persistence.js_host_session) |*owner| {
                    var next = try snapshotCurrentState(app, agent, owner.state, io_mod.milliTimestamp(), .keep);
                    var next_owned = true;
                    defer if (next_owned) next.deinit(app.alloc);
                    const history = try session_runtime.snapshotOwnedContextHistory(app.alloc, prepared, 0, 0);
                    types.freeHistoryTurnSlice(app.alloc, next.history);
                    next.history = history;
                    next.context_history_start = 0;
                    const revision = try agent.session_persistence.js_host_store.commit(app.alloc, next, owner.revision);
                    owner.replaceCommitted(app.alloc, next, revision);
                    next_owned = false;
                }
            }
            agent.session.commitCompactedHistory(app.alloc, prepared);
            prepared_owned = false;
            if (comptime @hasField(App, "shell")) {
                if (comptime @hasDecl(@TypeOf(app.shell), "transcriptWindowCompacted")) {
                    if (transcriptInContext(app, agent)) try app.shell.transcriptWindowCompacted(app.alloc);
                    syncTranscriptArchiveAvailable(app, agent);
                }
            }
        }

        pub fn commitPermissionState(
            _: *App,
            agent: *AppAgent,
            permission_state: session_permission_state.State,
        ) !void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const v2 = agent.session_persistence.v2 orelse return error.SessionPersistenceUnavailable;
            return v2.setPermissions(permission_state);
        }

        pub fn saveJsHostTurnPiece(app: *App, agent: *AppAgent, progress: agent_runtime.TurnProgress) void {
            if (comptime !runtime_profile.allows(App, .js_host_sessions)) return;
            const owner = if (agent.session_persistence.js_host_session) |*value| value else return;
            const turn = session_persistence.SavedTurnKey.of(progress.execution);
            if (owner.saved_turn) |saved| {
                if (saved.eql(turn)) return;
            }
            var checkpoint = turnCheckpoint(
                app.alloc,
                progress.user,
                progress.execution,
                provider_runtime.providerOf(app, agent),
                provider_runtime.modelOf(app, agent),
            ) catch |err| {
                debug_trace.logf("session", "event=js_host_session_commit outcome=dropped boundary=turn_piece err={s}", .{@errorName(err)});
                return;
            };
            defer checkpoint.deinit(app.alloc);
            commitJsHostSnapshot(app, agent, "turn_piece", .{ .set = .{ .checkpoint = &checkpoint, .turn = turn } });
        }

        fn commitJsHostSnapshot(app: *App, agent: *AppAgent, boundary: []const u8, checkpoint: CheckpointAction) void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            if (comptime !runtime_profile.allows(App, .js_host_sessions)) return;
            commitJsHostSnapshotEnabled(app, agent, boundary, checkpoint);
        }

        fn commitJsHostSnapshotEnabled(app: *App, agent: *AppAgent, boundary: []const u8, checkpoint: CheckpointAction) void {
            agent.session_persistence.write_mutex.lockUncancelable(io_mod.getIo());
            defer agent.session_persistence.write_mutex.unlock(io_mod.getIo());
            const owner = if (agent.session_persistence.js_host_session) |*value|
                value
            else
                return;
            if (std.meta.activeTag(checkpoint) == .clear) owner.saved_turn = null;
            var next = snapshotCurrentState(
                app,
                agent,
                owner.state,
                io_mod.milliTimestamp(),
                checkpoint,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_commit outcome=dropped boundary={s} id={s} err={s}",
                    .{ boundary, owner.state.id, @errorName(err) },
                );
                return;
            };
            var next_owned = true;
            defer if (next_owned) next.deinit(app.alloc);
            const revision = agent.session_persistence.js_host_store.commit(
                app.alloc,
                next,
                owner.revision,
            ) catch |err| {
                debug_trace.logf(
                    "session",
                    "event=js_host_session_commit outcome=dropped boundary={s} id={s} expected_revision={s} err={s}",
                    .{
                        boundary,
                        owner.state.id,
                        owner.revision orelse "",
                        @errorName(err),
                    },
                );
                return;
            };

            owner.replaceCommitted(app.alloc, next, revision);
            switch (checkpoint) {
                .keep, .clear => {},
                .set => |value| owner.saved_turn = value.turn,
            }
            next_owned = false;
        }

        fn snapshotCurrentState(
            app: *App,
            agent: *AppAgent,
            base_state: session_codec.DurableSessionState,
            now_ms: i64,
            checkpoint: CheckpointAction,
        ) !session_codec.DurableSessionState {
            const preferences = agent.session_persistence.session_preferences orelse
                base_state.preferences;
            const id = try app.alloc.dupe(u8, base_state.id);
            errdefer app.alloc.free(id);
            const origin = try app.alloc.dupe(
                u8,
                base_state.origin_workspace_root,
            );
            errdefer app.alloc.free(origin);
            const workspace = try app.alloc.dupe(u8, app.workspace_root);
            errdefer app.alloc.free(workspace);
            const owned_preferences = try preferences.dupe(app.alloc);
            errdefer {
                var value = owned_preferences;
                value.deinit(app.alloc);
            }
            const history = try agent.session.snapshotHistory(app.alloc);
            errdefer session_runtime.freeHistoryTurnSlice(app.alloc, history);
            const permission_state = try agent.session.snapshotPermissionState(app.alloc);
            errdefer {
                var value = permission_state;
                value.deinit(app.alloc);
            }
            const recovery_checkpoint: ?session_codec.RecoveryCheckpoint = switch (checkpoint) {
                .keep => if (base_state.recovery_checkpoint) |stored| try stored.dupe(app.alloc) else null,
                .clear => null,
                .set => |value| try value.checkpoint.dupe(app.alloc),
            };
            errdefer if (recovery_checkpoint) |*value| value.deinit(app.alloc);
            return .{
                .id = id,
                .origin_workspace_root = origin,
                .workspace_root = workspace,
                .created_at_ms = base_state.created_at_ms,
                .updated_at_ms = now_ms,
                .conversation_language = agent.session.languageSnapshot(),
                .preferences = owned_preferences,
                .history = history,
                .total_input_tokens = agents.loadTotal(&agent.total_input_tokens),
                .total_output_tokens = agents.loadTotal(&agent.total_output_tokens),
                .permission_state = permission_state,
                .recovery_checkpoint = recovery_checkpoint,
            };
        }

        fn freshState(
            app: *App,
            agent: *AppAgent,
            preferences: session_codec.DurableSessionPreferences,
        ) !session_codec.DurableSessionState {
            const now = io_mod.milliTimestamp();
            const id = try session_store.generateSessionId(app.alloc);
            errdefer app.alloc.free(id);
            const origin = try app.alloc.dupe(u8, app.workspace_root);
            errdefer app.alloc.free(origin);
            const workspace = try app.alloc.dupe(u8, app.workspace_root);
            errdefer app.alloc.free(workspace);
            const owned_preferences = try preferences.dupe(app.alloc);
            errdefer {
                var value = owned_preferences;
                value.deinit(app.alloc);
            }
            const history = try app.alloc.alloc(types.HistoryTurn, 0);
            errdefer app.alloc.free(history);
            const permission_state = try agent.session.snapshotPermissionState(app.alloc);
            errdefer {
                var value = permission_state;
                value.deinit(app.alloc);
            }
            return .{
                .id = id,
                .origin_workspace_root = origin,
                .workspace_root = workspace,
                .created_at_ms = now,
                .updated_at_ms = now,
                .conversation_language = agent.session.languageSnapshot(),
                .preferences = owned_preferences,
                .history = history,
                .total_input_tokens = 0,
                .total_output_tokens = 0,
                .permission_state = permission_state,
            };
        }

        fn restoreRuntimePreferences(
            app: *App,
            agent: *AppAgent,
            preferences: session_codec.DurableSessionPreferences,
        ) !void {
            const fast_mode_model_bound = restoredFastModeModelBound(
                agent.session_persistence.fast_mode_model_bound,
                agent.session_persistence.workspace_preferences,
                preferences,
            );
            if (agent.session_persistence.process_provider_override) |override_provider| {
                try provider_runtime.replaceSelection(app, override_provider, preferences.model);
            } else if (config_runtime.providerEnvOverride() != null) {
                var settings = try config_runtime.loadMergedSettings(app.alloc, app.workspace_root);
                defer settings.deinit(app.alloc);
                const selected = settings.provider orelse return error.InvalidProviderValue;
                const model = settings.models.get(selected) orelse fallback: {
                    const seeded = agent.session_persistence.workspace_preferences orelse return error.ConfiguredModelNotSelected;
                    if (!seeded.provider.eql(selected)) return error.ConfiguredModelNotSelected;
                    break :fallback seeded.model;
                };
                try provider_runtime.replaceSelection(app, selected, model);
            } else try provider_runtime.replaceSelection(app, preferences.provider, preferences.model);
            if (agent.session_persistence.process_model_override) |model| {
                try provider_runtime.replaceModel(app, model);
            }
            try agent.worker.syncQueuedPromptModel(
                std.heap.c_allocator,
                provider_runtime.modelOf(app, agent),
            );
            const effective_effort = agent.session_persistence.process_effort_override orelse preferences.effort;
            const effective_fast_mode = agent.session_persistence.process_fast_override orelse preferences.fast_mode;
            const effective_ultrafast_mode = resolveUltrafastMode(
                preferences.ultrafast_mode,
                agent.session_persistence.process_ultrafast_override,
            );
            agent.effort = effective_effort;
            app.fast_mode = effective_fast_mode;
            agent.session_persistence.fast_mode_model_bound = if (agent.session_persistence.process_fast_override != null)
                effective_fast_mode
            else
                fast_mode_model_bound;
            if (agent.session_persistence.process_effort_override) |launch| {
                agent.worker.syncQueuedPromptLaunchEffort(launch, preferences.effort);
            } else agent.worker.syncQueuedPromptEffort(effective_effort);
            agent.worker.syncQueuedPromptFastMode(effective_fast_mode);
            agent.worker.syncQueuedPromptUltrafastMode(effective_ultrafast_mode);
        }

        pub fn fastModeModelBound(_: *const App, agent: *const AppAgent) bool {
            return agent.session_persistence.fast_mode_model_bound;
        }

        fn applySessionPreferencePatch(
            app: *App,
            agent: *AppAgent,
            patch: SessionPreferencePatch,
        ) !void {
            try applyPreferencePatch(
                app.alloc,
                &agent.session_persistence.session_preferences,
                patch,
            );
        }

        fn warnDegraded(app: *App, agent: *AppAgent, err: anyerror) !void {
            if (agent.session_persistence.degraded_warning_emitted) {
                debug_trace.logf(
                    "session",
                    "canonical persistence remains degraded err={s}",
                    .{@errorName(err)},
                );
                return;
            }
            try warnNonDurable(app, "session persistence degraded", err);
            agent.session_persistence.degraded_warning_emitted = true;
        }

        fn warnNonDurable(
            app: *App,
            label: []const u8,
            err: anyerror,
        ) !void {
            const notice = try app.alloc.print(
                "{s}: {s}; continuing non-durably",
                .{ label, @errorName(err) },
            );
            defer app.alloc.free(notice);
            try app.writeDomainNotice(.{
                .topic = "session",
                .tone = .warning,
                .body = notice,
            }, true);
        }
    };
}

fn replacePreferences(
    alloc: Allocator,
    target: *?session_codec.DurableSessionPreferences,
    source: session_codec.DurableSessionPreferences,
) !void {
    const replacement = try source.dupe(alloc);
    if (target.*) |*current| current.deinit(alloc);
    target.* = replacement;
}

fn resolveUltrafastMode(preference: bool, process_override: ?bool) bool {
    return process_override orelse preference;
}

fn restoredFastModeModelBound(
    current_bound: bool,
    configured: ?session_codec.DurableSessionPreferences,
    restored: session_codec.DurableSessionPreferences,
) bool {
    if (!current_bound) return false;
    const current = configured orelse return false;
    return current.provider.same_authority(restored.provider) and
        std.mem.eql(u8, current.model, restored.model) and
        current.fast_mode == restored.fast_mode;
}

fn applyPreferencePatch(
    alloc: Allocator,
    target: *?session_codec.DurableSessionPreferences,
    patch: SessionPreferencePatch,
) !void {
    var current = target.* orelse return error.SessionPreferencesUnavailable;
    if (patch.provider) |provider| current.provider = provider;
    if (patch.model) |model| {
        const replacement = try alloc.dupe(u8, model);
        alloc.free(current.model);
        current.model = replacement;
    }
    if (patch.effort) |effort| current.effort = effort;
    if (patch.fast_mode) |fast_mode| current.fast_mode = fast_mode;
    if (patch.ultrafast_mode) |ultrafast_mode| current.ultrafast_mode = ultrafast_mode;
    target.* = current;
}

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: ?[]const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        if (home) |value| {
            try self.map.put("HOME", value);
        }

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

const TestResumeTarget = union(enum) {
    remembered,
    pick,
    last,
    id: []u8,
    folder: []u8,

    fn deinit(self: *TestResumeTarget, alloc: Allocator) void {
        switch (self.*) {
            .remembered, .pick, .last => {},
            .id, .folder => |id| alloc.free(id),
        }
        self.* = .last;
    }
};

const FakeWorker = struct {
    model: std.ArrayList(u8) = .empty,
    effort: types.ReasoningEffort = .auto,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    acknowledgements_without_turn: usize = 0,
    acknowledgements_with_turn: usize = 0,
    acknowledged_answer: ?[]const u8 = null,
    acknowledged_ownership: bool = false,
    acknowledged_history_limit: usize = 0,

    fn deinit(self: *FakeWorker, alloc: Allocator) void {
        self.model.deinit(alloc);
        self.* = .{};
    }

    pub fn acknowledgeFinishCommitted(self: *FakeWorker) void {
        self.acknowledgements_without_turn += 1;
    }

    pub fn acknowledgeFinishCommittedTurn(
        self: *FakeWorker,
        _: Allocator,
        turn: types.HistoryTurn,
        ownership: ?types.SnapshotFileOwnership,
        max_history_turns: usize,
    ) void {
        self.acknowledgements_with_turn += 1;
        self.acknowledged_answer = switch (turn) {
            .assistant => |entry| entry.assistant,
            else => null,
        };
        self.acknowledged_ownership = ownership != null;
        self.acknowledged_history_limit = max_history_turns;
    }

    pub fn isCancelRequested(self: *const FakeWorker) bool {
        return self.cancel_requested.load(.seq_cst);
    }

    pub fn queuedPromptCount(self: *const FakeWorker) usize {
        _ = self;
        return 0;
    }

    fn syncQueuedPromptModel(
        self: *FakeWorker,
        alloc: Allocator,
        model: []const u8,
    ) !void {
        self.model.clearRetainingCapacity();
        try self.model.appendSlice(alloc, model);
    }

    fn syncQueuedPromptLaunchEffort(self: *FakeWorker, effort: types.ReasoningEffort, _: types.ReasoningEffort) void {
        self.effort = effort;
    }

    fn syncQueuedPromptEffort(
        self: *FakeWorker,
        effort: types.ReasoningEffort,
    ) void {
        self.effort = effort;
    }

    fn syncQueuedPromptFastMode(self: *FakeWorker, fast_mode: bool) void {
        self.fast_mode = fast_mode;
    }

    fn syncQueuedPromptUltrafastMode(self: *FakeWorker, ultrafast_mode: bool) void {
        self.ultrafast_mode = ultrafast_mode;
    }
};

const PromptCard = struct {
    text: []u8,
    has_prior_turns: bool,

    fn deinit(self: *PromptCard, alloc: Allocator) void {
        alloc.free(self.text);
        self.* = undefined;
    }
};

const AssistantPresentationEvent = enum {
    text,
    table,
    code_block,
    thematic_rule,
    raw_transcript,
};

const CapturedCommandOutput = struct {
    stream: command_output_content.Stream,
    text: []u8,
};

const ReplayEvent = enum {
    command_output_chunk,
    command_output_summary_flush,
    completed_tool_status,
    raw_transcript,
};

const TestApp = struct {
    alloc: Allocator,
    workspace_root: []u8,
    main_agent: struct {
        session_title: std.ArrayList(u8) = .empty,
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        next_image_id: usize = 1,
        effort: types.ReasoningEffort = .auto,
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: Persistence = .{},
        stream: types.StreamState = .{},
        worker: FakeWorker = .{},
    } = .{},
    terminal_title_label: [128]u8 = undefined,
    terminal_title_label_len: usize = 0,
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    } },
    metrics: types.Metrics = .{},
    requested_resume: ?TestResumeTarget = null,
    terminal: shell_runtime.TerminalState = .{},
    selected_model: std.ArrayList(u8) = .empty,
    fast_mode: bool = false,
    notices: std.ArrayList([]u8) = .empty,
    cards: std.ArrayList(PromptCard) = .empty,
    transcript: std.ArrayList(u8) = .empty,
    raw_transcript_classes: std.ArrayList(transcript_runtime.RawEntryClass) = .empty,
    completed_tool_statuses: std.ArrayList([]u8) = .empty,
    completed_tool_outcomes: std.ArrayList(types.ToolOutcomeKind) = .empty,
    next_transcript_entry_id: u32 = 1,
    historical_question_entry_ids: std.ArrayList(u32) = .empty,
    historical_question_answer_count: usize = 0,
    historical_tool_detail_entry_ids: std.ArrayList(u32) = .empty,
    cancelled_command_detail_count: usize = 0,
    cancelled_command_artifact_handle: ?[]u8 = null,
    cancelled_command_replayed_output: bool = false,
    cancelled_call_detail_count: usize = 0,
    denied_action_targets: std.ArrayList([]u8) = .empty,
    bare_denied_action: bool = false,
    command_stdout: std.ArrayList(u8) = .empty,
    command_stderr: std.ArrayList(u8) = .empty,
    command_output_writes: std.ArrayList(CapturedCommandOutput) = .empty,
    command_output_flush_count: usize = 0,
    replay_events: std.ArrayList(ReplayEvent) = .empty,
    assistant_text: std.ArrayList(u8) = .empty,
    assistant_tables: std.ArrayList(assistant_presentation.TablePayload) = .empty,
    assistant_code_blocks: std.ArrayList(assistant_presentation.CodeBlockPayload) = .empty,
    assistant_thematic_rule_count: usize = 0,
    assistant_presentation_events: std.ArrayList(AssistantPresentationEvent) = .empty,
    fail_system_notice: bool = false,
    fail_notice_substr: ?[]const u8 = null,
    fail_assistant_table_append: bool = false,
    fail_assistant_code_block_append: bool = false,
    writable_seen_during_notice_failure: bool = false,
    fail_startup_resume_anchor: bool = false,
    startup_resume_anchor_count: usize = 0,
    startup_resume_anchor_saw_writable: bool = false,
    startup_resume_anchor_history_len: usize = 0,
    startup_resume_anchor_notice_count: usize = 0,
    startup_resume_anchor_saw_reset: bool = false,
    action_description_allocates_scratch: bool = false,
    live_resume_prepare_count: usize = 0,
    live_resume_finish_count: usize = 0,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    mcp_tool_names: std.ArrayList([]u8) = .empty,
    continued: ?session_codec.RecoveryCheckpoint = null,
    continued_kind: ?continuation.Stop = null,
    continued_count: usize = 0,
    continue_error: ?anyerror = null,

    fn init(alloc: Allocator, workspace_root: []const u8) !TestApp {
        return .{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    pub fn queueContinuedTurn(
        self: *TestApp,
        _: anytype,
        checkpoint: *const session_codec.RecoveryCheckpoint,
        _: types.RecoveryResume,
        kind: continuation.Stop,
    ) !void {
        if (self.continue_error) |err| return err;
        self.continued_count += 1;
        self.continued_kind = kind;
        if (self.continued) |*old| old.deinit(self.alloc);
        self.continued = try checkpoint.dupe(self.alloc);
    }

    fn toolAdvertisementSet(_: *const TestApp, _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    fn toolRegistry(_: *const TestApp, _: anytype) tool_dispatch.Registry {
        return builtin_tools.advertisement_set.registry;
    }

    fn historicalToolActivityKind(_: *TestApp, _: anytype, call: types.ToolCall) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(builtin_tools.advertisement_set.registry, call);
    }

    pub fn snapshotMcpToolNames(self: *TestApp, alloc: Allocator) ![][]u8 {
        const names = try alloc.alloc([]u8, self.mcp_tool_names.items.len);
        var initialized: usize = 0;
        errdefer {
            for (names[0..initialized]) |name| alloc.free(name);
            alloc.free(names);
        }
        for (self.mcp_tool_names.items, names) |name, *owned| {
            owned.* = try alloc.dupe(u8, name);
            initialized += 1;
        }
        return names;
    }

    pub fn terminalTitle(self: *TestApp) host_capability.TerminalTitle {
        return .{
            .context = self,
            .set_fn = setTerminalTitleLabelForTest,
            .clear_fn = clearTerminalTitleForTest,
        };
    }

    fn setTerminalTitleLabelForTest(raw: ?*anyopaque, label: []const u8) void {
        const self: *TestApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = @min(label.len, self.terminal_title_label.len);
        @memcpy(
            self.terminal_title_label[0..self.terminal_title_label_len],
            label[0..self.terminal_title_label_len],
        );
    }

    fn clearTerminalTitleForTest(raw: ?*anyopaque) void {
        const self: *TestApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = 0;
    }

    fn terminalTitleLabelText(self: *const TestApp) []const u8 {
        return self.terminal_title_label[0..self.terminal_title_label_len];
    }

    fn deinit(self: *TestApp) void {
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.agent().session_title.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.agent().pending_images.deinit(self.alloc);
        if (self.continued) |*checkpoint| checkpoint.deinit(self.alloc);
        for (self.notices.items) |notice| self.alloc.free(notice);
        self.notices.deinit(self.alloc);
        for (self.cards.items) |*card| card.deinit(self.alloc);
        self.cards.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.raw_transcript_classes.deinit(self.alloc);
        for (self.completed_tool_statuses.items) |status| self.alloc.free(status);
        self.completed_tool_statuses.deinit(self.alloc);
        self.completed_tool_outcomes.deinit(self.alloc);
        self.historical_question_entry_ids.deinit(self.alloc);
        self.historical_tool_detail_entry_ids.deinit(self.alloc);
        if (self.cancelled_command_artifact_handle) |handle| self.alloc.free(handle);
        for (self.denied_action_targets.items) |target| self.alloc.free(target);
        self.denied_action_targets.deinit(self.alloc);
        self.command_stdout.deinit(self.alloc);
        self.command_stderr.deinit(self.alloc);
        for (self.command_output_writes.items) |write| self.alloc.free(write.text);
        self.command_output_writes.deinit(self.alloc);
        self.replay_events.deinit(self.alloc);
        self.assistant_text.deinit(self.alloc);
        for (self.assistant_tables.items) |*table| table.deinit(self.alloc);
        self.assistant_tables.deinit(self.alloc);
        for (self.assistant_code_blocks.items) |*block| block.deinit(self.alloc);
        self.assistant_code_blocks.deinit(self.alloc);
        self.assistant_presentation_events.deinit(self.alloc);
        Runtime(TestApp).deinitPersistence(self, self.agent());
        if (self.requested_resume) |*target| target.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.selected_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        for (self.mcp_tool_names.items) |name| self.alloc.free(name);
        self.mcp_tool_names.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        const fail_match = if (self.fail_notice_substr) |needle| std.mem.find(u8, notice.body, needle) != null else false;
        if (self.fail_system_notice or fail_match) {
            self.writable_seen_during_notice_failure =
                self.agent().session_persistence.v2 != null;
            return error.TestSystemNoticeFailure;
        }
        try self.notices.append(self.alloc, if (notice.topic.len > 0)
            try self.alloc.print(
                "{s} {s}: {s}",
                .{ types.noticeGlyph(notice.tone), notice.topic, notice.body },
            )
        else
            try self.alloc.print("{s} {s}", .{ types.noticeGlyph(notice.tone), notice.body }));
    }

    fn commitStartupResumeReplayAnchor(self: *TestApp) !void {
        self.startup_resume_anchor_count += 1;
        self.startup_resume_anchor_saw_writable = self.agent().session_persistence.v2 != null;
        self.startup_resume_anchor_history_len = self.agent().session.historyLen();
        self.startup_resume_anchor_notice_count = self.notices.items.len;
        self.startup_resume_anchor_saw_reset = self.shell.terminal_reset_pending;
        if (self.fail_startup_resume_anchor) return error.TestStartupResumeAnchorFailure;
    }

    fn prepareLiveSessionResume(self: *TestApp, _: anytype) !void {
        self.live_resume_prepare_count += 1;
        Runtime(TestApp).cancelSessionPicker(self, self.agent());
        self.agent().session.reset(self.alloc);
    }

    fn finishLiveSessionResume(self: *TestApp) !void {
        self.live_resume_finish_count += 1;
    }

    fn writeUserPromptCardWithSpacing(self: *TestApp, user: types.UserTurn, has_prior_turns: bool) !void {
        try self.cards.append(self.alloc, .{
            .text = try self.alloc.dupe(u8, user.text),
            .has_prior_turns = has_prior_turns,
        });
    }

    fn writeTranscript(self: *TestApp, text: []const u8, record: bool) !void {
        try self.writeTranscriptClassified(text, record, .unknown_raw);
    }

    fn writeTranscriptClassified(
        self: *TestApp,
        text: []const u8,
        record: bool,
        class: transcript_runtime.RawEntryClass,
    ) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
        try self.raw_transcript_classes.append(self.alloc, class);
        try self.replay_events.append(self.alloc, .raw_transcript);
        try self.assistant_presentation_events.append(self.alloc, .raw_transcript);
    }

    fn writeCompletedToolStatus(
        self: *TestApp,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !void {
        _ = record;
        const line = if (std.mem.endsWith(u8, text, "\n"))
            try self.alloc.dupe(u8, text)
        else
            try self.alloc.print("{s}\n", .{text});
        try self.completed_tool_statuses.append(self.alloc, line);
        try self.completed_tool_outcomes.append(self.alloc, kind);
        try self.replay_events.append(self.alloc, .completed_tool_status);
    }

    pub fn writeCompletedToolStatusReturningEntryId(
        self: *TestApp,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !u32 {
        try self.writeCompletedToolStatus(kind, text, record);
        return self.allocateTranscriptEntryId();
    }

    pub fn writeHistoricalQuestionResolution(
        self: *TestApp,
        answers: []const types.QuestionAnswer,
    ) !u32 {
        const entry_id = self.allocateTranscriptEntryId();
        try self.historical_question_entry_ids.append(self.alloc, entry_id);
        self.historical_question_answer_count += answers.len;
        return entry_id;
    }

    pub fn attachHistoricalToolDetail(
        self: *TestApp,
        entry_id: u32,
        _: types.ToolCall,
        _: types.PersistedToolResult,
    ) !void {
        try self.historical_tool_detail_entry_ids.append(self.alloc, entry_id);
    }

    pub fn attachHistoricalCancelledCommandDetail(
        self: *TestApp,
        entry_id: u32,
        _: types.ToolCall,
        command_artifact_handle: ?[]const u8,
        replayed_output: bool,
    ) !void {
        try self.historical_tool_detail_entry_ids.append(self.alloc, entry_id);
        self.cancelled_command_detail_count += 1;
        self.cancelled_command_replayed_output = replayed_output;
        if (command_artifact_handle) |handle| {
            self.cancelled_command_artifact_handle = try self.alloc.dupe(u8, handle);
        }
    }

    pub fn attachHistoricalCancelledCallDetail(self: *TestApp, entry_id: u32, _: types.ToolCall) !void {
        try self.historical_tool_detail_entry_ids.append(self.alloc, entry_id);
        self.cancelled_call_detail_count += 1;
    }

    fn allocateTranscriptEntryId(self: *TestApp) u32 {
        const entry_id = self.next_transcript_entry_id;
        self.next_transcript_entry_id +%= 1;
        return entry_id;
    }

    fn writeCommandOutputChunk(self: *TestApp, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        _ = record;
        const owned = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(owned);
        try self.command_output_writes.append(self.alloc, .{
            .stream = stream,
            .text = owned,
        });
        try self.replay_events.append(self.alloc, .command_output_chunk);
        switch (stream) {
            .stdout => try self.command_stdout.appendSlice(self.alloc, text),
            .stderr => try self.command_stderr.appendSlice(self.alloc, text),
        }
    }

    fn flushCommandOutputSummary(self: *TestApp, record: bool) !void {
        _ = record;
        self.command_output_flush_count += 1;
        try self.replay_events.append(self.alloc, .command_output_summary_flush);
    }

    fn describeToolActionCompletedWithAdvertised(self: *TestApp, _: anytype, arena: Allocator, call: types.ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
        if (self.action_description_allocates_scratch) {
            _ = try arena.dupe(u8, "temporary parsed arguments");
        }
        if (std.mem.eql(u8, call.name, "run_command")) {
            return arena.dupe(u8, "● Ran pwd");
        }
        if (display_target) |target| {
            return arena.print("● Completed {s} {s}", .{ call.name, target });
        }
        return arena.print("● Completed {s}", .{call.name});
    }

    fn describeToolActionDeniedWithAdvertised(self: *TestApp, _: anytype, arena: Allocator, call: types.ToolCall, target: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        if (self.action_description_allocates_scratch) {
            _ = try arena.dupe(u8, "temporary parsed arguments");
        }
        if (target) |text| {
            const owned = try self.alloc.dupe(u8, text);
            errdefer self.alloc.free(owned);
            try self.denied_action_targets.append(self.alloc, owned);
        }
        if (self.bare_denied_action) return label;
        return arena.print("● {s} {s}", .{ label, call.name });
    }

    fn pacerEmit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *TestApp = @ptrCast(@alignCast(ctx));
        try self.assistant_text.appendSlice(self.alloc, text);
        try self.assistant_presentation_events.append(self.alloc, .text);
    }

    fn appendAssistantTable(
        self: *TestApp,
        table: assistant_presentation.TablePayload,
    ) !void {
        if (self.fail_assistant_table_append) {
            return error.TestAssistantTableAppendFailure;
        }
        try self.assistant_presentation_events.append(self.alloc, .table);
        try self.assistant_tables.append(self.alloc, table);
    }

    fn appendAssistantCodeBlock(
        self: *TestApp,
        block: assistant_presentation.CodeBlockPayload,
    ) !void {
        if (self.fail_assistant_code_block_append) {
            return error.TestAssistantCodeBlockAppendFailure;
        }
        try self.assistant_presentation_events.append(self.alloc, .code_block);
        try self.assistant_code_blocks.append(self.alloc, block);
    }

    fn appendAssistantThematicRule(self: *TestApp) !void {
        self.assistant_thematic_rule_count += 1;
        try self.assistant_presentation_events.append(self.alloc, .thematic_rule);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const FakeJsHostSessionStore = struct {
    state: ?session_codec.DurableSessionState = null,
    revision: []const u8 = "revision-1",
    updated_at_ms: i64 = 1,
    list_error: ?anyerror = null,
    load_error: ?anyerror = null,
    commit_error: ?anyerror = null,
    load_missing: bool = false,
    commit_count: usize = 0,
    committed_state: ?session_codec.DurableSessionState = null,
    expected_revision: ?[]u8 = null,

    fn deinit(self: *FakeJsHostSessionStore, alloc: Allocator) void {
        if (self.state) |*state| state.deinit(alloc);
        if (self.committed_state) |*state| state.deinit(alloc);
        if (self.expected_revision) |revision| alloc.free(revision);
        self.* = .{};
    }

    fn store(self: *FakeJsHostSessionStore) JsHostSessionStore {
        return .{
            .ctx = self,
            .load_fn = load,
            .commit_fn = commit,
            .list_fn = list,
        };
    }

    fn load(raw: ?*anyopaque, alloc: Allocator, id: []const u8) !?js_host_session_store.Loaded {
        const self: *FakeJsHostSessionStore = @ptrCast(@alignCast(raw.?));
        if (self.load_error) |err| return err;
        if (self.load_missing) return null;
        const state = self.state orelse return null;
        if (!std.mem.eql(u8, state.id, id)) return null;
        var owned_state = try state.dupe(alloc);
        errdefer owned_state.deinit(alloc);
        return .{
            .state = owned_state,
            .revision = try alloc.dupe(u8, self.revision),
        };
    }

    fn commit(
        raw: ?*anyopaque,
        alloc: Allocator,
        state: session_codec.DurableSessionState,
        expected_revision: ?[]const u8,
    ) ![]u8 {
        const self: *FakeJsHostSessionStore = @ptrCast(@alignCast(raw.?));
        self.commit_count += 1;
        if (self.commit_error) |err| return err;
        if (self.expected_revision) |revision| alloc.free(revision);
        self.expected_revision = if (expected_revision) |revision|
            try alloc.dupe(u8, revision)
        else
            null;
        if (self.committed_state) |*committed| committed.deinit(alloc);
        self.committed_state = try state.dupe(alloc);
        return alloc.dupe(u8, "revision-next");
    }

    fn list(raw: ?*anyopaque, alloc: Allocator) ![]js_host_session_store.Metadata {
        const self: *FakeJsHostSessionStore = @ptrCast(@alignCast(raw.?));
        if (self.list_error) |err| return err;
        const state = self.state orelse return alloc.alloc(js_host_session_store.Metadata, 0);
        const entries = try alloc.alloc(js_host_session_store.Metadata, 1);
        errdefer alloc.free(entries);
        entries[0] = .{
            .id = try alloc.dupe(u8, state.id),
            .updated_at_ms = self.updated_at_ms,
        };
        return entries;
    }
};

const BridgeReplayFixture = struct {
    calls: [2]types.ToolCall = .{
        .{ .id = "call_pages", .name = "run_command", .arguments_json = "{\"command\":\"sh pages.sh\"}" },
        .{ .id = "call_read", .name = "read_file", .arguments_json = "{\"path\":\"notes.txt\"}" },
    },
    results: [2]types.PersistedToolResult = .{
        .{
            .tool_call_id = @constCast("call_pages"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast("exit_code=0\n<stdout>\ncalls=3\n</stdout>\n"),
            .output_bytes = 39,
            .stored_output_bytes = 39,
        },
        .{
            .tool_call_id = @constCast("call_read"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("notes"),
            .output_bytes = 5,
            .stored_output_bytes = 5,
        },
    },
    bridge_calls: [4]types.BridgeCallRecord = .{
        .{ .call_id = "call_pages", .request_id = "fx-mcp-call-1", .tool = "mcp_fixture_echo", .outcome = .completed },
        .{ .call_id = "call_pages", .request_id = "fx-mcp-call-2", .tool = "mcp_fixture_echo", .outcome = .completed },
        .{ .call_id = "call_pages", .request_id = "fx-mcp-call-3", .tool = "mcp_fixture_echo", .outcome = .failed },
        .{ .call_id = "call_gone", .request_id = "fx-mcp-call-4", .tool = "mcp_fixture_echo", .outcome = .completed },
    },
    steps: [1]types.ToolExecutionStep = undefined,

    fn execution(self: *BridgeReplayFixture) types.ExecutionMemory {
        self.steps[0] = .{ .tool_calls = self.calls[0..], .tool_results = self.results[0..] };
        return .{ .tool_steps = self.steps[0..], .bridge_calls = self.bridge_calls[0..] };
    }
};

const SnapshotOwnershipProbe = struct {
    transfers: usize = 0,

    fn retain(_: *anyopaque) void {}

    fn release(_: *anyopaque) void {}

    fn transfer(raw: *anyopaque) void {
        const self: *SnapshotOwnershipProbe = @ptrCast(@alignCast(raw));
        self.transfers += 1;
    }

    fn handle(self: *SnapshotOwnershipProbe) types.SnapshotFileOwnership {
        return .{
            .ctx = self,
            .retain_fn = retain,
            .release_fn = release,
            .transfer_fn = transfer,
        };
    }
};

const TitleGenerationFakeApp = struct {
    alloc: Allocator,
    workspace_root: []u8,
    main_agent: struct {
        session_title: std.ArrayList(u8) = .empty,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: Persistence = .{},
    } = .{},
    session_title_generation: bool = true,
    auth: TitleTestAuth = .{},
    selected_model: std.ArrayList(u8) = .empty,
    selected_provider: model_provider.ProviderId = .gateway,
    stream_content: []const u8 = "Refactor the renderer loop",
    stream_error: ?anyerror = null,

    const TitleTestAuth = struct {
        fn gatewayCredential(_: *const TitleTestAuth) ?@import("../auth/auth_runtime.zig").GatewayCredential {
            return .{ .api_key = "test-key", .gateway_team = null, .source = .ai_gateway_api_key };
        }

        pub fn accountId(_: *const TitleTestAuth) ?[]const u8 {
            return null;
        }
    };

    fn init(alloc: Allocator, workspace_root: []const u8) !TitleGenerationFakeApp {
        return .{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    fn deinit(self: *TitleGenerationFakeApp) void {
        self.agent().session_title.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.agent().session_persistence.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
    }

    pub fn agentStreamProvider(self: *TitleGenerationFakeApp, _: anytype) @import("../agent/stream_provider.zig").Provider {
        return .{ .context = self, .stream_fn = titleStream };
    }

    pub fn sessionTitleModel(_: *TitleGenerationFakeApp, _: anytype) ?[]const u8 {
        return "test/title-model";
    }

    fn titleStream(raw: ?*anyopaque, _: Allocator, request: @import("../agent/stream_provider.zig").ModelRequest) anyerror!@import("../agent/stream_provider.zig").Result {
        const self: *TitleGenerationFakeApp = @ptrCast(@alignCast(raw.?));
        try std.testing.expectEqualStrings("test/title-model", request.model);
        try std.testing.expectEqual(@as(usize, 1), request.messages.len);
        if (self.stream_error) |err| return err;
        try request.admission.admit();
        return .{ .completed = .{ .completion = .{
            .content = self.stream_content,
            .finish_reason = .stop,
        }, .ownership = .borrowed } };
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const Eb03SwitchApp = struct {
    alloc: Allocator,
    workspace_root: []u8,
    main_agent: agents.Agent = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    } },
    metrics: types.Metrics = .{},
    terminal: shell_runtime.TerminalState = .{},
    pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
    selected_model: std.ArrayList(u8) = .empty,
    fast_mode: bool = false,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    notices: std.ArrayList([]u8) = .empty,

    fn init(alloc: Allocator, workspace_root: []const u8) !Eb03SwitchApp {
        return .{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    fn deinit(self: *Eb03SwitchApp) void {
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        for (self.notices.items) |notice| self.alloc.free(notice);
        self.notices.deinit(self.alloc);
        Runtime(Eb03SwitchApp).deinitPersistence(self, self.agent());
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.agent().session_title.deinit(self.alloc);
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.deinit(self.alloc);
        self.agent().managed_executions.deinit();
        self.agent().change_tracker.deinit(std.heap.c_allocator);
        self.agent().context_snapshot.deinit(self.alloc);
        self.agent().approval_prompt.deinit(self.alloc);
        self.agent().question_prompt.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn writeDomainNotice(self: *Eb03SwitchApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.append(self.alloc, try self.alloc.dupe(u8, notice.body));
    }

    fn writeTranscriptClassified(
        self: *Eb03SwitchApp,
        text: []const u8,
        record: bool,
        class: transcript_runtime.RawEntryClass,
    ) !void {
        _ = self;
        _ = text;
        _ = record;
        _ = class;
    }

    fn stopStream(self: *Eb03SwitchApp, target: *agents.Agent) void {
        _ = self;
        target.stream.active = false;
    }

    pub fn clearPendingImages(self: *Eb03SwitchApp, target: *agents.Agent) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (target.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        target.pending_images.clearRetainingCapacity();
    }

    fn toolAdvertisementSet(_: *const Eb03SwitchApp, _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    pub fn nextImageId(_: *Eb03SwitchApp, target: *agents.Agent) usize {
        return image_attachments.allocateImageId(&target.next_image_id);
    }

    pub fn peekNextImageId(_: *const Eb03SwitchApp, target: *const agents.Agent) usize {
        return target.next_image_id;
    }

    fn writeUserPromptCardWithSpacing(_: *Eb03SwitchApp, _: types.UserTurn, _: bool) !void {}
    fn writeTranscript(_: *Eb03SwitchApp, _: []const u8, _: bool) !void {}
    fn writeCompletedToolStatus(_: *Eb03SwitchApp, _: types.ToolOutcomeKind, _: []const u8, _: bool) !void {}
    fn writeCommandOutputChunk(_: *Eb03SwitchApp, _: command_output_content.Stream, _: []const u8, _: bool) !void {}
    fn flushCommandOutputSummary(_: *Eb03SwitchApp, _: bool) !void {}
    fn pacerEmit(_: *anyopaque, _: []const u8) anyerror!void {}
    fn appendAssistantTable(_: *Eb03SwitchApp, _: assistant_presentation.TablePayload) !void {}
    fn appendAssistantCodeBlock(_: *Eb03SwitchApp, _: assistant_presentation.CodeBlockPayload) !void {}
    fn appendAssistantThematicRule(_: *Eb03SwitchApp) !void {}
    fn describeToolActionCompletedWithAdvertised(_: *Eb03SwitchApp, _: anytype, arena: Allocator, call: types.ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn describeToolActionDeniedWithAdvertised(_: *Eb03SwitchApp, _: anytype, arena: Allocator, call: types.ToolCall, _: ?[]const u8, _: []const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn toolRegistry(_: *const Eb03SwitchApp, _: anytype) tool_dispatch.Registry {
        return builtin_tools.advertisement_set.registry;
    }
    fn historicalToolActivityKind(_: *Eb03SwitchApp, _: anytype, call: types.ToolCall) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(builtin_tools.advertisement_set.registry, call);
    }
};

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

const TraceCapture = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: std.mem.Allocator, scope: []const u8) !TraceCapture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(dir_path);
        const path = try std.Io.Dir.path.join(alloc, &.{ dir_path, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, scope);
        return .{ .tmp = tmp, .path = path };
    }

    fn finish(self: *const TraceCapture, alloc: std.mem.Allocator) ![]u8 {
        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{});
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, 4096);
    }

    fn deinit(self: *TraceCapture, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

const SwitchSaveNoticeApp = struct {
    alloc: Allocator,
    workspace_root: []u8,
    main_agent: agents.Agent = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    terminal_input_runtime: ui_input.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 21,
        .divider_top_row = 22,
        .input_row = 23,
        .divider_bottom_row = 24,
        .hint_row = 22,
    } },
    metrics: types.Metrics = .{},
    terminal: shell_runtime.TerminalState = .{},
    pacer: @import("../../ui/assistant/pacer.zig").AssistantPacer = .{},
    selected_model: std.ArrayList(u8) = .empty,
    fast_mode: bool = false,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    fail_welcome: bool = false,

    fn init(alloc: Allocator, workspace_root: []const u8) !SwitchSaveNoticeApp {
        return .{
            .alloc = alloc,
            .workspace_root = try alloc.dupe(u8, workspace_root),
        };
    }

    fn deinit(self: *SwitchSaveNoticeApp) void {
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        Runtime(SwitchSaveNoticeApp).deinitPersistence(self, self.agent());
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.agent().session_title.deinit(self.alloc);
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.deinit(self.alloc);
        self.agent().managed_executions.deinit();
        self.agent().change_tracker.deinit(std.heap.c_allocator);
        self.agent().context_snapshot.deinit(self.alloc);
        self.agent().approval_prompt.deinit(self.alloc);
        self.agent().question_prompt.deinit(self.alloc);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn writeDomainNotice(self: *SwitchSaveNoticeApp, notice: types.SemanticNotice, record: bool) !void {
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }

    fn writeTranscriptClassified(
        self: *SwitchSaveNoticeApp,
        text: []const u8,
        record: bool,
        class: transcript_runtime.RawEntryClass,
    ) !void {
        if (self.fail_welcome and class == .welcome) {
            self.fail_welcome = false;
            return error.InjectedWelcomeFailure;
        }
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, text, record, class);
    }

    pub fn prepareLiveSessionResume(self: *SwitchSaveNoticeApp, target: *agents.Agent) !void {
        try Runtime(SwitchSaveNoticeApp).prepareLiveSessionResume(self, target);
    }

    pub fn finishLiveSessionResume(self: *SwitchSaveNoticeApp) !void {
        try Runtime(SwitchSaveNoticeApp).finishLiveSessionResume(self);
    }

    fn stopStream(_: *SwitchSaveNoticeApp, target: *agents.Agent) void {
        target.stream.active = false;
    }

    pub fn clearPendingImages(self: *SwitchSaveNoticeApp, target: *agents.Agent) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (target.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        target.pending_images.clearRetainingCapacity();
    }

    fn toolAdvertisementSet(_: *const SwitchSaveNoticeApp, _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    pub fn nextImageId(_: *SwitchSaveNoticeApp, target: *agents.Agent) usize {
        return image_attachments.allocateImageId(&target.next_image_id);
    }

    pub fn peekNextImageId(_: *const SwitchSaveNoticeApp, target: *const agents.Agent) usize {
        return target.next_image_id;
    }

    fn writeUserPromptCardWithSpacing(_: *SwitchSaveNoticeApp, _: types.UserTurn, _: bool) !void {}
    fn writeTranscript(self: *SwitchSaveNoticeApp, text: []const u8, record: bool) !void {
        try self.shell.writeTranscript(self.alloc, &self.metrics, text, record);
    }
    fn writeCompletedToolStatus(_: *SwitchSaveNoticeApp, _: types.ToolOutcomeKind, _: []const u8, _: bool) !void {}
    fn writeCommandOutputChunk(_: *SwitchSaveNoticeApp, _: command_output_content.Stream, _: []const u8, _: bool) !void {}
    fn flushCommandOutputSummary(_: *SwitchSaveNoticeApp, _: bool) !void {}
    fn pacerEmit(_: *anyopaque, _: []const u8) anyerror!void {}
    fn appendAssistantTable(_: *SwitchSaveNoticeApp, _: assistant_presentation.TablePayload) !void {}
    fn appendAssistantCodeBlock(_: *SwitchSaveNoticeApp, _: assistant_presentation.CodeBlockPayload) !void {}
    fn appendAssistantThematicRule(_: *SwitchSaveNoticeApp) !void {}
    fn describeToolActionCompletedWithAdvertised(_: *SwitchSaveNoticeApp, _: anytype, arena: Allocator, call: types.ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn describeToolActionDeniedWithAdvertised(_: *SwitchSaveNoticeApp, _: anytype, arena: Allocator, call: types.ToolCall, _: ?[]const u8, _: []const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn toolRegistry(_: *const SwitchSaveNoticeApp, _: anytype) tool_dispatch.Registry {
        return builtin_tools.advertisement_set.registry;
    }
    fn historicalToolActivityKind(_: *SwitchSaveNoticeApp, _: anytype, call: types.ToolCall) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(builtin_tools.advertisement_set.registry, call);
    }
};
