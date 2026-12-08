const std = @import("std");
const agents = @import("../agents/agents.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const agent_stream_provider = @import("../agent/stream_provider.zig");
const command_admission = @import("../permissions/command_admission.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const core_input_runtime = @import("../input/runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const change_tracker_mod = @import("../workspace/change_tracker.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const diff_mod = @import("../output/diff.zig");
const file_mutation = @import("../tooling/file_mutation.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const gateway_error_format = @import("../shared/gateway_error_format.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const io_mod = @import("../shared/io.zig");
const session_runtime = @import("../session/session.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_model_contract = @import("../subagent/model_contract.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const activity_runtime = @import("../output/activity_runtime.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const activity_status = @import("../output/activity_status.zig");
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const ui_render = @import("../../ui/render.zig");
const render_request = @import("../../ui/render_request.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const WorkerEvent = worker_runtime.WorkerEvent;

const reset_style = ui_render.reset_style;

fn preparedDiffPayload(
    alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) !diff_mod.DiffEntryPayload {
    return preparedDiffPayloadWithFullAllocator(alloc, alloc, handoff);
}

fn preparedDiffPayloadWithFullAllocator(
    alloc: Allocator,
    full_alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) !diff_mod.DiffEntryPayload {
    return diff_mod.formatFileChangePayload(
        alloc,
        full_alloc,
        handoff.preview,
        handoff.tracker.previous_content,
        if (handoff.full_view) |snapshot| .{
            .after_content = snapshot.after_content,
            .lifecycle_id = snapshot.lifecycle_id,
        } else null,
        .{
            .added_fg = ui_render.diff_added_style,
            .removed_fg = ui_render.diff_removed_style,
            .context_fg = ui_render.dim_style,
            .added_marker_fg = ui_render.diff_added_marker_style,
            .removed_marker_fg = ui_render.diff_removed_marker_style,
            .added_word = ui_render.diff_added_word_style,
            .removed_word = ui_render.diff_removed_word_style,
            .reset = ui_render.reset_style,
        },
    );
}

const out_of_credits_options = [_]types.QuestionOption{
    .{ .label = "I added credits, retry", .description = "Send the request again." },
    .{ .label = "Switch to another model", .description = "Open the model picker with your message back in the composer." },
    .{ .label = "Cancel this turn", .description = "Stop this request." },
};

fn outOfCreditsChoice(worker: anytype, label: []const u8) agent_runtime.OutOfCreditsChoice {
    if (std.mem.eql(u8, label, out_of_credits_options[0].label)) {
        worker.markBeganWork();
        return .retry;
    }
    if (std.mem.eql(u8, label, out_of_credits_options[1].label)) return .switch_model;
    return .cancel;
}

pub fn Bindings(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        fn appOf(agent: *AppAgent) *App {
            return app_agents_runtime.appOf(App, agent);
        }

        pub fn finishPromptPresentation(app: *App, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
            if (presentation.save_failure) |failure| {
                app_session_runtime.Runtime(App).writeFinishedSaveFailureNotice(app, failure) catch |err| {
                    return .{ .presentation_failed = err };
                };
            }
            if (presentation.summary) |summary| {
                _ = app.shell.appendTurnSummaryEntry(app.alloc, summary) catch |err| {
                    return .{ .presentation_failed = err };
                };
            }
            return .committed;
        }

        pub fn agentRuntimeDeps(app: *App, agent: *AppAgent) agent_runtime.AgentRuntimeDeps {
            var deps: agent_runtime.AgentRuntimeDeps = .{
                .ctx = @ptrCast(agent),
                .agent_stream_provider = if (comptime @hasDecl(App, "agentStreamProvider"))
                    app.agentStreamProvider(agent)
                else
                    agent_stream_provider.unavailable_provider,
                .cooperative_transport_pulse = if (comptime @hasDecl(App, "cooperativeTransportPulse")) .{
                    .ctx = @ptrCast(agent),
                    .run = cooperativeTransportPulse,
                } else null,
                .tool_registry = if (comptime @hasDecl(App, "toolRegistry")) app.toolRegistry(agent) else .{},
                .context_registry = if (comptime @hasDecl(App, "contextRegistry")) app.contextRegistry() else null,
                .context_enabled = if (comptime @hasField(App, "context_enabled")) app.context_enabled else false,
                .image_folder_rules = comptime agents.hasAgentField(App, "pending_images"),
                .snapshot_root_permission_mode = if (comptime @hasField(App, "permission_engine"))
                    agentSnapshotRootPermissionMode
                else
                    null,
                .finalize_turn = agentFinalizeTurn,
                .take_steering_boundary = if (comptime @hasDecl(@TypeOf(agent.worker), "takeSteeringBoundary")) agentTakeSteeringBoundary else null,
                .wait_for_handoff_mail = if (comptime @hasField(App, "child_handoffs") and @hasDecl(@TypeOf(agent.worker), "waitForJoinedMail")) agentWaitForHandoffMail else null,
                .append_runtime_context = agentAppendRuntimeContext,
                .append_static_context = agentAppendStaticContext,
                .snapshot_mcp_definition = agentSnapshotMcpDefinition,
                .resolve_unselected_mcp_tool = if (comptime @hasDecl(App, "resolveUnselectedMcpTool")) agentResolveUnselectedMcpTool else null,
                .check_tool_availability = agentCheckToolAvailability,
                .validate_tool_call_texts = agentValidateToolCallTexts,
                .request_tool_permission = agentRequestToolPermission,
                .request_prepared_file_mutation_permission = agentRequestPreparedFileMutationPermission,
                .resolve_tool_action_display_target = if (comptime @hasDecl(App, "resolveToolActionDisplayTarget"))
                    agentResolveToolActionDisplayTarget
                else
                    null,
                .resolve_command_placement = if (comptime @hasDecl(App, "resolveCommandPlacement"))
                    agentResolveCommandPlacement
                else
                    null,
                .describe_tool_action = agentDescribeToolAction,
                .describe_tool_action_completed = agentDescribeToolActionCompleted,
                .describe_tool_action_denied = agentDescribeToolActionDenied,
                .subagent_status_renderer = subagentStatusRenderer(agent),
                .permission_target_for_call = agentPermissionTargetForCall,
                .execute_tool_call = agentExecuteToolCall,
                .publish_committed_file_handoff = agentPublishCommittedFileHandoff,
                .propagate_history_turn = agentPropagateHistoryTurn,
                .commit_context_compaction = .{ .commit = agentCommitContextCompaction },
                .compaction_activity = if (comptime @hasDecl(@TypeOf(agent.worker), "beginCompactionActivity")) .{
                    .begin = beginCompactionActivity,
                    .running = runCompactionActivity,
                    .settle = settleCompactionActivity,
                    .written = if (comptime @hasDecl(@TypeOf(agent.worker), "writtenCompactionActivity")) writtenCompactionActivity else null,
                    .asked = if (comptime @hasDecl(@TypeOf(agent.worker), "askedCompactionActivity")) askedCompactionActivity else null,
                } else null,
                .append_turn_piece = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null)
                        agentAppendTurnPiece
                    else if (comptime runtime_profile.allows(App, .js_host_sessions))
                        agentSaveJsHostTurnPiece
                    else
                        null
                else
                    null,
                .record_usage = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) agentRecordUsage else null
                else
                    null,
                .save_prompt_images = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) agentSavePromptImages else null
                else
                    null,
                .start_workspace_capture = if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported)
                    if (agent.session_persistence.v2 != null and agent.session_persistence.workspace_capture) agentStartWorkspaceCapture else null
                else
                    null,
                .reach_workspace = if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported)
                    if (agent.session_persistence.v2 != null and agent.session_persistence.workspace_capture) agentReachWorkspace else null
                else
                    null,
                .save_recovery_record = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) agentSaveRecoveryRecord else null
                else
                    null,
                .session_log_turns = if (comptime agents.hasAgentField(App, "session_persistence"))
                    agent.session_persistence.v2 != null
                else
                    false,
                .mark_turn_yielded = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) agentMarkTurnYielded else null
                else
                    null,
                .hold_for_restart = if (comptime agents.hasAgentField(App, "session_persistence") and runtime_profile.allows(App, .auto_upgrade))
                    if (agent.session_persistence.v2 != null) agentHoldForRestart else null
                else
                    null,
                .propagate_grant = agentPropagateGrant,
                .push_event = agentPushEvent,
                .push_text = agentPushText,
                .push_tool_lifecycle = agentPushToolLifecycle,
                .push_diff_block = agentPushDiffBlock,
                .push_system_notice = agentPushSystemNotice,
                .push_hook_notice = agentPushHookNotice,
                .push_interactive_notice = agentPushInteractiveNotice,
                .push_context_notice = agentPushContextNotice,
                .push_session_notice = agentPushSessionNotice,
                .push_route_recovery_status = agentPushRouteRecoveryStatus,
                .save_route_recovery_status = agentSaveRouteRecoveryStatus,
                .restore_failed_prompt = agentRestoreFailedPrompt,
                .withdraw_accepted_input = if (comptime runtime_profile.allows(App, .durable_sessions) and agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) agentWithdrawAcceptedInput else null
                else
                    null,
                .push_command_output_complete = agentPushCommandOutputComplete,
                .push_http_error = agentPushHttpError,
                .refresh_gateway_credential = if (comptime @hasField(App, "auth"))
                    refreshGatewayCredential
                else
                    null,
                .ask_out_of_credits = if (comptime @hasDecl(@TypeOf(agent.worker), "requestRouteRecoveryAnswerBlocking"))
                    agentAskOutOfCredits
                else
                    null,
                .ask_daily_limit = if (comptime @hasDecl(@TypeOf(agent.worker), "requestRouteRecoveryAnswerBlocking"))
                    agentAskDailyLimit
                else
                    null,
                .continue_selection = if (comptime provider_runtime.supported(App)) agentContinueSelection else null,
                .stored_sign_in_resumed = if (comptime @hasDecl(@TypeOf(agent.worker), "markBeganWork"))
                    agentStoredSignInResumed
                else
                    null,
                .available_model_capabilities = agentAvailableModelCapabilities,
                .resolve_model_capabilities = agentResolveModelCapabilities,
                .read_capabilities_for_launch_effort = if (comptime @hasDecl(App, "resolveModelCapabilitiesForLaunchEffort"))
                    agentReadCapabilitiesForLaunchEffort
                else
                    null,
                .settle_launch_effort = if (comptime @hasDecl(@TypeOf(agent.worker), "settleLaunchEffort"))
                    agentSettleLaunchEffort
                else
                    null,
                .model_catalog_failure = agentModelCatalogFailure,
                .format_tool_execution_error = agentFormatToolExecutionError,
                .record_tool_call_rejected = agentRecordToolCallRejected,
                .record_tool_call_failed = agentRecordToolCallFailed,
                .report_usage = agentReportUsage,
                .report_inner_tool_usage = agentReportInnerToolUsage,
                .diff_marker_styles = .{
                    .added = ui_render.diff_added_marker_style,
                    .removed = ui_render.diff_removed_marker_style,
                },
            };
            if (comptime @hasDecl(App, "releaseAgentTerminalLease")) {
                deps.release_agent_terminal_lease = agentReleaseTerminalLease;
            }
            if (comptime @hasDecl(App, "stopSteeringDetachedCommands")) {
                deps.turn_ends_by_explicit_cancel = agentTurnEndsByExplicitCancel;
                deps.stop_steering_detached_commands = agentStopSteeringDetachedCommands;
            }
            return deps;
        }

        fn agentReleaseTerminalLease(ctx: *anyopaque, session_id: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.releaseAgentTerminalLease(agent, session_id);
        }

        fn agentTurnEndsByExplicitCancel(ctx: *anyopaque, turn_id: u64) bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.turnEndsByExplicitCancel(turn_id);
        }

        fn agentStopSteeringDetachedCommands(ctx: *anyopaque, turn_id: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return appOf(agent).stopSteeringDetachedCommands(agent, turn_id);
        }

        fn refreshGatewayCredential(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
            source: credentials.Source,
            mode: auth_runtime.CredentialRefreshMode,
            expected_account_id: ?[]const u8,
            rejected_token: ?[]const u8,
        ) !?agent_runtime.RefreshedGatewayCredential {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            if (mode == .if_needed and auth_runtime.requestPathCredentialVerifiedRecently(source)) {
                debug_trace.logf("auth", "credential refresh skipped source={t} reason=verified_recently", .{source});
                return null;
            }
            var refreshed = (try auth_runtime.refreshCredentialForAccount(
                app.auth.oauthTransport(),
                std.heap.c_allocator,
                source,
                mode,
                expected_account_id,
                rejected_token,
            )) orelse return null;
            var owns_refreshed = true;
            defer if (owns_refreshed) refreshed.deinit(std.heap.c_allocator);
            if (comptime @hasField(@TypeOf(app.auth), "sign_in_flow")) {
                if (mode == .stored and app.auth.sign_in_flow.savedToken(refreshed.token)) {
                    debug_trace.logf("auth", "stored login skipped source={t} reason=saved_by_this_session", .{source});
                    return null;
                }
            }
            if (app.auth.preparedCredentialChange(refreshed) == .authority) {
                return error.CredentialAuthorityChanged;
            }

            const worker_token = try alloc.dupe(u8, refreshed.token);
            errdefer secret.zeroAndFree(alloc, worker_token);
            const worker_team = if (refreshed.gatewayTeam()) |team| try alloc.dupe(u8, team) else null;
            errdefer if (worker_team) |team| alloc.free(team);
            const worker_team_label = if (refreshed.team_slug) |slug| try alloc.dupe(u8, slug) else null;
            errdefer if (worker_team_label) |label| alloc.free(label);
            try app_worker_runtime.Runtime(App).pushOwnedEvent(app, agent, .{
                .credential_refreshed = refreshed,
            });
            owns_refreshed = false;
            return .{
                .token = worker_token,
                .gateway_team = worker_team,
                .gateway_team_label = worker_team_label,
            };
        }

        pub fn modelCapabilityResolver(agent: *AppAgent) model_capabilities.Resolver {
            return .{
                .ctx = @ptrCast(agent),
                .resolve_fn = agentResolveModelCapabilities,
            };
        }

        pub fn modelOverrideResolver(agent: *AppAgent) subagent_tool_host.ModelOverrideResolver {
            return .{
                .context = @ptrCast(agent),
                .resolve_fn = resolveSubagentModelOverride,
            };
        }

        pub fn semanticPresentationSink(agent: *AppAgent) agent_runtime.SemanticPresentationSink {
            return .{
                .ctx = @ptrCast(agent),
                .table = agentPushTable,
                .code_block = agentPushCodeBlock,
                .thematic_rule = agentPushThematicRule,
                .assistant_tail = agentPushAssistantTail,
                .paced_steps = true,
            };
        }

        pub fn pacerPausedByPrompt(app: *const App, agent: *const AppAgent) bool {
            const approval = if (comptime agents.hasAgentField(App, "approval_prompt"))
                agent.approval_prompt.isActive()
            else
                false;
            const question = if (comptime agents.hasAgentField(App, "question_prompt"))
                agent.question_prompt.isActive()
            else
                false;
            const api_key = if (comptime @hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "apiKeyEntryActive"))
                app.auth.apiKeyEntryActive()
            else
                false;
            return approval or question or api_key;
        }

        pub fn workerEventHandlers(agent: *AppAgent) app_worker_runtime.WorkerEventHandlers {
            return .{
                .ctx = @ptrCast(agent),
                .tool_lifecycle = worker_tool_lifecycle_presenter(agent),
                .write_user_prompt = workerBridgeWriteUserPrompt,
                .write_user_prompt_with_skill_bindings = workerBridgeWriteUserPromptWithSkillBindings,
                .append_text = workerBridgeAppendText,
                .append_table = workerBridgeAppendTable,
                .append_code_block = workerBridgeAppendCodeBlock,
                .append_thematic_rule = workerBridgeAppendThematicRule,
                .append_assistant_tail = workerBridgeAppendAssistantTail,
                .drain_assistant_text = workerBridgeDrainAssistantText,
                .hold_model_call = workerBridgeHoldModelCall,
                .open_model_picker = workerBridgeOpenModelPicker,
                .open_google_api_key_picker = workerBridgeOpenGoogleApiKeyPicker,
                .semantic_notice = workerBridgeSemanticNotice,
                .credential_refreshed = workerBridgeCredentialRefreshed,
                .command_output = workerBridgeCommandOutput,
                .command_output_complete = workerBridgeCommandOutputComplete,
                .diff_block = workerBridgeDiffBlock,
                .context_compaction = workerBridgeContextCompaction,
                .append_history_turn = workerBridgeAppendHistoryTurn,
                .session_grant = workerBridgeSessionGrant,
                .error_text = workerBridgeErrorText,
            };
        }

        pub fn worker_tool_lifecycle_presenter(
            agent: *AppAgent,
        ) activity_runtime.LifecyclePresenter {
            return .{
                .ctx = @ptrCast(agent),
                .snapshot_fn = worker_tool_lifecycle_snapshot,
                .record_fn = worker_tool_lifecycle_record,
                .apply_fn = worker_apply_tool_lifecycle,
                .finish_batch_fn = worker_finish_tool_lifecycle_batch,
            };
        }

        fn worker_tool_lifecycle_snapshot(
            raw_ctx: *anyopaque,
        ) activity_runtime.LifecycleSnapshot {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            return .{
                .finalized_turn_watermark = app.shell.finalizedToolTurnWatermark(),
                .active_tool_count = app.shell.activeToolActivityCount(),
                .focused_entry_id = app.shell.focusedToolEntryId(),
                .focused_activity_kind = app.shell.focusedToolActivityKind(),
                .activity = app.shell.activityProjection(),
            };
        }

        fn worker_tool_lifecycle_record(
            raw_ctx: *anyopaque,
            id: types.ToolLifecycleId,
        ) ?activity_runtime.ToolPresentationRecord {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            return app.shell.toolActivityRecord(id);
        }

        fn worker_apply_tool_lifecycle(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
            event: types.ToolLifecycleEvent,
        ) !activity_runtime.LifecycleTransition {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            const previous_focused_entry_id = app.shell.focusedToolEntryId();
            const preserve_normal_buffer_anchor = if (comptime @hasField(App, "terminal"))
                app.terminal.alternate_screen_owner != .none
            else
                false;
            const applied_activity_kind = if (preserve_normal_buffer_anchor)
                try app.shell.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event)
            else
                try app.shell.applyToolLifecycle(alloc, event);
            if (comptime @hasField(App, "workspace_root")) switch (event) {
                .authoritative_started => |started| {
                    const workspace_root = if (comptime @hasDecl(App, "workspaceHostInfo"))
                        if (app.workspaceHostInfo()) |info| info.root() else app.workspace_root
                    else
                        app.workspace_root;
                    const sessions: ?tool_presentation.LiveSessions = if (comptime @hasField(App, "terminal_client") and agents.hasAgentField(App, "managed_executions"))
                        .{ .terminal_client = &app.terminal_client, .managed_executions = &agent.managed_executions }
                    else
                        null;
                    app.shell.nameStartedCommand(alloc, app.toolRegistry(agent), workspace_root, sessions, started);
                },
                else => {},
            };
            return .{
                .previous_focused_entry_id = previous_focused_entry_id,
                .snapshot = worker_tool_lifecycle_snapshot(raw_ctx),
                .applied_activity_kind = applied_activity_kind,
                .terminal_record = switch (event) {
                    .terminal => |terminal| app.shell.toolActivityRecord(terminal.id),
                    .provisional, .authoritative_started, .progress, .turn_finished => null,
                },
            };
        }

        fn worker_finish_tool_lifecycle_batch(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            try app.shell.finishLifecycleBatch(alloc);
        }

        pub fn onCommandOutputChunk(ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (agent.worker.worker_cancel_requested.load(.seq_cst)) return;
            try app_worker_runtime.Runtime(App).pushCommandOutput(app, agent, lifecycle_id, stream, chunk);
        }

        pub fn onMcpProgress(ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var label_buf: [512]u8 = undefined;
            const label = std.mem.print(
                &label_buf,
                "{s}● {s}{s}",
                .{ ui_render.bold_style, text, reset_style },
            ) catch ui_render.bold_style ++ "● MCP progress" ++ reset_style;
            app_worker_runtime.Runtime(App).pushToolLifecycle(app, agent, .{ .progress = .{
                .id = lifecycle_id,
                .text = label,
            } }) catch |err| {
                debug_trace.logf("mcp", "failed to publish MCP tool progress err={s}", .{@errorName(err)});
                return;
            };
            debug_trace.logf("mcp", "queued MCP tool progress turn_id={d}", .{lifecycle_id.turn_id});
        }

        pub fn onToolProgress(ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app_worker_runtime.Runtime(App).pushToolLifecycle(app, agent, .{ .progress = .{
                .id = lifecycle_id,
                .text = text,
            } }) catch |err| {
                debug_trace.logf("subagent", "failed to publish subagent progress err={s}", .{@errorName(err)});
            };
        }

        pub fn pushNestedToolLifecycle(ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_worker_runtime.Runtime(App).pushToolLifecycle(appOf(agent), agent, event);
        }

        pub fn saveNestedBridgeCall(ctx: *anyopaque, record: types.BridgeCallRecord) !void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).saveBridgeCall(agent, record);
        }

        fn renderSubagentStatusLine(ctx: *anyopaque, buf: []u8, status: types.SubagentStatus) []const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const show_context = if (comptime @hasField(App, "statusline_context")) app.statusline_context else false;
            const show_session = if (comptime @hasField(App, "statusline_session")) app.statusline_session else false;
            var items: ui_render.StatuslineItems = .{
                .context_used = if (show_context) status.input_tokens else 0,
                .context_total = if (show_context) status.context_window else null,
                .session_title = if (show_session) status.session_title else null,
            };
            if (comptime @hasField(App, "workspace_identity")) {
                if (app.workspace_identity.enabled) {
                    const identity = app.workspace_identity.snapshot();
                    items.workspace_label = identity.workspace_label;
                    items.git_branch = identity.git_branch;
                }
            }
            const caps = if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf"))
                app.resolvedModelCapabilitiesOf(agent, status.model)
            else
                model_capabilities.resolveForApp(App, app, status.model);
            return ui_render.buildSessionStatusLine(
                status.model,
                model_capabilities.effectiveEffort(caps, status.effort),
                caps.supports_reasoning,
                items,
                ui_render.subagent_status_width,
                buf,
            );
        }

        pub fn subagentStatusRenderer(agent: *AppAgent) types.SubagentStatusRenderer {
            return .{ .ctx = agent, .render_fn = renderSubagentStatusLine };
        }

        pub fn onWebSearchProgress(ctx: *anyopaque, call_id: []const u8, progress: types.WebSearchProgress) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app_worker_runtime.Runtime(App).pushWebSearchProgress(app, agent, call_id, progress) catch {};
        }

        pub fn onWebFetchProgress(ctx: *anyopaque, call_id: []const u8, progress: types.WebFetchProgress) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app_worker_runtime.Runtime(App).pushWebFetchProgress(app, agent, call_id, progress) catch {};
        }

        pub fn onInnerToolUsage(ctx: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void {
            agentReportInnerToolUsage(ctx, tool_name, usage);
        }

        fn agentAppendRuntimeContext(ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.appendRuntimeContextMessage(agent, arena, model, messages);
        }

        fn cooperativeTransportPulse(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.cooperativeTransportPulse(agent);
        }

        fn agentFinalizeTurn(ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try agent.worker.pushTurnFinished(std.heap.c_allocator, .{
                .turn_id = turn_id,
                .outcome = outcome,
                .disposition = disposition,
            });
        }

        fn agentWaitForHandoffMail(ctx: *anyopaque, turn_id: u64, bound_ms: i64) agent_runtime.AgentRuntimeDeps.HandoffMailWait {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const io = io_mod.getIo();
            const until: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(bound_ms) });
            var waited = false;
            while (app_agents_runtime.Runtime(App).handoffMailWaiting(app, agent)) {
                if (!std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, until)) return .timed_out;
                waited = true;
                switch (agent.worker.waitForJoinedMail(turn_id, .{ .deadline = until })) {
                    .joined => return .joined,
                    .behind => return .delivered,
                    .closed => return .closed,
                    .interrupted => return .interrupted,
                    .timed_out => return .timed_out,
                    .woken => {},
                }
            }
            return if (waited) .delivered else .none;
        }

        fn agentTakeSteeringBoundary(
            ctx: *anyopaque,
            arena: std.mem.Allocator,
            turn_id: u64,
            kind: worker_runtime.SteeringBoundaryKind,
        ) !worker_runtime.SteeringBoundaryResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const result = try agent.worker.takeSteeringBoundary(
                std.heap.c_allocator,
                turn_id,
                kind,
            );
            return switch (result) {
                .continue_turn => |owned| .{
                    .continue_turn = try copyOwnedSteering(arena, owned),
                },
                .none => .none,
                .handoff => .handoff,
                .interrupt => .interrupt,
            };
        }

        fn copyOwnedSteering(arena: std.mem.Allocator, owned: []worker_runtime.SteeringMessage) ![]worker_runtime.SteeringMessage {
            if (owned.len == 0) return &.{};
            defer worker_runtime.freeSteeringMessages(std.heap.c_allocator, owned);
            const result = try arena.alloc(worker_runtime.SteeringMessage, owned.len);
            for (owned, result) |message, *dest| dest.* = .{ .text = try arena.dupe(u8, message.text), .author = message.author, .input_id = message.input_id };
            return result;
        }

        fn agentAppendStaticContext(ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "appendStaticContextMessage")) {
                try app.appendStaticContextMessage(agent, arena, messages);
            }
        }

        fn agentModelCatalogFailure(ctx: *anyopaque) ?model_catalog.FailureCategory {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "modelCacheFailure")) {
                return app.modelCacheFailure();
            }
            return null;
        }

        fn resolveSubagentModelOverride(ctx: ?*anyopaque, alloc: Allocator, raw_model: []const u8) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx.?));
            const app = appOf(agent);
            if (comptime !@hasDecl(App, "providerSet")) return .no_catalog;
            if (!app.providerSet().select(provider_runtime.providerOf(app, agent)).capabilities.authoritative_model_catalog) return .no_catalog;
            if (comptime @hasDecl(App, "resolveModelCapabilitiesForRequest")) {
                _ = app.resolveModelCapabilitiesForRequest(agent, raw_model) catch return .no_catalog;
            }
            if (comptime @hasDecl(App, "snapshotCachedModelIds")) {
                var ids = (try app.snapshotCachedModelIds(alloc)) orelse return .no_catalog;
                defer {
                    for (ids.items) |id| alloc.free(id);
                    ids.deinit(alloc);
                }
                return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
            }
            return .no_catalog;
        }

        fn agentReadCapabilitiesForLaunchEffort(ctx: *anyopaque, model: []const u8) model_capabilities.ResolveError!model_capabilities.CatalogRead {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return appOf(agent).resolveModelCapabilitiesForLaunchEffort(agent, model);
        }

        fn agentSettleLaunchEffort(ctx: *anyopaque, effort: types.ReasoningEffort) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.settleLaunchEffort(effort);
            app_worker_runtime.Runtime(App).pushEvent(appOf(agent), agent, .{ .launch_effort_settled = effort }) catch |err|
                debug_trace.logf("effort", "launch effort settle event dropped effort={s} err={s}", .{ effort.label(), @errorName(err) });
        }

        fn agentResolveModelCapabilities(ctx: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime runtime_profile.allows(App, .cooperative_agent)) {
                const settings = agent.worker.effectiveAgentTurnSettings();
                if (settings.fast_mode or settings.ultrafast_mode) {
                    if (agent.worker.isCancelRequested()) return error.Cancelled;
                    app.ensureModelCache();
                    app.cooperativeTransportPulse(agent) catch |err| {
                        debug_trace.logf("gateway", "model catalog transport pulse failed err={s}", .{@errorName(err)});
                        return error.Cancelled;
                    };
                    if (agent.worker.isCancelRequested()) return error.Cancelled;
                }
            }
            if (comptime @hasDecl(App, "resolveModelCapabilitiesForRequest")) {
                return app.resolveModelCapabilitiesForRequest(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf")) {
                return app.resolvedModelCapabilitiesOf(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilities")) {
                return app.resolvedModelCapabilities(model);
            }
            if (comptime @hasDecl(App, "providerSet")) {
                return app.providerSet().select(provider_runtime.providerOf(app, agent)).fallbackModelCapabilities(model);
            }
            return model_capabilities.capabilitiesForModel(model);
        }

        fn agentContinueSelection(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?agent_runtime.CurrentSelection {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (comptime !@hasDecl(@TypeOf(agent.worker), "takeContinueSelection")) return null;
            const selection = agent.worker.takeContinueSelection() orelse return null;
            return .{ .provider = selection.provider, .model = try alloc.dupe(u8, selection.modelText()) };
        }

        pub fn agentAvailableModelCapabilities(ctx: *anyopaque, model: []const u8) model_capabilities.Capabilities {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf")) {
                return app.resolvedModelCapabilitiesOf(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilities")) {
                return app.resolvedModelCapabilities(model);
            }
            if (comptime @hasDecl(App, "providerSet")) {
                return app.providerSet().select(provider_runtime.providerOf(app, agent)).fallbackModelCapabilities(model);
            }
            return model_capabilities.capabilitiesForModel(model);
        }

        fn agentRequestToolPermission(ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.requestToolPermissionSyncWithAdvertised(agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json);
        }

        fn agentSnapshotRootPermissionMode(ctx: *anyopaque) PermissionMode {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode;
        }

        fn agentRequestPreparedFileMutationPermission(ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.requestPreparedFileMutationPermissionSyncWithAdvertised(agent, arena, call, prepared, review_turn, permission_mode, local_grants, live_authority, advertised_dynamic_tool_names);
        }

        fn agentSnapshotMcpDefinition(ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "snapshotMcpDefinition")) {
                return app.snapshotMcpDefinition(agent, arena, name, known);
            }
            return .unavailable;
        }

        fn agentResolveUnselectedMcpTool(ctx: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveUnselectedMcpTool(agent, arena, name);
        }

        fn agentValidateToolCallTexts(ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.validateToolCallTexts(agent, arena, call);
        }

        fn agentCheckToolAvailability(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.checkToolAvailability(agent, arena, call);
        }

        fn agentResolveToolActionDisplayTarget(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveToolActionDisplayTarget(agent, arena, call);
        }

        fn agentResolveCommandPlacement(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveCommandPlacement(agent, arena, call);
        }

        fn agentDescribeToolAction(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionWithAdvertised(agent, arena, call, display_target, advertised_dynamic_tool_names);
        }

        fn agentDescribeToolActionCompleted(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionCompletedWithAdvertised(agent, arena, call, display_target, advertised_dynamic_tool_names);
        }

        fn agentDescribeToolActionDenied(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionDeniedWithAdvertised(agent, arena, call, display_target, label, advertised_dynamic_tool_names);
        }

        fn agentPermissionTargetForCall(ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.permissionTargetForCallWithAdvertised(agent, arena, call, advertised_dynamic_tool_names);
        }

        fn agentExecuteToolCall(
            ctx: *anyopaque,
            request: agent_runtime.ToolExecutionRequest,
        ) !ToolExecutionResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.executeToolCallWithAdvertised(agent, request);
        }

        fn agentRecordToolCallRejected(
            ctx: *anyopaque,
            _: Allocator,
            call: ToolCall,
            model_output: []const u8,
            _: ?[]const u8,
            _: ?[]const u8,
        ) !void {
            _ = ctx;
            diagnostics.recordToolCallResult(.{
                .name = call.name,
                .arguments_json = call.arguments_json,
                .model_output = model_output,
                .outcome = .rejected,
                .started_at_ms = io_mod.milliTimestamp(),
                .call_id = call.id,
            });
        }

        fn agentRecordToolCallFailed(
            ctx: *anyopaque,
            _: Allocator,
            call: ToolCall,
            model_output: []const u8,
            _: ?[]const u8,
            _: ?[]const u8,
        ) !void {
            _ = ctx;
            diagnostics.recordToolCallResult(.{
                .name = call.name,
                .arguments_json = call.arguments_json,
                .model_output = model_output,
                .outcome = .tool_failed,
                .started_at_ms = io_mod.milliTimestamp(),
                .call_id = call.id,
            });
        }

        fn agentPublishCommittedFileHandoff(
            ctx: *anyopaque,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondaryPublicationReport {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return .{
                .diff = publishCommittedDiff(app, agent, handoff),
                .tracker = publishCommittedTracker(app, agent, handoff),
            };
        }

        fn publishCommittedDiff(
            app: *App,
            agent: *AppAgent,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondarySinkOutcome {
            const payload = preparedDiffPayload(
                std.heap.c_allocator,
                handoff,
            ) catch |err| {
                debug_trace.logf(
                    "tool",
                    "committed file diff projection failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            app_worker_runtime.Runtime(App).pushDiffBlock(app, agent, payload) catch |err| {
                diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
                debug_trace.logf(
                    "tool",
                    "committed file diff publication failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            return .published;
        }

        fn publishCommittedTracker(
            app: *App,
            agent: *AppAgent,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondarySinkOutcome {
            if (comptime !agents.hasAgentField(App, "change_tracker")) return .skipped;

            const path = app.alloc.dupe(u8, handoff.tracker.raw_path) catch |err| {
                debug_trace.logf(
                    "tool",
                    "committed file tracker path clone failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            const previous_content = if (handoff.tracker.previous_content) |content|
                app.alloc.dupe(u8, content) catch |err| {
                    app.alloc.free(path);
                    debug_trace.logf(
                        "tool",
                        "committed file tracker preimage clone failed err={s}",
                        .{@errorName(err)},
                    );
                    return .failed;
                }
            else
                null;
            agent.change_tracker.pushOperation(app.alloc, .{
                .kind = switch (handoff.tracker.kind) {
                    .write => change_tracker_mod.OperationKind.write,
                    .edit => change_tracker_mod.OperationKind.edit,
                },
                .path = path,
                .previous_content = previous_content,
                .timestamp_ms = handoff.tracker.committed_at_ms,
            }) catch |err| {
                app.alloc.free(path);
                if (previous_content) |content| app.alloc.free(content);
                debug_trace.logf(
                    "tool",
                    "committed file tracker publication failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            return .published;
        }

        fn agentPropagateHistoryTurn(ctx: *anyopaque, turn: HistoryTurn) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).propagateHistoryTurn(app, agent, turn, agent.session.max_history_turns);
        }

        fn beginCompactionActivity(ctx: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.beginCompactionActivity(origin, turn_id);
        }

        fn runCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.runCompactionActivity(id, stage);
        }

        fn askedCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.askedCompactionActivity(id);
        }

        fn writtenCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, percent: u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.writtenCompactionActivity(id, percent);
        }

        fn settleCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.settleCompactionActivity(id, feedback);
            if (feedback.outcome == .succeeded) pushCompactionDoneNotice(agent, id);
        }

        fn pushCompactionDoneNotice(agent: *AppAgent, id: compaction_activity.OperationId) void {
            if (comptime !@hasDecl(@TypeOf(agent.worker), "compactionActivitySnapshot")) return;
            const op = agent.worker.compactionActivitySnapshot().operation orelse {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=no_operation", .{});
                return;
            };
            if (op.id != id) {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=superseded", .{});
                return;
            }
            var buf: [64]u8 = undefined;
            const body = activity_status.compactionDoneNotice(&buf, op) orelse {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=no_line", .{});
                return;
            };
            app_worker_runtime.Runtime(App).pushSemanticNotice(appOf(agent), agent, .{
                .topic = "",
                .tone = .success,
                .body = body,
            }) catch |err| debug_trace.logf("compaction", "event=compaction_notice_dropped reason={t}", .{err});
        }

        fn agentCommitContextCompaction(
            ctx: *anyopaque,
            summary: types.CompactedSummaryHistoryTurn,
            active_prefix: ?types.AssistantHistoryTurn,
            retained_from: ?types.ContextHistoryCut,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (comptime runtime_profile.allows(App, .cooperative_agent)) {
                try agent.worker.publishContextCompaction(std.heap.c_allocator, .{
                    .summary = summary,
                    .active_prefix = active_prefix,
                    .retained_from = retained_from,
                    .max_history_turns = agent.session.max_history_turns,
                }, @ptrCast(agent), workerBridgeContextCompaction);
                return;
            }
            try app_worker_runtime.Runtime(App).commitContextCompaction(
                agent,
                summary,
                active_prefix,
                retained_from,
                agent.session.max_history_turns,
            );
        }

        fn agentAppendTurnPiece(ctx: *anyopaque, progress: agent_runtime.TurnProgress) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).appendTurnPiece(agent, progress);
        }

        fn agentSaveJsHostTurnPiece(ctx: *anyopaque, progress: agent_runtime.TurnProgress) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            app_session_runtime.Runtime(App).saveJsHostTurnPiece(appOf(agent), agent, progress);
        }

        fn agentSaveRecoveryRecord(ctx: *anyopaque, record: types.RecoveryRecordWrite) anyerror!bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return app_session_runtime.Runtime(App).saveRecoveryRecord(agent, record);
        }

        fn agentMarkTurnYielded(ctx: *anyopaque) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).markTurnYielded(agent);
        }

        fn agentHoldForRestart(ctx: *anyopaque) agent_runtime.AgentRuntimeDeps.RestartHoldEnd {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.holdForRestart();
        }

        fn agentRecordUsage(ctx: *anyopaque, usage: types.Usage) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).recordUsage(agent, usage);
        }

        fn agentSavePromptImages(ctx: *anyopaque, alloc: std.mem.Allocator, images: []types.ImageAttachment) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).savePromptImages(agent, alloc, images);
        }

        fn agentStartWorkspaceCapture(ctx: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            app_session_runtime.Runtime(App).startWorkspaceCapture(appOf(agent), agent, fresh, step);
        }

        fn agentReachWorkspace(ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            app_session_runtime.Runtime(App).reachWorkspace(appOf(agent), agent, dir, tool_name);
        }

        fn agentPropagateGrant(ctx: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).propagateGrant(app, agent, tool_name, target_path, shell_epoch);
        }

        fn agentPushEvent(ctx: *anyopaque, event: WorkerEvent) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var owned_event = event;
            if (event == .finish_prompt) {
                var finished = event.finish_prompt;
                if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported) {
                    if (app_session_runtime.Runtime(App).endWorkspaceCapture(app, agent)) |token| finished.capture_turn = @backingInt(token);
                }
                if (comptime @hasDecl(@TypeOf(agent.worker), "handoffActivePromptSnapshots")) {
                    finished.snapshot_file_ownership =
                        try agent.worker.handoffActivePromptSnapshots(std.heap.c_allocator);
                }
                owned_event = .{ .finish_prompt = finished };
            }
            defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, owned_event);
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, owned_event);
        }

        fn agentPushText(ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            switch (emission) {
                .assistant_started => try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                    .assistant_presentation = .attempt_start,
                }),
                .assistant_source => {},
                .assistant_rendered => |text| try app_worker_runtime.Runtime(App).pushText(app, agent, text),
                .assistant_restarted => |text| try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                    .assistant_presentation = .{ .attempt_restart = @constCast(text) },
                }),
                .operational, .turn_failure, .saved_reply => |text| {
                    try app_worker_runtime.Runtime(App).pushText(app, agent, text);
                    try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                        .assistant_presentation = .operational_text_shown,
                    });
                },
            }
        }

        fn agentPushTable(ctx: *anyopaque, table: assistant_presentation.TablePayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushTable(app, agent, table);
            var owned = table;
            owned.deinit(std.heap.c_allocator);
        }

        fn agentPushCodeBlock(ctx: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushCodeBlock(app, agent, block);
            var owned = block;
            owned.deinit(std.heap.c_allocator);
        }

        fn agentPushThematicRule(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushThematicRule(app, agent);
        }

        fn agentPushAssistantTail(ctx: *anyopaque, alloc: std.mem.Allocator, events: []assistant_presentation.Event) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushAssistantTail(app, agent, events);
            assistant_presentation.freeEventSlice(alloc, events);
        }

        fn agentPushToolLifecycle(
            ctx: *anyopaque,
            event: types.ToolLifecycleEvent,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushToolLifecycle(app, agent, event);
        }

        fn agentPushDiffBlock(ctx: *anyopaque, payload: agent_runtime.DiffEntryPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            errdefer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
            try app_worker_runtime.Runtime(App).pushDiffBlock(app, agent, payload);
        }

        fn agentPushSystemNotice(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "",
                .tone = .neutral,
                .body = text,
            });
        }

        fn agentPushHookNotice(ctx: *anyopaque, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "hooks",
                .tone = switch (tone) {
                    .neutral => .neutral,
                    .warning => .warning,
                },
                .body = text,
            });
        }

        fn agentPushInteractiveNotice(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, notice);
        }

        fn agentPushContextNotice(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice")) {
                if (!try agent.session.claimContextNotice(std.heap.c_allocator, text)) return;
            }
            const body = try types.renderContextNoticeBody(std.heap.c_allocator, text);
            defer std.heap.c_allocator.free(body);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "context",
                .tone = .warning,
                .body = body,
                .visibility = .full_only,
            });
        }

        fn agentPushSessionNotice(ctx: *anyopaque, topic: []const u8, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice")) {
                if (!try agent.session.claimContextNotice(std.heap.c_allocator, text)) return;
            }
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = topic,
                .tone = .neutral,
                .body = text,
            });
        }

        fn agentPushRouteRecoveryStatus(ctx: *anyopaque, status: types.RouteRecoveryStatus) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .route_recovery_status = status });
        }

        fn agentSaveRouteRecoveryStatus(ctx: *anyopaque, status: types.RouteRecoveryStatus) !void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).saveModelRecovery(agent, status);
        }

        fn agentRestoreFailedPrompt(ctx: *anyopaque, prompt: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .restore_failed_prompt = @constCast(prompt) });
        }

        fn agentWithdrawAcceptedInput(ctx: *anyopaque, input_id: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).withdrawAcceptedInput(agent, input_id);
        }

        fn agentPushCommandOutputComplete(ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushCommandOutputComplete(app, agent, lifecycle_id);
        }

        fn agentPushHttpError(ctx: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
            const message = if (auth_failure) |failure|
                try failure.renderText(std.heap.c_allocator)
            else
                try gateway_error_format.formatHttpErrorMessage(std.heap.c_allocator, status, detail);
            defer std.heap.c_allocator.free(message);
            if (comptime agents.hasAgentField(App, "child_run")) {
                if (agent.child_run) |*run| if (run.turn) |turn| {
                    const masked = try execution_memory.maskTextForDisplay(std.heap.c_allocator, message);
                    defer std.heap.c_allocator.free(masked);
                    turn.setFailureDiagnostic("provider_http_error", masked);
                };
            }
            const label = if (auth_failure) |failure|
                try std.heap.c_allocator.print(
                    "⚠ {s} · {s}",
                    .{
                        message,
                        switch (failure.source) {
                            .fx_login => "Run /login to repair this source.",
                            .chatgpt_subscription => "Reconnect Codex through /login to repair this source.",
                            .grok_subscription => "Reconnect Grok through /login to repair this source.",
                            .google_subscription => "Reconnect Google through /login to repair this source.",
                            .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key => "Run /provider to repair this source.",
                            .host_managed => credentials.host_managed_auth_message,
                            .configured => "Check the connection's auth in ~/.fx/settings.json.",
                        },
                    },
                )
            else
                try std.heap.c_allocator.print("⚠ {s}", .{message});
            defer std.heap.c_allocator.free(label);
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .api_status_text = label });
        }

        fn agentAskOutOfCredits(ctx: *anyopaque) !agent_runtime.OutOfCreditsChoice {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const entry = types.QuestionBatchEntry{
                .question = "Out of credits. What should fx do?",
                .options = &out_of_credits_options,
            };
            const answers = try agent.worker.requestRouteRecoveryAnswerBlocking(std.heap.c_allocator, &.{entry});
            defer if (answers) |owned| {
                for (owned) |label| std.heap.c_allocator.free(label);
                std.heap.c_allocator.free(owned);
            };
            const label = if (answers) |owned| (if (owned.len > 0) owned[0] else "") else "";
            return outOfCreditsChoice(&agent.worker, label);
        }

        fn agentStoredSignInResumed(ctx: *anyopaque) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.markBeganWork();
        }

        fn agentAskDailyLimit(
            ctx: *anyopaque,
            model: []const u8,
            offer_api_key: bool,
        ) !agent_runtime.DailyLimitChoice {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const switch_label = "Switch to another model";
            const api_key_label = "Use a Gemini API key";
            const cancel_label = "Cancel this turn";
            var options_buf: [3]types.QuestionOption = undefined;
            var option_count: usize = 0;
            options_buf[option_count] = .{
                .label = switch_label,
                .description = "Open the model picker with your message back in the composer.",
            };
            option_count += 1;
            if (offer_api_key) {
                options_buf[option_count] = .{
                    .label = api_key_label,
                    .description = "Enter a Gemini API key in /provider google api-key with your message kept in the composer.",
                };
                option_count += 1;
            }
            options_buf[option_count] = .{
                .label = cancel_label,
                .description = "Stop this request.",
            };
            option_count += 1;
            const question = if (model.len > 0)
                try std.heap.c_allocator.print("Daily limit reached for {s}. What should fx do?", .{model})
            else
                try std.heap.c_allocator.dupe(u8, "Daily limit reached. What should fx do?");
            defer std.heap.c_allocator.free(question);
            const entry = types.QuestionBatchEntry{
                .question = question,
                .options = options_buf[0..option_count],
            };
            const answers = try agent.worker.requestRouteRecoveryAnswerBlocking(std.heap.c_allocator, &.{entry});
            defer if (answers) |owned| {
                for (owned) |label| std.heap.c_allocator.free(label);
                std.heap.c_allocator.free(owned);
            };
            const label = if (answers) |owned| (if (owned.len > 0) owned[0] else "") else "";
            if (std.mem.eql(u8, label, switch_label)) return .switch_model;
            if (offer_api_key and std.mem.eql(u8, label, api_key_label)) return .use_api_key;
            return .cancel;
        }

        fn agentFormatToolExecutionError(ctx: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.formatToolExecutionErrorForAgent(arena, tool_name, err);
        }

        fn agentReportUsage(ctx: *anyopaque, usage: types.Usage) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (usage.input_tokens) |input| agents.storeTotal(&agent.total_input_tokens, input);
            if (usage.output_tokens) |output| agents.storeTotal(&agent.total_output_tokens, output);
        }

        fn agentReportInnerToolUsage(ctx: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void {
            if (!std.mem.eql(u8, tool_name, "web_search") and
                !tool_presentation.isProviderSearchAlias(tool_name)) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agents.addTotal(&agent.total_web_search_requests, @as(u64, usage.web_search_requests));
        }

        fn workerBridgeWriteUserPrompt(ctx: *anyopaque, prompt: types.UserTurn) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeUserPromptCard(agent, prompt);
        }

        fn workerBridgeWriteUserPromptWithSkillBindings(
            ctx: *anyopaque,
            prompt: types.UserTurn,
            skill_bindings: []const worker_runtime.SkillBinding,
            skill_display_spans: []const worker_runtime.SkillDisplaySpan,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "writeUserPromptCardWithSkillBindings")) {
                try app.writeUserPromptCardWithSkillBindings(agent, prompt, skill_bindings, skill_display_spans);
            } else {
                try app.writeUserPromptCard(agent, prompt);
            }
        }

        fn workerBridgeAppendText(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.pacer.enqueue(app.alloc, text);
        }

        fn workerBridgeAppendTable(ctx: *anyopaque, table: assistant_presentation.TablePayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            var owned = table;
            var handed_off = false;
            errdefer if (!handed_off) owned.deinit(app.alloc);
            if (comptime @hasDecl(App, "appendAssistantTable")) {
                try app.appendAssistantTable(owned);
                handed_off = true;
                return;
            }
            owned.deinit(app.alloc);
            handed_off = true;
        }

        fn workerBridgeAppendCodeBlock(ctx: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            var owned = block;
            var handed_off = false;
            errdefer if (!handed_off) owned.deinit(app.alloc);
            if (comptime @hasDecl(App, "appendAssistantCodeBlock")) {
                try app.appendAssistantCodeBlock(owned);
                handed_off = true;
                return;
            }
            owned.deinit(app.alloc);
            handed_off = true;
        }

        fn workerBridgeAppendThematicRule(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            if (comptime @hasDecl(App, "appendAssistantThematicRule")) {
                try app.appendAssistantThematicRule();
            }
        }

        fn workerBridgeAppendAssistantTail(ctx: *anyopaque, events: []assistant_presentation.Event) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (events.len == 0 and !app.pacer.hasPendingText() and !app.pacer.hasTail()) {
                assistant_presentation.freeEventSlice(std.heap.c_allocator, events);
                app.shell.clearAssistantTail(app.alloc);
                return;
            }
            const id = app.shell.stageAssistantTail(std.heap.c_allocator, events);
            try app.pacer.setTailAt(app.alloc, id, io_mod.nanoTimestamp());
        }

        fn workerBridgeDrainAssistantText(ctx: *anyopaque) !app_worker_runtime.AssistantTextDrainResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (!pacerPausedByPrompt(app, agent) and app.pacer.hasPending()) {
                return .blocked;
            }
            try app.pacer.flushPresentationAtBoundary(
                app.alloc,
                io_mod.nanoTimestamp(),
                app.pacerCallbacks(),
            );
            return .drained;
        }

        fn workerBridgeHoldModelCall(ctx: *anyopaque, record: types.ModelCallRecord) !bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(app.pacer), "holdModelCall")) {
                return app.pacer.holdModelCall(app.alloc, record);
            }
            return false;
        }

        fn workerBridgeOpenModelPicker(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasField(App, "input_runtime") and
                provider_runtime.supported(App) and
                @hasDecl(App, "modelCompletions"))
            {
                const InputRuntime = @TypeOf(app.input_runtime);
                if (comptime @hasField(InputRuntime, "model_picker_draft")) {
                    if (app.input_runtime.modelPickerHoldingDraft()) |picker| {
                        if (picker == .agent_choice or agent.role != .subagent) return;
                    }
                }
                if (comptime @hasField(App, "model_choice_target")) {
                    if (agent.role == .subagent) {
                        return input_completion_runtime.CompletionRuntime(App).openModelPickerForAgent(app, agent, "worker_model_picker");
                    }
                }
                input_completion_runtime.CompletionRuntime(App).closeComposerMenusForPicker(app, "worker_model_picker");
                app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
                try input_completion_runtime.CompletionRuntime(App).openCurrentModelPicker(app);
            }
        }

        fn workerBridgeOpenGoogleApiKeyPicker(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasField(App, "input_runtime") and
                @hasField(App, "auth") and
                provider_picker_runtime.supported(App))
            {
                const reason = "worker_google_api_key_prompt";
                const InputRuntime = @TypeOf(app.input_runtime);
                if (comptime @hasField(InputRuntime, "model_picker_draft")) {
                    if (app.input_runtime.modelPickerHoldingDraft()) |picker| {
                        if (picker == .agent_choice or agent.role != .subagent) return;
                    }
                }
                input_completion_runtime.CompletionRuntime(App).closeComposerMenusForPicker(app, reason);
                try provider_picker_runtime.Runtime(App).openGoogleApiKeyPrompt(app);
            }
        }

        fn workerBridgeSemanticNotice(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeDomainNotice(notice, true);
        }

        fn workerBridgeCredentialRefreshed(
            ctx: *anyopaque,
            credential: credentials.Credential,
        ) !void {
            if (comptime !@hasField(App, "auth")) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var owned = try credential.clone(app.alloc);
            defer owned.deinit(app.alloc);
            if (app.auth.preparedCredentialChange(owned) == .authority) {
                return error.CredentialAuthorityChanged;
            }
            _ = app.auth.adoptPreparedCredential(app.alloc, &owned);
        }

        fn workerBridgeCommandOutput(
            ctx: *anyopaque,
            lifecycle_id: ?types.ToolLifecycleId,
            stream: command_output_content.Stream,
            text: []const u8,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "writeCommandOutputChunkForLifecycle")) {
                try app.writeCommandOutputChunkForLifecycle(lifecycle_id, stream, text, true);
                return;
            }
            try app.writeCommandOutputChunk(stream, text, true);
        }

        fn workerBridgeCommandOutputComplete(ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "flushCommandOutputSummaryForLifecycle")) {
                try app.flushCommandOutputSummaryForLifecycle(lifecycle_id, true);
                return;
            }
            try app.flushCommandOutputSummary(true);
        }

        fn workerBridgeDiffBlock(ctx: *anyopaque, payload: diff_mod.DiffEntryPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.registerAndEmitDiffBlock(agent, payload);
        }

        fn workerBridgeContextCompaction(ctx: *anyopaque, value: worker_runtime.ContextCompaction) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_session_runtime.Runtime(App).commitContextCompaction(app, agent, value.summary, value.active_prefix, value.retained_from);
        }

        fn workerBridgeAppendHistoryTurn(ctx: *anyopaque, finished: types.FinishedPrompt) !app_worker_runtime.HistoryDelivery {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var presentation = assistant_pacer.DeferredPresentation.fromFinishedPrompt(finished);
            presentation.save_failure = commitFinishedPrompt(app, agent, finished) catch |err| {
                return .{ .commit_failed = err };
            };
            if (app.pacer.hasPendingText() or app.pacer.hasTail()) {
                if (app.pacer.takeDeferredSaveFailure()) |dropped_failure| {
                    app_session_runtime.Runtime(App).writeDroppedSaveFailureNotice(app, dropped_failure, "superseded");
                }
            }
            if (app.pacer.deferFinish(presentation)) return .retained;
            if (comptime @hasDecl(App, "finishPromptPresentation")) {
                switch (app.finishPromptPresentation(presentation)) {
                    .committed => {},
                    .presentation_failed => |err| debug_trace.logf(
                        "worker",
                        "immediate finish presentation failed kind=turn_summary size=1 reason={s}",
                        .{@errorName(err)},
                    ),
                }
            }
            return .{ .settled = .committed };
        }

        fn workerBridgeSessionGrant(ctx: *anyopaque, grant: types.PermissionGrant) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.allowToolForSession(agent, grant.tool_name, grant.target_path, grant.shell_epoch);
        }

        fn workerBridgeErrorText(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeDomainNotice(notice, true);
        }

        fn commitFinishedPrompt(app: *App, agent: *AppAgent, finished: types.FinishedPrompt) !?anyerror {
            if (comptime @hasDecl(App, "appendFinishedPromptDeferringNotice")) {
                return try app.appendFinishedPromptDeferringNotice(finished);
            }
            if (comptime @hasDecl(App, "appendFinishedPrompt")) {
                try app.appendFinishedPrompt(finished);
                return null;
            }
            return try app_session_runtime.Runtime(App).appendFinishedPromptDeferringNotice(app, agent, finished);
        }
    };
}

