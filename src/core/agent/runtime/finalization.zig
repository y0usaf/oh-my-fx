const std = @import("std");
const hooks = @import("../../hooks/hooks.zig");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const session_event = @import("../../session/session_event.zig");
const deps_mod = @import("deps.zig");
const execution_memory = @import("execution_memory.zig");
const lifecycle_runtime = @import("lifecycle.zig");
const telemetry = @import("telemetry.zig");
const worker_runtime = @import("../worker_runtime.zig");

const Allocator = std.mem.Allocator;
const AgentRuntimeDeps = deps_mod.AgentRuntimeDeps;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const LifecycleContext = lifecycle_runtime.LifecycleContext;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const TraceContext = debug_trace.TraceContext;
const TurnSummaryAccumulator = telemetry.TurnSummaryAccumulator;

pub const PromptFinishTrace = struct {
    ctx: TraceContext,
    emitted: bool = false,

    pub fn finish(self: *PromptFinishTrace, outcome: []const u8) void {
        if (self.emitted) return;
        self.emitted = true;
        debug_trace.eventf("agent", "prompt_finish", self.ctx, "outcome_kind={s}", .{outcome});
    }
};

pub const TurnFinalizationGuard = struct {
    pub const State = enum {
        open,
        emitted,
        fatal,
        yielded,
    };

    deps: *const AgentRuntimeDeps,
    turn_id: u64,
    lifecycle: LifecycleContext,
    state: State = .open,
    outcome: ?types.TurnPresentationOutcome = null,
    ended_by_user: bool = false,
    compacted_execution: execution_memory.CompactedExecutionBoundary = .{},
    captured_runtime_context: ?[][]u8 = null,
    saved_toolbox_menu: ?types.SavedToolboxMenu = null,
    toolbox_noted: ?types.ToolboxNoted = null,
    turn_effort: ?types.ReasoningEffort = null,
    effort_update: ?types.ReasoningEffort = null,
    lease_allocator: Allocator = std.heap.c_allocator,
    agent_terminal_leases: std.ArrayList([]u8) = .empty,
    model_calls: std.ArrayList(types.ModelCallRecord) = .empty,
    stamped_model_calls: usize = 0,
    turn_saved: bool = false,
    request_closed: bool = false,
    waiting_rows: ?WaitingRows = null,

    pub const WaitingRows = struct {
        ctx: *anyopaque,
        show: *const fn (ctx: *anyopaque) void,
    };

    pub fn showWaitingRows(self: *TurnFinalizationGuard) void {
        const rows = self.waiting_rows orelse return;
        rows.show(rows.ctx);
    }

    pub fn init(
        deps: *const AgentRuntimeDeps,
        turn_id: u64,
        lifecycle_context: LifecycleContext,
    ) TurnFinalizationGuard {
        std.debug.assert(turn_id != 0);
        return .{
            .deps = deps,
            .turn_id = turn_id,
            .lifecycle = lifecycle_context,
        };
    }

    pub fn persistedExecution(self: *TurnFinalizationGuard, arena: Allocator, execution: types.ExecutionMemory) !types.ExecutionMemory {
        return self.compacted_execution.project(arena, self.withTurnRecords(execution));
    }

    pub fn savedExecution(self: *TurnFinalizationGuard, execution: types.ExecutionMemory) ?types.ExecutionMemory {
        const cut = self.compacted_execution;
        if (cut.tool_steps == 0 and cut.steering == 0) return null;
        return self.withTurnRecords(execution);
    }

    fn withTurnRecords(self: *TurnFinalizationGuard, execution: types.ExecutionMemory) types.ExecutionMemory {
        for (self.model_calls.items[self.stamped_model_calls..]) |*record| {
            record.after_tool_step_count = execution.tool_steps.len;
            record.after_steering_count = execution.steering.len;
        }
        self.stamped_model_calls = self.model_calls.items.len;
        var with_records = execution;
        with_records.model_calls = self.model_calls.items;
        with_records.runtime_context = self.captured_runtime_context;
        with_records.toolbox_menu = self.saved_toolbox_menu;
        with_records.toolbox_noted = self.toolbox_noted;
        with_records.turn_effort = self.turn_effort;
        with_records.effort_update = self.effort_update;
        return with_records;
    }

    pub fn recordModelCall(self: *TurnFinalizationGuard, settled: types.ModelCallRecord) void {
        const record = types.withShowableRetryCauses(settled);
        if (!session_event.modelCallRecordReadable(record)) {
            debug_trace.logf("agent", "model call record dropped turn={d} model_len={d} dropped=saved_call_record reason=session_would_not_read", .{ self.turn_id, record.model.len });
            return;
        }
        const owned = types.dupeModelCallRecord(self.lease_allocator, record) catch |err| {
            debug_trace.logf("agent", "model call record dropped turn={d} err={s} dropped=saved_call_record", .{ self.turn_id, @errorName(err) });
            return;
        };
        self.model_calls.append(self.lease_allocator, owned) catch |err| {
            types.freeModelCallRecordStrings(self.lease_allocator, owned);
            debug_trace.logf("agent", "model call record dropped turn={d} err={s} dropped=saved_call_record", .{ self.turn_id, @errorName(err) });
        };
    }

    pub fn deinit(self: *TurnFinalizationGuard) void {
        for (self.agent_terminal_leases.items) |session_id| {
            self.lease_allocator.free(session_id);
        }
        self.agent_terminal_leases.deinit(self.lease_allocator);
        for (self.model_calls.items) |record| types.freeModelCallRecordStrings(self.lease_allocator, record);
        self.model_calls.deinit(self.lease_allocator);
        self.* = undefined;
    }

    pub fn track_agent_terminal_lease(
        self: *TurnFinalizationGuard,
        session_id: []const u8,
    ) Allocator.Error!void {
        for (self.agent_terminal_leases.items) |tracked| {
            if (std.mem.eql(u8, tracked, session_id)) return;
        }
        const owned = try self.lease_allocator.dupe(u8, session_id);
        errdefer self.lease_allocator.free(owned);
        try self.agent_terminal_leases.append(self.lease_allocator, owned);
    }

    pub fn remove_agent_terminal_lease(
        self: *TurnFinalizationGuard,
        session_id: []const u8,
    ) void {
        for (self.agent_terminal_leases.items, 0..) |tracked, index| {
            if (!std.mem.eql(u8, tracked, session_id)) continue;
            const removed = self.agent_terminal_leases.swapRemove(index);
            self.lease_allocator.free(removed);
            return;
        }
    }

    fn cleanup_agent_terminal_leases(self: *TurnFinalizationGuard) void {
        for (self.agent_terminal_leases.items) |session_id| {
            self.deps.release_agent_terminal_lease(
                self.deps.ctx,
                session_id,
            ) catch |err| {
                debug_trace.logf(
                    "terminal",
                    "turn lease cleanup failed turn_id={d} session_id={s} err={s}",
                    .{ self.turn_id, session_id, @errorName(err) },
                );
            };
        }
    }

    fn endsByUserCancel(self: *TurnFinalizationGuard, outcome: types.TurnPresentationOutcome) bool {
        if (outcome != .interrupted) return false;
        const explicit = self.deps.turn_ends_by_explicit_cancel orelse return false;
        return explicit(self.deps.ctx, self.turn_id);
    }

    fn stops_steering_detached_commands(self: *TurnFinalizationGuard, ended_by_user: bool) bool {
        return ended_by_user and self.deps.stop_steering_detached_commands != null;
    }

    fn stop_steering_detached_commands(self: *TurnFinalizationGuard) void {
        const stop = self.deps.stop_steering_detached_commands orelse return;
        stop(self.deps.ctx, self.turn_id) catch |err| {
            debug_trace.logf(
                "shell",
                "steering-detached command cleanup failed turn_id={d} err={s} dropped=background_command_stop",
                .{ self.turn_id, @errorName(err) },
            );
        };
    }

    pub fn leaveOpenForResume(self: *TurnFinalizationGuard) void {
        if (self.state != .open) return;
        self.cleanup_agent_terminal_leases();
        self.state = .yielded;
    }

    pub fn finish(
        self: *TurnFinalizationGuard,
        outcome: types.TurnPresentationOutcome,
        disposition: ?types.ProviderCompletionDisposition,
        finished_prompt: ?types.FinishedPrompt,
    ) !void {
        if (self.state != .open) {
            if (finished_prompt) |finished| {
                types.freeFinishedPrompt(std.heap.c_allocator, finished);
            }
            debug_trace.logf(
                "agent",
                "duplicate turn finalization ignored turn_id={d} state={s}",
                .{ self.turn_id, @tagName(self.state) },
            );
            return;
        }

        self.showWaitingRows();
        self.cleanup_agent_terminal_leases();
        const ended_by_user = self.endsByUserCancel(outcome);
        self.ended_by_user = ended_by_user;
        const stop_detached = self.stops_steering_detached_commands(ended_by_user);

        const settled = settledDisposition(outcome, disposition, finished_prompt != null);
        self.deps.finalize_turn(self.deps.ctx, self.turn_id, outcome, settled) catch |err| {
            self.state = .fatal;
            if (stop_detached) self.stop_steering_detached_commands();
            if (finished_prompt) |finished| {
                types.freeFinishedPrompt(std.heap.c_allocator, finished);
            }
            return err;
        };
        self.state = .emitted;
        self.outcome = outcome;

        defer if (stop_detached) self.stop_steering_detached_commands();
        defer lifecycle_runtime.dispatchPostTurnEndCheckpoint(self.lifecycle, .{
            .turn_id = self.turn_id,
            .outcome = outcome,
            .provider_disposition = settled,
        });

        if (finished_prompt) |finished| {
            var qualified_finished = finished;
            qualified_finished.terminal_outcome = outcome;
            try self.deps.push_event(self.deps.ctx, .{ .finish_prompt = qualified_finished });
        }
    }
};