const FakeWorker = struct {
    worker_cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    events: std.ArrayList(WorkerEvent) = .empty,
    propagated_history_turns: usize = 0,
    propagated_grants: usize = 0,
    active_snapshot_transfers: usize = 0,
    active_turn_id: u64 = 1,
    fail_diff_push: bool = false,
    fail_semantic_push: bool = false,
    fail_command_output_push: bool = false,
    recovery_question: std.ArrayList(u8) = .empty,
    recovery_options: std.ArrayList([]u8) = .empty,
    recovery_reply: []const u8 = "",

    fn deinit(self: *FakeWorker) void {
        for (self.events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        self.events.deinit(std.heap.c_allocator);
        self.recovery_question.deinit(std.heap.c_allocator);
        for (self.recovery_options.items) |label| std.heap.c_allocator.free(label);
        self.recovery_options.deinit(std.heap.c_allocator);
    }

    pub fn requestRouteRecoveryAnswerBlocking(
        self: *FakeWorker,
        a: std.mem.Allocator,
        entries: []const types.QuestionBatchEntry,
    ) !?[][]u8 {
        self.recovery_question.clearRetainingCapacity();
        try self.recovery_question.appendSlice(std.heap.c_allocator, entries[0].question);
        for (self.recovery_options.items) |label| std.heap.c_allocator.free(label);
        self.recovery_options.clearRetainingCapacity();
        for (entries[0].options) |option| {
            try self.recovery_options.append(std.heap.c_allocator, try std.heap.c_allocator.dupe(u8, option.label));
        }
        const out = try a.alloc([]u8, 1);
        out[0] = try a.dupe(u8, self.recovery_reply);
        return out;
    }

    pub fn markBeganWork(_: *FakeWorker) void {}

    pub fn pushEvent(self: *FakeWorker, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        const owned = try worker_runtime.dupeWorkerEvent(alloc, event);
        errdefer worker_runtime.freeWorkerEvent(alloc, owned);
        try self.pushOwnedEvent(alloc, owned);
    }

    pub fn pushOwnedEvent(self: *FakeWorker, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        if (self.fail_diff_push) {
            switch (event) {
                .diff_block => return error.TestDiffPublicationFailure,
                else => {},
            }
        }
        if (self.fail_semantic_push) {
            switch (event) {
                .assistant_presentation => |presentation| switch (presentation) {
                    .table, .code_block => return error.TestSemanticPresentationPublicationFailure,
                    .text, .thematic_rule, .attempt_start, .operational_text_shown, .attempt_restart, .assistant_tail => {},
                },
                else => {},
            }
        }
        if (self.fail_command_output_push) {
            switch (event) {
                .command_output => return error.OutOfMemory,
                else => {},
            }
        }
        try self.events.append(alloc, event);
    }

    pub fn pushTurnFinished(self: *FakeWorker, alloc: std.mem.Allocator, event: types.TurnFinished) !void {
        try self.events.append(alloc, .{ .tool_lifecycle = .{
            .turn_finished = event,
        } });
    }

    pub fn propagateHistoryTurn(self: *FakeWorker, alloc: std.mem.Allocator, turn: HistoryTurn, max_history_turns: usize) !void {
        _ = alloc;
        _ = turn;
        _ = max_history_turns;
        self.propagated_history_turns += 1;
    }

    pub fn propagateGrant(self: *FakeWorker, alloc: std.mem.Allocator, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = alloc;
        _ = tool_name;
        _ = target_path;
        self.propagated_grants += 1;
    }

    pub fn transferActivePromptSnapshots(self: *FakeWorker) void {
        self.active_snapshot_transfers += 1;
    }

    pub fn activeTurnId(self: *FakeWorker) u64 {
        return self.active_turn_id;
    }
};

const FakeSession = struct {
    max_history_turns: usize = 8,
    history_appends: usize = 0,
    agent: struct { history: std.ArrayList(types.HistoryTurn) = .empty } = .{},

    pub fn commitCompactedHistory(self: *FakeSession, alloc: std.mem.Allocator, history: []types.HistoryTurn) void {
        self.history_appends += 1;
        types.freeHistoryTurnSlice(alloc, history);
    }

    pub fn unversionedHistoryEnd(_: *FakeSession) usize {
        return 0;
    }

    pub fn prepareHistoryEntry(_: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) !types.HistoryTurn {
        return types.dupeHistoryTurn(alloc, turn);
    }

    pub fn commitPreparedHistoryEntry(self: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) void {
        self.history_appends += 1;
        types.freeHistoryTurn(alloc, turn);
    }

    fn languageSnapshot(self: *FakeSession) types.ConversationLanguage {
        _ = self;
        return types.ConversationLanguage.default();
    }

    pub fn appendHistoryEntry(self: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) !void {
        _ = alloc;
        _ = turn;
        self.history_appends += 1;
    }
};

const FakePacer = struct {
    text: std.ArrayList(u8) = .empty,
    defer_history: bool = false,
    block_drain: bool = false,
    enqueue_count: usize = 0,
    flush_count: usize = 0,
    tail_id: ?u64 = null,

    pub fn hasPending(self: *const FakePacer) bool {
        return self.block_drain;
    }

    pub fn hasPendingText(self: *const FakePacer) bool {
        return self.text.items.len > 0;
    }

    pub fn hasTail(self: *const FakePacer) bool {
        return self.tail_id != null;
    }

    fn deinit(self: *FakePacer, alloc: std.mem.Allocator) void {
        self.text.deinit(alloc);
    }

    fn enqueue(self: *FakePacer, alloc: std.mem.Allocator, text: []const u8) !void {
        self.enqueue_count += 1;
        try self.text.appendSlice(alloc, text);
    }

    fn dropTail(self: *FakePacer) void {
        self.tail_id = null;
    }

    pub fn setTailAt(self: *FakePacer, alloc: std.mem.Allocator, id: u64, _: i128) !void {
        _ = alloc;
        self.tail_id = id;
    }

    pub fn deferFinish(self: *FakePacer, presentation: assistant_pacer.DeferredPresentation) bool {
        _ = presentation;
        return self.defer_history;
    }

    pub fn takeDeferredSaveFailure(_: *FakePacer) ?anyerror {
        return null;
    }

    pub fn flushPresentationAtBoundary(
        self: *FakePacer,
        alloc: std.mem.Allocator,
        now_ns: i128,
        callbacks: anytype,
    ) !void {
        _ = alloc;
        _ = now_ns;
        _ = callbacks;
        self.flush_count += 1;
        self.text.clearRetainingCapacity();
    }
};

const FakeShell = struct {
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    render_requests: render_request.RenderRequestState = .{},
    lifecycle: transcript_runtime.TranscriptRuntime = .{},
    preserved_anchor_apply_count: usize = 0,

    fn stageAssistantTail(_: *FakeShell, alloc: std.mem.Allocator, events: []assistant_presentation.Event) u64 {
        assistant_presentation.freeEventSlice(alloc, events);
        return 0;
    }

    pub fn clearAssistantTail(_: *FakeShell, _: std.mem.Allocator) void {}

    pub fn replaceableEntryId(self: *FakeShell) ?u32 {
        _ = self;
        return null;
    }

    pub fn setRawEntryClass(self: *FakeShell, entry_id: u32, class: transcript_runtime.RawEntryClass) bool {
        _ = entry_id;
        self.last_class = class;
        return true;
    }

    pub fn applyToolLifecycle(
        self: *FakeShell,
        alloc: std.mem.Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        return self.lifecycle.applyToolLifecycle(alloc, event);
    }

    pub fn applyToolLifecyclePreservingNormalBufferAnchor(
        self: *FakeShell,
        alloc: std.mem.Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        self.preserved_anchor_apply_count += 1;
        return self.lifecycle.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event);
    }

    pub fn finishLifecycleBatch(
        self: *FakeShell,
        alloc: std.mem.Allocator,
    ) !void {
        return self.lifecycle.finishLifecycleBatch(alloc);
    }

    pub fn activityProjection(
        self: *const FakeShell,
    ) activity_runtime.ActivityProjection {
        return self.lifecycle.activityProjection();
    }

    pub fn focusedToolEntryId(self: *const FakeShell) ?u32 {
        return self.lifecycle.focusedToolEntryId();
    }

    pub fn focusedToolActivityKind(
        self: *const FakeShell,
    ) ?types.ToolActivityKind {
        return self.lifecycle.focusedToolActivityKind();
    }

    pub fn activeToolActivityCount(self: *const FakeShell) usize {
        return self.lifecycle.activeToolActivityCount();
    }

    pub fn toolActivityRecord(
        self: *const FakeShell,
        id: types.ToolLifecycleId,
    ) ?activity_runtime.ToolPresentationRecord {
        return self.lifecycle.toolActivityRecord(id);
    }

    pub fn finalizedToolTurnWatermark(self: *const FakeShell) u64 {
        return self.lifecycle.finalizedToolTurnWatermark();
    }
};