fn settledDisposition(
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
    finished_prompt_attached: bool,
) ?types.ProviderCompletionDisposition {
    if (disposition != null) return disposition;
    if (outcome == .failed and finished_prompt_attached) return .kept_failure;
    return null;
}

test "settledDisposition fills a null disposition only for a failed finish with a finished prompt" {
    const Disposition = types.ProviderCompletionDisposition;
    try std.testing.expectEqual(@as(?Disposition, .kept_failure), settledDisposition(.failed, null, true));
    try std.testing.expectEqual(@as(?Disposition, null), settledDisposition(.failed, null, false));
    for ([_]types.TurnPresentationOutcome{ .completed, .interrupted, .paused }) |outcome| {
        try std.testing.expectEqual(@as(?Disposition, null), settledDisposition(outcome, null, true));
    }
    for ([_]Disposition{ .completed, .length_limited, .step_limited, .kept_failure }) |explicit| {
        for ([_]bool{ false, true }) |attached| {
            try std.testing.expectEqual(@as(?Disposition, explicit), settledDisposition(.failed, explicit, attached));
        }
    }
}

pub const TerminalText = struct {
    history: []const u8,
    presentation: ?[]const u8 = null,
};

pub fn stopTerminalText(
    alloc: std.mem.Allocator,
    candidate: ?[]const u8,
    current: ?[]const u8,
) Allocator.Error!TerminalText {
    const presentation = try hooks.prompt.joinVisibleSegments(alloc, candidate, current);
    return .{
        .history = current orelse "",
        .presentation = presentation,
    };
}