const FakeAgent = struct {
    role: agents.Role = .instance,
    change_tracker: change_tracker_mod.ChangeTracker = .{},
    total_input_tokens: u64 = 0,
    total_output_tokens: u64 = 0,
    total_web_search_requests: u64 = 0,
    session: FakeSession = .{},
    worker: FakeWorker = .{},
};

const FakeApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    selected_model: std.ArrayList(u8) = .empty,
    model_completion_values: []const []const u8 = &.{},
    main_agent: FakeAgent = .{},
    model_choice_target: ?*FakeAgent = null,
    shell: FakeShell = .{},
    terminal: struct {
        alternate_screen_owner: enum { none, active } = .none,
    } = .{},
    pacer: FakePacer = .{},
    transcript: std.ArrayList(u8) = .empty,
    user_prompt_count: usize = 0,
    command_output_count: usize = 0,
    command_output_complete_count: usize = 0,
    last_command_output_lifecycle_turn_id: ?u64 = null,
    last_command_output_lifecycle_call_id: []const u8 = "",
    last_command_output_complete_lifecycle_turn_id: ?u64 = null,
    last_command_output_complete_lifecycle_call_id: []const u8 = "",
    history_append_count: usize = 0,
    summary_append_count: usize = 0,
    last_summary: ?types.TurnSummary = null,
    grant_count: usize = 0,
    diff_register_count: usize = 0,
    replaceable_count: usize = 0,
    replaceable_silent_count: usize = 0,
    replace_count: usize = 0,
    replace_silent_count: usize = 0,
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    last_notice_topic: std.ArrayList(u8) = .empty,
    last_notice_tone: types.NoticeTone = .information,
    last_notice_visibility: types.NoticeVisibility = .compact_and_full,
    last_notice_record: bool = false,
    capability_request_count: usize = 0,

    fn init(alloc: std.mem.Allocator) FakeApp {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *FakeApp) void {
        self.agent().worker.deinit();
        self.input_runtime.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.agent().change_tracker.deinit(self.alloc);
        self.shell.lifecycle.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.last_notice_topic.deinit(self.alloc);
    }

    pub fn modelCompletions(self: *FakeApp, _: []const u8, out: *[32][]const u8) usize {
        const count = @min(self.model_completion_values.len, out.len);
        for (self.model_completion_values[0..count], 0..) |value, index| {
            out[index] = value;
        }
        return count;
    }

    pub fn resolveModelCapabilitiesForRequest(
        self: *FakeApp,
        _: anytype,
        model: []const u8,
    ) !model_capabilities.Capabilities {
        self.capability_request_count += 1;
        const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
        return model_capabilities.resolveCapabilities(
            model,
            .{ .reasoning_efforts = .fromSlice(&efforts) },
        );
    }

    fn storeLifecycleId(
        turn_id: *?u64,
        call_id: *[]const u8,
        lifecycle_id: ?types.ToolLifecycleId,
    ) void {
        if (lifecycle_id) |id| {
            turn_id.* = id.turn_id;
            call_id.* = id.call_id;
        } else {
            turn_id.* = null;
            call_id.* = "";
        }
    }

    fn appendRuntimeContextMessage(self: *FakeApp, _: anytype, arena: Allocator, _: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        _ = self;
        try messages.append(arena, .{ .role = .system, .content = "runtime" });
    }

    fn requestToolPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: ?agent_runtime.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        _ = self;
        _ = arena;
        _ = call;
        _ = review_turn;
        _ = permission_mode;
        _ = local_grants;
        return .{
            .decision = .once,
            .execution_authority = .ordinary,
        };
    }

    fn requestPreparedFileMutationPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: []const []const u8) !command_admission.PermissionOutcome {
        _ = self;
        _ = call;
        _ = review_turn;
        _ = permission_mode;
        _ = local_grants;
        prepared.deinit(arena);
        return .{
            .decision = .once,
            .execution_authority = .ordinary,
        };
    }

    pub fn validateToolCallTexts(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
        _ = self;
        return .{ .result = .{ .failure = try arena.print("invalid {s}", .{call.name}) } };
    }

    fn checkToolAvailability(self: *FakeApp, _: anytype, _: Allocator, _: ToolCall) !?[]const u8 {
        _ = self;
        return null;
    }

    fn describeToolActionWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("run {s}", .{call.name});
    }

    fn describeToolActionCompletedWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("done {s}", .{call.name});
    }

    fn describeToolActionDeniedWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("denied {s} {s}", .{ call.name, label });
    }

    fn permissionTargetForCallWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("target:{s}", .{call.id});
    }

    fn executeToolCallWithAdvertised(
        self: *FakeApp,
        _: anytype,
        request: agent_runtime.ToolExecutionRequest,
    ) !ToolExecutionResult {
        _ = self;
        _ = request;
        return .{ .model_output = "tool output" };
    }

    fn registerAndEmitDiffBlock(self: *FakeApp, _: anytype, payload: agent_runtime.DiffEntryPayload) !void {
        defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
        self.diff_register_count += 1;
        try self.transcript.appendSlice(self.alloc, payload.preview);
    }

    fn formatToolExecutionErrorForAgent(self: *FakeApp, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        _ = self;
        return arena.print("{s}:{s}", .{ tool_name, @errorName(err) });
    }

    fn writeUserPromptCard(self: *FakeApp, _: anytype, prompt: types.UserTurn) !void {
        _ = prompt;
        self.user_prompt_count += 1;
    }

    pub fn writeDomainNotice(self: *FakeApp, notice: types.SemanticNotice, record: bool) !void {
        self.last_notice_topic.clearRetainingCapacity();
        try self.last_notice_topic.appendSlice(self.alloc, notice.topic);
        self.last_notice_tone = notice.tone;
        self.last_notice_visibility = notice.visibility;
        self.last_notice_record = record;
        try self.transcript.appendSlice(self.alloc, notice.body);
    }

    fn pacerCallbacks(self: *FakeApp) void {
        _ = self;
    }

    fn writeCommandOutputChunk(self: *FakeApp, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        _ = stream;
        _ = text;
        _ = record;
        self.command_output_count += 1;
    }

    pub fn writeCommandOutputChunkForLifecycle(self: *FakeApp, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        storeLifecycleId(
            &self.last_command_output_lifecycle_turn_id,
            &self.last_command_output_lifecycle_call_id,
            lifecycle_id,
        );
        try self.writeCommandOutputChunk(stream, text, record);
    }

    fn flushCommandOutputSummary(self: *FakeApp, record: bool) !void {
        try self.flushCommandOutputSummaryForLifecycle(null, record);
    }

    pub fn flushCommandOutputSummaryForLifecycle(self: *FakeApp, lifecycle_id: ?types.ToolLifecycleId, record: bool) !void {
        _ = record;
        storeLifecycleId(
            &self.last_command_output_complete_lifecycle_turn_id,
            &self.last_command_output_complete_lifecycle_call_id,
            lifecycle_id,
        );
        self.command_output_complete_count += 1;
    }

    pub fn appendHistoryTurn(self: *FakeApp, turn: types.HistoryTurn) !void {
        _ = turn;
        self.history_append_count += 1;
    }

    pub fn appendFinishedPrompt(self: *FakeApp, finished: types.FinishedPrompt) !void {
        _ = finished.turn;
        self.history_append_count += 1;
        if (finished.snapshot_file_ownership) |ownership| ownership.transfer();
        if (finished.summary) |summary| {
            self.summary_append_count += 1;
            self.last_summary = summary;
        }
    }

    fn allowToolForSession(self: *FakeApp, _: anytype, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = tool_name;
        _ = target_path;
        self.grant_count += 1;
    }

    pub fn writeTranscript(self: *FakeApp, text: []const u8, record: bool) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
    }

    pub fn writeTranscriptClassified(self: *FakeApp, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        self.last_class = class;
        try self.writeTranscript(text, record);
    }

    pub fn appendReplaceableTranscriptLine(self: *FakeApp, text: []const u8) !u32 {
        self.replaceable_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_count);
    }

    pub fn appendReplaceableTranscriptLineClassified(self: *FakeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendReplaceableTranscriptLine(text);
    }

    pub fn appendReplaceableTranscriptLineSilent(self: *FakeApp, text: []const u8) !u32 {
        self.replaceable_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_silent_count);
    }

    pub fn appendReplaceableTranscriptLineSilentClassified(self: *FakeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendReplaceableTranscriptLineSilent(text);
    }

    pub fn replaceTrailingTranscriptLine(self: *FakeApp, text: []const u8) !bool {
        self.replace_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn replaceTrailingTranscriptLineSilent(self: *FakeApp, text: []const u8) !bool {
        self.replace_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const NoOverridePersistentApp = struct {
    alloc: Allocator,
    shell: FakeShell = .{},
    pacer: FakePacer = .{},
    transcript: std.ArrayList(u8) = .empty,
    main_agent: struct {
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
    } = .{},
    replaceable_count: usize = 0,
    replaceable_silent_count: usize = 0,
    replace_count: usize = 0,
    replace_silent_count: usize = 0,
    fn deinit(self: *NoOverridePersistentApp) void {
        self.shell.lifecycle.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.* = undefined;
    }

    fn writeUserPromptCard(self: *NoOverridePersistentApp, _: anytype, prompt: types.UserTurn) !void {
        _ = self;
        _ = prompt;
    }

    fn writeDomainNotice(self: *NoOverridePersistentApp, notice: types.SemanticNotice, record: bool) !void {
        _ = self;
        _ = notice;
        _ = record;
    }

    fn pacerCallbacks(self: *NoOverridePersistentApp) void {
        _ = self;
    }

    fn writeCommandOutputChunk(self: *NoOverridePersistentApp, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        _ = self;
        _ = stream;
        _ = text;
        _ = record;
    }

    fn flushCommandOutputSummary(self: *NoOverridePersistentApp, record: bool) !void {
        _ = self;
        _ = record;
    }

    fn allowToolForSession(self: *NoOverridePersistentApp, _: anytype, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = self;
        _ = tool_name;
        _ = target_path;
    }

    fn writeTranscript(self: *NoOverridePersistentApp, text: []const u8, record: bool) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
    }

    fn writeTranscriptClassified(self: *NoOverridePersistentApp, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        _ = class;
        try self.writeTranscript(text, record);
    }

    fn registerAndEmitDiffBlock(self: *NoOverridePersistentApp, _: anytype, payload: agent_runtime.DiffEntryPayload) !void {
        _ = self;
        diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    }

    fn appendReplaceableTranscriptLine(self: *NoOverridePersistentApp, text: []const u8) !u32 {
        self.replaceable_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_count);
    }

    fn appendReplaceableTranscriptLineSilent(self: *NoOverridePersistentApp, text: []const u8) !u32 {
        self.replaceable_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_silent_count);
    }

    fn replaceTrailingTranscriptLine(self: *NoOverridePersistentApp, text: []const u8) !bool {
        self.replace_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    fn replaceTrailingTranscriptLineSilent(self: *NoOverridePersistentApp, text: []const u8) !bool {
        self.replace_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const CredentialRefreshApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    auth: auth_runtime.Runtime = .{},
    main_agent: struct {} = .{},

    fn deinit(self: *CredentialRefreshApp) void {
        self.auth.deinit(self.alloc);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const CommitSplitTestApp = struct {
    const session_adapter = @import("../session/session_adapter.zig");
    const session_codec = @import("../session/session_codec.zig");
    const model_provider = @import("../config/model_provider.zig");
    const tool_dispatch = @import("../tooling/tool_dispatch.zig");
    const tool_set_contract = @import("../tooling/tool_set.zig");
    const builtin_tools = @import("../../builtins/tools.zig");

    alloc: Allocator,
    workspace_root: []const u8,
    main_agent: struct {
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: app_session_runtime.Persistence = .{},
        worker: worker_runtime.WorkerRuntime = .{},
        stream: types.StreamState = .{},
        approval_prompt: struct {
            pub fn isActive(_: *const @This()) bool {
                return false;
            }
            pub fn syncRequest(_: *@This(), _: Allocator, _: anytype) !bool {
                return false;
            }
            pub fn syncReview(_: *@This(), _: anytype) bool {
                return false;
            }
        } = .{},
        question_prompt: struct {
            pub fn isActive(_: *const @This()) bool {
                return false;
            }
            pub fn syncFrom(_: *@This(), _: Allocator, _: anytype) !void {}
            pub fn discard(_: *@This(), _: Allocator, _: []const u8) void {}
        } = .{},
        change_tracker: change_tracker_mod.ChangeTracker = .{},
    } = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    pacer: assistant_pacer.AssistantPacer = .{},
    metrics: types.Metrics = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    summary_presentations: usize = 0,
    notifications_finished: usize = 0,
    notice_count: usize = 0,
    fail_presentation: bool = false,
    commit_attempts: usize = 0,
    second_turn: ?types.HistoryTurn = null,

    pub fn appendFinishedPromptDeferringNotice(self: *@This(), finished: types.FinishedPrompt) !?anyerror {
        self.commit_attempts += 1;
        if (self.commit_attempts == 1) {
            if (self.second_turn) |turn| {
                try self.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = .{ .turn = turn } });
            }
        }
        return app_session_runtime.Runtime(@This()).appendFinishedPromptDeferringNotice(self, self.agent(), finished);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn toolRegistry(_: *@This(), _: anytype) tool_dispatch.Registry {
        return .{};
    }

    pub fn toolAdvertisementSet(_: *const @This(), _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    pub fn notificationPresentationFinished(self: *CommitSplitTestApp) void {
        self.notifications_finished += 1;
    }

    pub fn finishPromptPresentation(self: *CommitSplitTestApp, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
        if (presentation.summary != null) self.summary_presentations += 1;
        if (self.fail_presentation) return .{ .presentation_failed = error.OutOfMemory };
        return Bindings(CommitSplitTestApp).finishPromptPresentation(self, presentation);
    }

    fn pacerEmit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *CommitSplitTestApp = @ptrCast(@alignCast(ctx));
        _ = try self.shell.streamAssistantChunk(self.alloc, &self.metrics, text);
    }

    fn pacerFinish(ctx: *anyopaque, presentation: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
        const self: *CommitSplitTestApp = @ptrCast(@alignCast(ctx));
        return self.finishPromptPresentation(presentation);
    }

    pub fn pacerCallbacks(self: *CommitSplitTestApp) assistant_pacer.TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = pacerEmit,
            .finish_ctx = self,
            .finish_fn = pacerFinish,
        };
    }

    pub fn writeUserPromptCard(_: *@This(), _: anytype, _: types.UserTurn) !void {}
    pub fn writeTranscript(_: *@This(), _: []const u8, _: bool) !void {}
    pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, record: bool) !void {
        self.notice_count += 1;
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }
    pub fn writeCommandOutputChunk(_: *@This(), _: command_output_content.Stream, _: []const u8, _: bool) !void {}
    pub fn flushCommandOutputSummary(_: *@This(), _: bool) !void {}
    pub fn allowToolForSession(_: *@This(), _: anytype, _: []const u8, _: []const u8, _: u64) !void {}
    pub fn registerAndEmitDiffBlock(_: *@This(), _: anytype, payload: diff_mod.DiffEntryPayload) !void {
        diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    }

    fn initWithV2Session(alloc: Allocator, root: []const u8) !CommitSplitTestApp {
        const store_ptr = try alloc.create(session_adapter.Store);
        errdefer alloc.destroy(store_ptr);
        store_ptr.* = try session_adapter.Store.open(alloc, root);

        var app = CommitSplitTestApp{ .alloc = alloc, .workspace_root = root };
        app.agent().session_persistence.v2_store = store_ptr;
        const prefs = session_codec.DurableSessionPreferences{
            .provider = model_provider.ProviderId.gateway,
            .model = @constCast("test-model"),
            .effort = .auto,
            .fast_mode = false,
        };
        app.agent().session_persistence.v2 = try session_adapter.Session.create(alloc, store_ptr, root, .app, .{
            .preferences = prefs,
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        return app;
    }

    fn deinitAll(self: *CommitSplitTestApp) void {
        app_session_runtime.Runtime(CommitSplitTestApp).deinitPersistence(self, self.agent());
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.agent().change_tracker.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
    }

    fn countTurnSummaries(self: *const CommitSplitTestApp) usize {
        var count: usize = 0;
        for (self.shell.notebook.entries.items) |entry| {
            switch (entry) {
                .raw_bytes => |raw| if (raw.class == .turn_summary) {
                    count += 1;
                },
                else => {},
            }
        }
        return count;
    }
};