pub fn finishAssistantTerminalWithExecution(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    execution: types.ExecutionMemory,
    summary: *TurnSummaryAccumulator,
    assistant_text: []const u8,
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
    finish_trace: *PromptFinishTrace,
    trace_outcome: []const u8,
    replay: ?types.ProviderReplay,
    presentation_text: ?[]const u8,
) !void {
    var projection_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer projection_arena.deinit();
    const context_execution = try finalization.persistedExecution(projection_arena.allocator(), execution);
    const completed_summary = summary.finish();
    var turn: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = job.prompt, .images = job.images, .work_id = job.work_id, .author = job.author, .input_id = job.input_id },
        .assistant = @constCast(assistant_text),
        .provider_replay = replay,
        .execution = context_execution,
        .saved_execution = finalization.savedExecution(execution),
    } };
    types.setHistoryTurnSummary(&turn, completed_summary);
    const finished = try types.dupeFinishedPrompt(
        std.heap.c_allocator,
        .{
            .turn = turn,
            .summary = completed_summary,
            .presentation_text = presentation_text,
        },
    );

    var propagation_error: ?anyerror = null;
    deps.propagate_history_turn(deps.ctx, turn) catch |err| {
        propagation_error = err;
    };
    try finalization.finish(outcome, disposition, finished);
    finish_trace.finish(trace_outcome);
    if (propagation_error) |err| return err;
}

pub fn finishExecutionOnlyFailureIfNeeded(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    terminal_materializing: *bool,
    trace_outcome: []const u8,
) !bool {
    const execution = try execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    if (execution.isEmpty()) return false;

    try finishFailedTurn(deps, finalization, job, execution, summary, finish_trace, terminal_materializing, trace_outcome);
    return true;
}

pub fn finishFailureKeepingPrompt(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    terminal_materializing: *bool,
    trace_outcome: []const u8,
) !void {
    const execution = try execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    try finishFailedTurn(deps, finalization, job, execution, summary, finish_trace, terminal_materializing, trace_outcome);
}

fn finishFailedTurn(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    execution: types.ExecutionMemory,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    terminal_materializing: *bool,
    trace_outcome: []const u8,
) !void {
    terminal_materializing.* = true;
    try finishAssistantTerminalWithExecution(
        deps,
        finalization,
        job,
        execution,
        summary,
        "",
        .failed,
        null,
        finish_trace,
        trace_outcome,
        null,
        null,
    );
}

pub fn finalizeRetainedCandidateFailure(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    retained_candidate: ?[]const u8,
    latest_partial: ?[]const u8,
    terminal_materializing: *bool,
) !void {
    terminal_materializing.* = true;
    const assistant_text = try stopTerminalText(
        arena,
        retained_candidate,
        latest_partial,
    );
    const execution = try execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    try finishAssistantTerminalWithExecution(
        deps,
        finalization,
        job,
        execution,
        summary,
        assistant_text.history,
        .failed,
        null,
        finish_trace,
        "error",
        null,
        assistant_text.presentation,
    );
}

test "a save that fails keeps the turn's call records, and the next save places them the same" {
    const alloc = std.testing.allocator;
    var guard: TurnFinalizationGuard = .{
        .deps = undefined,
        .turn_id = 1,
        .lifecycle = undefined,
        .lease_allocator = alloc,
        .compacted_execution = .{ .tool_steps = 1 },
    };
    defer guard.deinit();
    var steps: [3]types.ToolExecutionStep = undefined;
    guard.recordModelCall(.{ .at_ms = 1_000, .provider = "gateway", .model = "m", .generation_id = "gen-1" });

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var failed_arena = std.heap.ArenaAllocator.init(failing.allocator());
    defer failed_arena.deinit();
    try std.testing.expectError(error.OutOfMemory, guard.persistedExecution(failed_arena.allocator(), .{ .tool_steps = steps[0..2] }));

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const saved = try guard.persistedExecution(arena.allocator(), .{ .tool_steps = steps[0..3] });
    try std.testing.expectEqual(@as(usize, 1), saved.model_calls.len);
    try std.testing.expectEqualStrings("gen-1", saved.model_calls[0].generation_id.?);
    try std.testing.expectEqual(@as(usize, 1), saved.model_calls[0].after_tool_step_count);
}

test "a call record the session would not read back is not kept for a save" {
    const alloc = std.testing.allocator;
    var guard: TurnFinalizationGuard = .{
        .deps = undefined,
        .turn_id = 1,
        .lifecycle = undefined,
        .lease_allocator = alloc,
        .compacted_execution = .{ .tool_steps = 1 },
    };
    defer guard.deinit();
    guard.recordModelCall(.{ .at_ms = 1_000, .provider = "gateway", .model = "bad\x1b[2J" });
    guard.recordModelCall(.{ .at_ms = 2_000, .provider = "gateway", .model = "m" });
    try std.testing.expectEqual(@as(usize, 1), guard.model_calls.items.len);
    try std.testing.expectEqualStrings("m", guard.model_calls.items[0].model);
}

test "a call record whose retry cause the session would refuse is kept without it, with its tries" {
    const alloc = std.testing.allocator;
    var guard: TurnFinalizationGuard = .{
        .deps = undefined,
        .turn_id = 1,
        .lifecycle = undefined,
        .lease_allocator = alloc,
        .compacted_execution = .{ .tool_steps = 1 },
    };
    defer guard.deinit();
    guard.recordModelCall(.{ .at_ms = 1_000, .provider = "gateway", .model = "m", .recovered_on_try = 2, .resent_as_try = 2, .resent_cause = "x\x1b[2J" });
    try std.testing.expectEqual(@as(usize, 1), guard.model_calls.items.len);
    const kept = guard.model_calls.items[0];
    try std.testing.expectEqual(@as(?[]const u8, null), kept.resent_cause);
    try std.testing.expectEqual(@as(?u32, 2), kept.resent_as_try);
    try std.testing.expectEqual(@as(?u32, 2), kept.recovered_on_try);
}

test "eb03: finishAssistantTerminalWithExecution carries job.input_id to UserTurn.input_id" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    var runtime_deps = fake.deps();

    var guard = TurnFinalizationGuard.init(&runtime_deps, 7, support.testLifecycleContext(hooks.RuntimeView.empty(), alloc, "/tmp"));
    defer guard.deinit();
    var summary = TurnSummaryAccumulator.init(0, "hello");
    var trace: PromptFinishTrace = .{ .ctx = .{} };
    const job: QueuedPrompt = .{
        .author = .user,
        .turn_id = 7,
        .input_id = 88,
        .prompt = @constCast("hello"),
        .images = &.{},
        .model = @constCast("model"),
        .api_key = @constCast("key"),
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    try finishAssistantTerminalWithExecution(
        &runtime_deps,
        &guard,
        job,
        .{},
        &summary,
        "done",
        .completed,
        .completed,
        &trace,
        "completed",
        null,
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.history_turns.items.len);
    try std.testing.expectEqual(@as(?u64, 88), fake.history_turns.items[0].assistant.user.input_id);
    try std.testing.expectEqual(@as(usize, 1), fake.finish_event_count);
    try std.testing.expectEqual(@as(?u64, 88), fake.finish_user_input_id);
}
