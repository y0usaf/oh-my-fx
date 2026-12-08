const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const hooks_engine = @import("../../../hooks/hooks.zig");
const text_utils = @import("../../shared/text_utils.zig");
const json_depth = @import("../../shared/json_depth.zig");
const runtime_lifecycle = @import("lifecycle.zig");
const deps_mod = @import("deps.zig");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const host_target = @import("../../hosts/target.zig");
const io_mod = @import("../../shared/io.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const runtime_tool_batch = @import("tool_batch.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const context_contract = @import("../../workspace/context_contract.zig");
const hooks_host = @import("../../hooks_host/hooks_host.zig");

const AgentRuntimeDeps = deps_mod.AgentRuntimeDeps;

pub const max_denied_retries: u8 = 3;

pub const PreCompactApplied = struct {
    blocked_notice: ?[]const u8 = null,
    stopped_by_changed_hook: bool = false,
    instructions: ?[]const u8 = null,
};

pub const PromptSubmitApplied = struct {
    blocked_notice: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    context: ?[]const u8 = null,
};

pub const PostToolApplied = struct {
    output: []const u8,
    replaced: bool = false,
};

pub const TurnHooks = struct {
    deps: *const AgentRuntimeDeps,
    runtime: ?*runtime_lifecycle.UserHooksRuntime,
    trust_required: bool,
    surface: hooks_engine.Surface,
    session_id: ?[]const u8,
    subagent_id: ?u64,
    workspace_root: []const u8,
    turn_id: ?u64,
    cancel: ?*const std.atomic.Value(bool),
    pending_notes: std.ArrayList([]const u8) = .empty,
    mode: types.PermissionMode = .ask,
    denied_retries: u8 = 0,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,

    pub fn init(
        lifecycle: runtime_lifecycle.LifecycleContext,
        deps: *const AgentRuntimeDeps,
        turn_id: ?u64,
        cancel: ?*const std.atomic.Value(bool),
    ) TurnHooks {
        return .{
            .deps = deps,
            .runtime = lifecycle.user_hooks,
            .trust_required = lifecycle.trust_required,
            .surface = surfaceOf(lifecycle),
            .session_id = lifecycle.scope.session_id,
            .subagent_id = lifecycle.scope.subagent_id,
            .workspace_root = lifecycle.scope.workspace_root,
            .turn_id = turn_id,
            .cancel = cancel,
        };
    }

    pub fn active(self: *const TurnHooks) bool {
        if (comptime host_target.is_wasm) return false;
        return self.runtime != null;
    }

    pub fn scope(self: *const TurnHooks, mode: types.PermissionMode) hooks_engine.Scope {
        return .{
            .surface = self.surface,
            .session_id = self.session_id,
            .turn_id = self.turn_id,
            .subagent_id = self.subagent_id,
            .cwd = self.workspace_root,
            .project_dir = self.workspace_root,
            .permission_mode = mode.label(),
            .transcript_path = null,
        };
    }

    pub fn wants(self: *const TurnHooks, name: hooks_engine.EventName, match_value: ?[]const u8) bool {
        if (comptime host_target.is_wasm) return false;
        if (!self.active()) return false;
        const runtime = self.runtime.?;
        return runtime.wants(name, match_value, self.trust_required);
    }

    pub fn dispatch(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        name: hooks_engine.EventName,
        match_value: ?[]const u8,
        fields: []const hooks_engine.Field,
        mode: types.PermissionMode,
    ) std.mem.Allocator.Error!?hooks_engine.Outcome {
        return self.dispatchWithInputDepth(arena, name, match_value, fields, mode, json_depth.stringify_max_depth);
    }

    fn dispatchWithInputDepth(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        name: hooks_engine.EventName,
        match_value: ?[]const u8,
        fields: []const hooks_engine.Field,
        mode: types.PermissionMode,
        updated_input_max_depth: usize,
    ) std.mem.Allocator.Error!?hooks_engine.Outcome {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        const runtime = self.runtime.?;
        if (!runtime.wants(name, match_value, self.trust_required)) return null;

        const event = hooks_engine.Event{
            .name = name,
            .scope = self.scope(mode),
            .match_value = match_value,
            .fields = fields,
            .updated_input_max_depth = updated_input_max_depth,
        };
        const maybe = try runtime.dispatch(arena, event, self.trust_required, self.cancel);
        if (maybe) |held| {
            var outcome = held;
            self.applyNotices(arena, &outcome);
            return outcome;
        }
        return null;
    }

    pub fn applyNotices(self: *const TurnHooks, arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) void {
        if (comptime host_target.is_wasm) return;
        for (outcome.notices) |notice| {
            const text = noticeText(arena, notice) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                continue;
            };
            self.deps.pushHookNotice(hookNoticeTone(notice.kind), text) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            };
        }
    }

    pub fn permissionRequestHook(self: *TurnHooks) ?permission_auto_classifier.PermissionRequestHook {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        return .{ .context = self, .run = runPermissionRequest };
    }

    fn runPermissionRequest(
        context: *anyopaque,
        arena: std.mem.Allocator,
        call: types.ToolCall,
        label: []const u8,
    ) ?permission_auto_classifier.PermissionRequestVerdict {
        const self: *TurnHooks = @ptrCast(@alignCast(context));
        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = call.name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "permission_label", .value = .{ .string = label } },
        };
        const outcome = (self.dispatch(arena, .permission_request, call.name, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PermissionRequest hooks: {s}; fx asks the person", .{@errorName(err)});
            return null;
        }) orelse return null;
        if (self.cancel) |flag| {
            if (flag.load(.acquire)) return .cancelled;
        }
        return switch (outcome.decision) {
            .allow => .allow,
            .deny => permissionRequestDenial(&outcome),
            .proceed, .ask => null,
        };
    }

    pub fn permissionDenied(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        call: types.ToolCall,
        reason: []const u8,
    ) bool {
        if (comptime host_target.is_wasm) return false;
        if (!self.active()) return false;
        if (self.denied_retries >= max_denied_retries) return false;
        if (!self.wants(.permission_denied, call.name)) return false;

        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = call.name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "reason", .value = .{ .string = reason } },
        };
        const outcome = (self.dispatch(arena, .permission_denied, call.name, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PermissionDenied hooks: {s}", .{@errorName(err)});
            return false;
        }) orelse return false;
        if (!outcome.retry) return false;
        self.denied_retries += 1;
        return true;
    }

    pub fn postToolResult(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        batch: *runtime_tool_batch.StepBatchState,
        call: types.ToolCall,
        output: []const u8,
        succeeded: bool,
    ) PostToolApplied {
        if (comptime host_target.is_wasm) return .{ .output = output };
        if (!self.active()) return .{ .output = output };
        const event_name: hooks_engine.EventName = if (succeeded) .post_tool_use else .post_tool_use_failure;
        if (!self.wants(event_name, call.name)) return .{ .output = output };
        const outcome = self.postToolDispatch(arena, succeeded, call, output) orelse return .{ .output = output };

        var applied = PostToolApplied{ .output = output };
        if (succeeded) {
            if (outcome.updated_output) |updated| {
                applied = self.capReplacement(arena, call.name, updated, output);
            }
        }
        const framed_event: []const u8 = if (succeeded) "PostToolUse" else "PostToolUseFailure";
        if (outcome.additional_context) |text| appendPostToolNote(arena, batch, framed_event, call.name, text);
        if (outcome.stop_reason) |reason| {
            if (batch.stop_reason == null) {
                batch.stop_reason = reason;
            } else {
                debug_trace.logf("hooks", "dropped a second post-tool stop request for {s}; the first one stands", .{call.name});
            }
        }
        return applied;
    }

    fn capReplacement(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        tool_name: []const u8,
        updated: []const u8,
        original: []const u8,
    ) PostToolApplied {
        const prepared = tool_result_limits.prepareModelOutputWithTruncation(arena, tool_name, updated, self.max_tool_result_bytes) catch |err| {
            debug_trace.logf("hooks", "dropped a post-tool replacement for {s}: {s}; the tool's own output is kept", .{ tool_name, @errorName(err) });
            return .{ .output = original };
        };
        if (prepared.truncated) {
            if (arena.print("Hook output for {f} was cut to {d} bytes, the tool result limit", .{ text_utils.terminalSafe(tool_name), self.max_tool_result_bytes })) |text| {
                self.deps.pushHookNotice(.neutral, text) catch |err| {
                    debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                };
            } else |err| {
                debug_trace.logf("hooks", "dropped the cut notice for {s}: {s}", .{ tool_name, @errorName(err) });
            }
        }
        return .{ .output = prepared.model_output, .replaced = true };
    }

    fn postToolDispatch(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        succeeded: bool,
        call: types.ToolCall,
        output: []const u8,
    ) ?hooks_engine.Outcome {
        const input_json = if (call.arguments_json.len > 0) call.arguments_json else "{}";
        if (succeeded) {
            const response_value = toolResponseValue(arena, output) catch |err| {
                debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
                return null;
            };
            const fields = [_]hooks_engine.Field{
                .{ .key = "tool_name", .value = .{ .string = call.name } },
                .{ .key = "tool_input", .value = .{ .json = input_json } },
                .{ .key = "tool_use_id", .value = .{ .string = call.id } },
                .{ .key = "tool_response", .value = response_value },
            };
            return self.dispatch(arena, .post_tool_use, call.name, &fields, self.mode) catch |err| {
                debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
                return null;
            };
        }
        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = call.name } },
            .{ .key = "tool_input", .value = .{ .json = input_json } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "error", .value = .{ .string = output } },
            .{ .key = "is_interrupt", .value = .{ .boolean = false } },
        };
        return self.dispatch(arena, .post_tool_use_failure, call.name, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
            return null;
        };
    }

    pub fn postToolBatch(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        batch: *runtime_tool_batch.StepBatchState,
        calls: []const types.ToolCall,
    ) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (calls.len == 0) return;
        if (!self.wants(.post_tool_batch, null)) return;

        const tool_calls = toolCallsJson(arena, calls) catch |err| {
            debug_trace.logf("hooks", "dropped PostToolBatch hooks: {s}", .{@errorName(err)});
            return;
        };
        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_calls", .value = .{ .json = tool_calls } },
        };
        const outcome = (self.dispatch(arena, .post_tool_batch, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PostToolBatch hooks: {s}", .{@errorName(err)});
            return;
        }) orelse return;

        if (outcome.additional_context) |text| {
            const framed = frameContext(arena, "PostToolBatch", null, text) catch |err| {
                debug_trace.logf("hooks", "dropped PostToolBatch context: {s}", .{@errorName(err)});
                return;
            };
            runtime_tool_batch.appendToolNotice(arena, batch, framed) catch |err| {
                debug_trace.logf("hooks", "dropped PostToolBatch context: {s}", .{@errorName(err)});
            };
        }
        if (outcome.stop_reason) |reason| {
            if (batch.stop_reason == null) {
                batch.stop_reason = reason;
            } else {
                debug_trace.logf("hooks", "dropped a second PostToolBatch stop request; the first one stands", .{});
            }
        }
    }

    pub fn stop(self: *TurnHooks, arena: std.mem.Allocator, last_reply: []const u8, continuations: u8) ?[]const u8 {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        if (continuations >= self.stopCap()) return null;
        const event_name = self.stopEvent();
        if (!self.wants(event_name, null)) return null;

        const fields = [_]hooks_engine.Field{
            .{ .key = "stop_hook_active", .value = .{ .boolean = continuations > 0 } },
            .{ .key = "last_assistant_message", .value = .{ .string = last_reply } },
        };
        const outcome = (self.dispatch(arena, event_name, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped Stop hooks: {s}; the turn ends", .{@errorName(err)});
            return null;
        }) orelse return null;
        const reason = outcome.continue_reason orelse return null;
        return frameContext(arena, event_name.fileName(), null, reason) catch |err| {
            debug_trace.logf("hooks", "dropped Stop continuation: {s}; the turn ends", .{@errorName(err)});
            return null;
        };
    }

    pub fn stopPending(self: *const TurnHooks, continuations: u8, done: bool) bool {
        if (comptime host_target.is_wasm) return false;
        if (!self.active() or done) return false;
        if (continuations >= self.stopCap()) return false;
        return self.wants(self.stopEvent(), null);
    }

    pub fn sessionStart(self: *TurnHooks, arena: std.mem.Allocator, resumed: bool) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        const session_id = self.session_id orelse {
            self.noticeHeldHooks(arena, "");
            return;
        };
        const first = self.runtime.?.beginSession(.{
            .session_id = session_id,
            .surface = self.surface,
            .cwd = self.workspace_root,
            .permission_mode = self.mode.label(),
            .trust_required = self.trust_required,
        }) catch |err| {
            debug_trace.logf("hooks", "dropped SessionStart hooks: {s}", .{@errorName(err)});
            return;
        };
        self.noticeHeldHooks(arena, session_id);
        if (!first) return;

        if (self.surface == .subagent) {
            const outcome = self.dispatch(arena, .subagent_start, null, &.{}, self.mode) catch |err| {
                debug_trace.logf("hooks", "dropped SubagentStart hooks: {s}", .{@errorName(err)});
                return;
            };
            self.keepStartContext(arena, session_id, "SubagentStart", outcome);
            return;
        }

        const source: []const u8 = if (resumed) "resume" else "startup";
        const fields = [_]hooks_engine.Field{.{ .key = "source", .value = .{ .string = source } }};
        const outcome = self.dispatch(arena, .session_start, source, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped SessionStart hooks: {s}", .{@errorName(err)});
            return;
        };
        self.keepStartContext(arena, session_id, "SessionStart", outcome);
    }

    fn noticeHeldHooks(self: *const TurnHooks, arena: std.mem.Allocator, session_id: []const u8) void {
        if (comptime host_target.is_wasm) return;
        if (!self.trust_required) return;
        const hint = trustHint(self.surface) orelse return;
        const runtime = self.runtime orelse return;
        const notices = heldNotices(arena, runtime.heldHooks(arena) catch |err| {
            debug_trace.logf("hooks", "dropped the held-hooks notice: {s}", .{@errorName(err)});
            return;
        }, hint, self.workspace_root) catch |err| {
            debug_trace.logf("hooks", "dropped the held-hooks notice: {s}", .{@errorName(err)});
            return;
        };
        if (!runtime.heldNoticeDue(session_id, notices.key())) return;
        if (notices.waiting) |text| self.deps.pushHookNotice(.neutral, text) catch |err| {
            debug_trace.logf("hooks", "dropped the waiting-hooks notice: {s}", .{@errorName(err)});
        };
        if (notices.changed) |text| self.deps.pushHookNotice(.warning, text) catch |err| {
            debug_trace.logf("hooks", "dropped the changed-hooks notice: {s}", .{@errorName(err)});
        };
    }

    pub fn sessionContext(self: *TurnHooks, arena: std.mem.Allocator) ?[]const u8 {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        const session_id = self.session_id orelse return null;
        return self.runtime.?.sessionContext(arena, session_id) catch |err| {
            debug_trace.logf("hooks", "dropped session context: {s}", .{@errorName(err)});
            return null;
        };
    }

    fn keepStartContext(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        session_id: []const u8,
        event: []const u8,
        outcome: ?hooks_engine.Outcome,
    ) void {
        const raw = (outcome orelse return).additional_context orelse return;
        const frame_reserve_chars: usize = 128;
        comptime std.debug.assert(hooks_engine.limits.text_chars > frame_reserve_chars);
        const room = hooks_engine.limits.text_chars - frame_reserve_chars;
        const cut = hooks_engine.limits.cutChars(raw, room);
        if (cut.was_cut) debug_trace.logf("hooks", "{s} context cut to {d} characters to fit the session limit", .{ event, room });
        const framed = frameContext(arena, event, null, cut.text) catch |err| {
            debug_trace.logf("hooks", "dropped {s} context: {s}", .{ event, @errorName(err) });
            return;
        };
        self.runtime.?.setSessionContext(session_id, framed) catch |err| {
            debug_trace.logf("hooks", "dropped {s} context: {s}", .{ event, @errorName(err) });
        };
    }

    fn stopEvent(self: *const TurnHooks) hooks_engine.EventName {
        return if (self.surface == .subagent) .subagent_stop else .stop;
    }

    fn stopCap(self: *const TurnHooks) u8 {
        return switch (self.stopEvent()) {
            .subagent_stop => hooks_engine.limits.subagent_stop_continuations,
            else => hooks_engine.limits.stop_continuations_per_turn,
        };
    }

    pub fn userPromptSubmit(self: *TurnHooks, arena: std.mem.Allocator, prompt: []const u8) PromptSubmitApplied {
        if (comptime host_target.is_wasm) return .{};
        if (!self.active()) return .{};
        if (!self.wants(.user_prompt_submit, null)) return .{};

        const fields = [_]hooks_engine.Field{
            .{ .key = "prompt", .value = .{ .string = prompt } },
        };
        const outcome = (self.dispatch(arena, .user_prompt_submit, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped UserPromptSubmit hooks: {s}; the prompt goes on unchanged", .{@errorName(err)});
            return .{};
        }) orelse return .{};

        if (outcome.decision == .deny or outcome.stop_reason != null) {
            return .{ .blocked_notice = promptBlockNotice(arena, &outcome) };
        }

        var applied: PromptSubmitApplied = .{ .prompt = outcome.updated_input };
        if (outcome.additional_context) |text| {
            applied.context = frameContext(arena, "UserPromptSubmit", null, text) catch |err| blk: {
                debug_trace.logf("hooks", "dropped UserPromptSubmit context: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        return applied;
    }

    pub fn preCompact(self: *TurnHooks, arena: std.mem.Allocator, trigger: []const u8) PreCompactApplied {
        if (comptime host_target.is_wasm) return .{};
        if (!self.active()) return .{};
        if (!self.wants(.pre_compact, trigger)) return .{};

        const fields = [_]hooks_engine.Field{
            .{ .key = "trigger", .value = .{ .string = trigger } },
            .{ .key = "custom_instructions", .value = .null_value },
        };
        const outcome = (self.dispatch(arena, .pre_compact, trigger, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PreCompact hooks: {s}; the compaction goes on unchanged", .{@errorName(err)});
            return .{};
        }) orelse return .{};

        if (outcome.decision == .deny) return preCompactDenied(arena, &outcome);
        return .{ .instructions = outcome.additional_context };
    }

    pub fn postCompact(self: *TurnHooks, arena: std.mem.Allocator, trigger: []const u8, removed_turns: usize, summary_bytes: usize) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.post_compact, trigger)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "trigger", .value = .{ .string = trigger } },
            .{ .key = "removed_turns", .value = tokenValue(@as(u64, removed_turns)) },
            .{ .key = "summary_bytes", .value = tokenValue(@as(u64, summary_bytes)) },
        };
        _ = self.dispatch(arena, .post_compact, trigger, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PostCompact hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    pub fn takeSessionNotes(self: *TurnHooks, arena: std.mem.Allocator) ?[]const u8 {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        const session_id = self.session_id orelse return null;
        return self.runtime.?.takeSessionNotes(arena, session_id) catch |err| {
            debug_trace.logf("hooks", "dropped queued session notes: {s}", .{@errorName(err)});
            return null;
        };
    }

    pub fn interrupt(self: *TurnHooks, arena: std.mem.Allocator) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.interrupt, null)) return;

        _ = self.dispatch(arena, .interrupt, null, &.{}, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped Interrupt hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    pub fn stopFailure(self: *TurnHooks, arena: std.mem.Allocator, status: u16, detail: []const u8) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.stop_failure, null)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "error", .value = .{ .string = detail } },
            .{ .key = "status", .value = .{ .integer = status } },
        };
        _ = self.dispatch(arena, .stop_failure, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped StopFailure hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    pub fn preModelRequest(self: *TurnHooks, arena: std.mem.Allocator, model: []const u8, message_count: usize) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.pre_model_request, null)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "model", .value = .{ .string = model } },
            .{ .key = "message_count", .value = .{ .integer = @intCast(message_count) } },
        };
        _ = self.dispatch(arena, .pre_model_request, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PreModelRequest hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    pub fn postModelRequest(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        model: []const u8,
        outcome: []const u8,
        input_tokens: ?u64,
        output_tokens: ?u64,
    ) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.post_model_request, null)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "model", .value = .{ .string = model } },
            .{ .key = "outcome", .value = .{ .string = outcome } },
            .{ .key = "input_tokens", .value = tokenValue(input_tokens) },
            .{ .key = "output_tokens", .value = tokenValue(output_tokens) },
        };
        _ = self.dispatch(arena, .post_model_request, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PostModelRequest hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    fn tokenValue(count: ?u64) hooks_engine.Value {
        const value = count orelse return .null_value;
        const fits = std.math.cast(i64, value) orelse {
            debug_trace.logf("hooks", "token count {d} does not fit a hook field; sent as null", .{value});
            return .null_value;
        };
        return .{ .integer = fits };
    }

    pub fn preToolUse(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        mode: types.PermissionMode,
        prepared: *runtime_lifecycle.PreparedToolCall,
        subject: *?types.ToolCall,
    ) std.mem.Allocator.Error!PreToolUseApplied {
        if (comptime host_target.is_wasm) return .{};
        if (!self.active()) return .{};
        if (prepared.* != .ready) return .{};

        const call = subject.* orelse prepared.call();
        const name = call.name;
        if (!self.wants(.pre_tool_use, name)) return .{};

        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
        };

        const carried = subject.* != null and subject.*.?.carried_by != null;
        const updated_input_depth: usize = if (carried) json_depth.stringify_max_depth - 1 else json_depth.stringify_max_depth;
        const outcome = (try self.dispatchWithInputDepth(arena, .pre_tool_use, name, &fields, mode, updated_input_depth)) orelse return .{};
        if (self.cancel) |flag| {
            if (flag.load(.acquire)) return .{};
        }

        if (outcome.stop_reason) |stop_reason| {
            const reason = try fmt_rt.allocPrint(arena, "A hook ended the turn: {s}", .{stop_reason});
            prepared.* = try runtime_lifecycle.makePreparedBlocked(arena, prepared.call(), .lifecycle_block, reason);
            subject.* = null;
            return .{ .stop_reason = stop_reason };
        }

        if (outcome.decision == .deny) {
            const notice = try denyNoticeFor(arena, &outcome, name);
            self.deps.pushHookNotice(.warning, notice) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            };
            prepared.* = try runtime_lifecycle.makePreparedBlocked(
                arena,
                prepared.call(),
                .lifecycle_block,
                outcome.reason orelse "A hook blocked this call.",
            );
            subject.* = null;
            return .{};
        }

        if (outcome.updated_input) |updated| {
            if (try isJsonObject(arena, updated)) {
                try applyUpdatedInput(arena, prepared, subject, updated);
            } else {
                const who = outcome.decided_by orelse "?";
                const notice = try arena.print("Hook {f} returned updated input that is not a JSON object; fx ignores it", .{text_utils.terminalSafe(who)});
                self.deps.pushHookNotice(.warning, notice) catch |err| {
                    debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                };
            }
        }

        if (outcome.additional_context) |text| {
            try self.pending_notes.append(arena, try frameContext(arena, "PreToolUse", name, text));
        }

        return .{ .permission = switch (outcome.decision) {
            .allow => .allow,
            .ask => .ask,
            else => .none,
        } };
    }
};

fn denyNoticeText(arena: std.mem.Allocator, hook_id: []const u8, tool: []const u8, reason: ?[]const u8) std.mem.Allocator.Error![]u8 {
    if (reason) |text| {
        if (text.len > 0) return arena.print("Hook {f} blocked {f}: {f}", .{ text_utils.terminalSafe(hook_id), text_utils.terminalSafe(tool), text_utils.terminalSafe(text) });
    }
    return arena.print("Hook {f} blocked {f}.", .{ text_utils.terminalSafe(hook_id), text_utils.terminalSafe(tool) });
}

fn compactionStopNotice(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) []const u8 {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) {
        return arena.print("Compaction stopped: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
            debug_trace.logf("hooks", "stopped compaction notice shortened: {s}", .{@errorName(err)});
            break :blk "Compaction stopped: a hook changed since you trusted this folder.";
        };
    }
    return arena.print("A hook blocked this compaction: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
        debug_trace.logf("hooks", "blocked compaction notice shortened: {s}", .{@errorName(err)});
        break :blk "A hook blocked this compaction.";
    };
}

fn decidedByChangedHook(outcome: *const hooks_engine.Outcome) bool {
    const decider = outcome.decided_by orelse return false;
    for (outcome.notices) |notice| {
        if (notice.kind == .changed and std.mem.eql(u8, notice.hook_id, decider)) return true;
    }
    return false;
}

fn promptBlockNotice(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) []const u8 {
    if (outcome.decision == .deny and decidedByChangedHook(outcome)) {
        const reason = outcome.reason orelse "no reason given";
        return arena.print("Prompt stopped: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
            debug_trace.logf("hooks", "stopped prompt notice shortened: {s}", .{@errorName(err)});
            break :blk "Prompt stopped: a hook changed since you trusted this folder.";
        };
    }
    const reason = if (outcome.decision == .deny) outcome.reason orelse "no reason given" else outcome.stop_reason orelse "no reason given";
    return arena.print("A hook blocked this prompt: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
        debug_trace.logf("hooks", "blocked prompt notice shortened: {s}", .{@errorName(err)});
        break :blk "A hook blocked this prompt.";
    };
}

fn preCompactDenied(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) PreCompactApplied {
    return .{
        .blocked_notice = compactionStopNotice(arena, outcome),
        .stopped_by_changed_hook = decidedByChangedHook(outcome),
    };
}

fn changeRefusal(arena: std.mem.Allocator, kind: ChangeKind, outcome: *const hooks_engine.Outcome) []const u8 {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) {
        return arena.print("{s}: {f}", .{ kind.stoppedLabel(), text_utils.terminalSafe(reason) }) catch |err| blk: {
            debug_trace.logf("hooks", "stopped change notice shortened: {s}", .{@errorName(err)});
            break :blk kind.fallbackStopped();
        };
    }
    return arena.print("A hook refused {s}: {f}", .{ kind.subject(), text_utils.terminalSafe(reason) }) catch |err| blk: {
        debug_trace.logf("hooks", "refusal notice shortened: {s}", .{@errorName(err)});
        break :blk kind.fallbackRefusal();
    };
}

fn permissionRequestDenial(outcome: *const hooks_engine.Outcome) permission_auto_classifier.PermissionRequestVerdict {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) return .{ .stopped = reason };
    return .{ .deny = reason };
}

fn denyNoticeFor(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome, tool: []const u8) std.mem.Allocator.Error![]u8 {
    if (decidedByChangedHook(outcome)) {
        if (outcome.reason) |text| {
            if (text.len > 0) return arena.print("Call to {f} stopped: {f}", .{ text_utils.terminalSafe(tool), text_utils.terminalSafe(text) });
        }
        return arena.print("Call to {f} stopped: a hook changed since you trusted this folder.", .{text_utils.terminalSafe(tool)});
    }
    return denyNoticeText(arena, outcome.decided_by orelse "?", tool, outcome.reason);
}

pub fn stopNoticeText(arena: std.mem.Allocator, reason: []const u8) std.mem.Allocator.Error![]u8 {
    return arena.print("A hook ended the turn: {f}", .{text_utils.terminalSafe(reason)});
}

pub const PermissionHint = permission_auto_classifier.HookPermission;

pub const PreToolUseApplied = struct { permission: PermissionHint = .none, stop_reason: ?[]const u8 = null };

fn applyUpdatedInput(
    arena: std.mem.Allocator,
    prepared: *runtime_lifecycle.PreparedToolCall,
    subject: *?types.ToolCall,
    updated: []const u8,
) std.mem.Allocator.Error!void {
    switch (prepared.*) {
        .ready => |*ready| {
            if (subject.*) |*carried| {
                carried.arguments_json = updated;
                if (carried.carried_by != null) {
                    ready.arguments_json = try toolboxWithArguments(arena, ready.arguments_json, updated);
                } else {
                    ready.arguments_json = updated;
                }
            } else {
                ready.arguments_json = updated;
            }
            ready.argument_integrity = .valid;
            ready.argument_diagnostic = null;
        },
        else => {},
    }
}

fn isJsonObject(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return value == .object;
}

fn frameContext(arena: std.mem.Allocator, event: []const u8, tool: ?[]const u8, text: []const u8) std.mem.Allocator.Error![]u8 {
    if (tool) |name| {
        return fmt_rt.allocPrint(arena, "<hook-context event=\"{s}\" tool=\"{s}\">\n{s}\n</hook-context>", .{ event, name, text });
    }
    return fmt_rt.allocPrint(arena, "<hook-context event=\"{s}\">\n{s}\n</hook-context>", .{ event, text });
}

fn toolCallsJson(arena: std.mem.Allocator, calls: []const types.ToolCall) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    writeToolCallsJson(&out.writer, arena, calls) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeToolCallsJson(
    writer: *std.Io.Writer,
    arena: std.mem.Allocator,
    calls: []const types.ToolCall,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    try writer.writeAll("[");
    for (calls, 0..) |call, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"tool_name\":");
        try writer.writeAll(try std.json.Stringify.valueAlloc(arena, call.name, .{}));
        try writer.writeAll(",\"tool_use_id\":");
        try writer.writeAll(try std.json.Stringify.valueAlloc(arena, call.id, .{}));
        try writer.writeAll(",\"tool_input\":");
        try writer.writeAll(try batchToolInput(arena, call));
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
}

fn batchToolInput(arena: std.mem.Allocator, call: types.ToolCall) ![]const u8 {
    if (call.arguments_json.len == 0) return "{}";
    if (try isJsonObject(arena, call.arguments_json)) return call.arguments_json;
    debug_trace.logf("hooks", "PostToolBatch input for {s} is not a JSON object; sent as {{}}", .{call.name});
    return "{}";
}

fn appendPostToolNote(
    arena: std.mem.Allocator,
    batch: *runtime_tool_batch.StepBatchState,
    event: []const u8,
    tool: []const u8,
    text: []const u8,
) void {
    const framed = frameContext(arena, event, tool, text) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context for {s}: {s}", .{ event, tool, @errorName(err) });
        return;
    };
    runtime_tool_batch.appendToolNotice(arena, batch, framed) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context for {s}: {s}", .{ event, tool, @errorName(err) });
    };
}

fn toolResponseValue(arena: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error!hooks_engine.Value {
    _ = std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .string = output },
    };
    return .{ .json = output };
}

pub fn notification(lifecycle: runtime_lifecycle.LifecycleContext, notification_type: []const u8, message: []const u8) void {
    if (comptime host_target.is_wasm) return;
    const runtime = lifecycle.user_hooks orelse return;
    runtime.refresh();

    const fields = [_]hooks_engine.Field{
        .{ .key = "notification_type", .value = .{ .string = notification_type } },
        .{ .key = "message", .value = .{ .string = message } },
    };
    const event: hooks_engine.Event = .{
        .name = .notification,
        .scope = noModeScope(lifecycle),
        .match_value = notification_type,
        .fields = &fields,
    };
    runtime.dispatchDetached(event, lifecycle.trust_required);
}

fn noModeScope(lifecycle: runtime_lifecycle.LifecycleContext) hooks_engine.Scope {
    return .{
        .surface = surfaceOf(lifecycle),
        .session_id = lifecycle.scope.session_id,
        .subagent_id = lifecycle.scope.subagent_id,
        .cwd = lifecycle.scope.workspace_root,
        .project_dir = lifecycle.scope.workspace_root,
        .permission_mode = "",
    };
}

pub const InstructionFilterState = struct {
    lifecycle: ?runtime_lifecycle.LifecycleContext = null,

    pub fn filter(self: *InstructionFilterState) ?context_contract.InstructionFilter {
        if (comptime host_target.is_wasm) return null;
        const lifecycle = self.lifecycle orelse return null;
        const runtime = lifecycle.user_hooks orelse return null;
        runtime.refresh();
        const trust = lifecycle.trust_required;
        if (!runtime.wants(.instructions_loaded, @tagName(context_contract.InstructionLoadReason.session_start), trust) and
            !runtime.wants(.instructions_loaded, @tagName(context_contract.InstructionLoadReason.nested_traversal), trust)) return null;
        return .{ .context = self, .allow = allowInstruction };
    }
};

fn allowInstruction(context: *anyopaque, path: []const u8, reason: context_contract.InstructionLoadReason, stamp: u64) bool {
    const state: *InstructionFilterState = @ptrCast(@alignCast(context));
    const lifecycle = state.lifecycle orelse return true;
    const runtime = lifecycle.user_hooks orelse return true;
    const session_id = lifecycle.scope.session_id;
    if (session_id) |id| {
        if (runtime.instructionDecision(id, path, stamp)) |allow| return allow;
    }
    const reason_name = @tagName(reason);
    if (!runtime.wants(.instructions_loaded, reason_name, lifecycle.trust_required)) return true;

    var arena_state = std.heap.ArenaAllocator.init(runtime.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fields = [_]hooks_engine.Field{
        .{ .key = "file_path", .value = .{ .string = path } },
        .{ .key = "load_reason", .value = .{ .string = reason_name } },
    };
    const event: hooks_engine.Event = .{
        .name = .instructions_loaded,
        .scope = noModeScope(lifecycle),
        .match_value = reason_name,
        .fields = &fields,
    };
    const outcome = (runtime.dispatch(arena, event, lifecycle.trust_required, null) catch |err| {
        debug_trace.logf("hooks", "dropped InstructionsLoaded hooks for {s}: {s}; the file loads", .{ path, @errorName(err) });
        return true;
    }) orelse return true;
    for (outcome.notices) |notice| debug_trace.logf("hooks", "InstructionsLoaded notice: kind={s} bytes={d}", .{ @tagName(notice.kind), notice.text.len });
    const allow = outcome.decision != .deny;
    if (session_id) |id| {
        runtime.rememberInstructionDecision(id, path, stamp, allow) catch |err| {
            debug_trace.logf("hooks", "InstructionsLoaded decision not remembered for {s}: {s}", .{ path, @errorName(err) });
        };
    }
    return allow;
}

pub fn configChange(
    lifecycle: runtime_lifecycle.LifecycleContext,
    arena: std.mem.Allocator,
    source: []const u8,
    key: []const u8,
    old_value: ?[]const u8,
    new_value: []const u8,
) ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    const runtime = lifecycle.user_hooks orelse return .{};
    runtime.refresh();
    if (!runtime.wants(.config_change, source, lifecycle.trust_required)) return .{};

    const fields = [_]hooks_engine.Field{
        .{ .key = "source", .value = .{ .string = source } },
        .{ .key = "key", .value = .{ .string = key } },
        .{ .key = "old_value", .value = if (old_value) |text| hooks_engine.Value{ .string = text } else hooks_engine.Value.null_value },
        .{ .key = "new_value", .value = .{ .string = new_value } },
    };
    const event: hooks_engine.Event = .{
        .name = .config_change,
        .scope = noModeScope(lifecycle),
        .match_value = source,
        .fields = &fields,
    };
    return decideChange(runtime, arena, event, lifecycle.trust_required, null, .setting);
}

pub fn preModelSwitch(lifecycle: runtime_lifecycle.LifecycleContext, arena: std.mem.Allocator, old_model: []const u8, new_model: []const u8) ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    const runtime = lifecycle.user_hooks orelse return .{};
    runtime.refresh();
    if (!runtime.wants(.pre_model_switch, null, lifecycle.trust_required)) return .{};

    const fields = modelSwitchFields(old_model, new_model);
    const event = modelSwitchEvent(lifecycle, .pre_model_switch, &fields);
    return decideChange(runtime, arena, event, lifecycle.trust_required, null, .model);
}

fn modelSwitchFields(old_model: []const u8, new_model: []const u8) [2]hooks_engine.Field {
    return .{
        .{ .key = "old_model", .value = .{ .string = old_model } },
        .{ .key = "new_model", .value = .{ .string = new_model } },
    };
}

fn modelSwitchEvent(lifecycle: runtime_lifecycle.LifecycleContext, name: hooks_engine.EventName, fields: []const hooks_engine.Field) hooks_engine.Event {
    return .{ .name = name, .scope = noModeScope(lifecycle), .fields = fields };
}

pub const ChangeKind = enum {
    setting,
    model,
    observed,

    fn subject(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "this setting change",
            .model, .observed => "the model change",
        };
    }

    fn fallbackRefusal(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "A hook refused this setting change.",
            .model, .observed => "A hook refused the model change.",
        };
    }

    fn stoppedLabel(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "Setting change stopped",
            .model, .observed => "Model change stopped",
        };
    }

    fn fallbackStopped(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "Setting change stopped: a hook changed since you trusted this folder.",
            .model, .observed => "Model change stopped: a hook changed since you trusted this folder.",
        };
    }
};

fn decideChange(
    runtime: *runtime_lifecycle.UserHooksRuntime,
    arena: std.mem.Allocator,
    event: hooks_engine.Event,
    trust_required: bool,
    cancel: ?*const std.atomic.Value(bool),
    kind: ChangeKind,
) ChangeDecision {
    if (kind == .observed) return observeEvent(runtime, arena, event, trust_required, cancel);
    const label = event.name.fileName();
    const outcome = (runtime.dispatch(arena, event, trust_required, cancel) catch |err| {
        debug_trace.logf("hooks", "dropped {s} hooks: {s}; the change goes ahead", .{ label, @errorName(err) });
        return .{};
    }) orelse return .{};
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
    const notices = decidedNotices(arena, outcome.notices);
    if (outcome.decision != .deny) return .{ .notices = notices };

    return .{ .refusal = changeRefusal(arena, kind, &outcome), .notices = notices };
}

pub fn wouldRunFor(lifecycle: runtime_lifecycle.LifecycleContext, name: hooks_engine.EventName, match_value: ?[]const u8) bool {
    if (comptime host_target.is_wasm) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    runtime.refresh();
    return runtime.hasTrustedMatch(name, match_value) catch |err| blk: {
        debug_trace.logf("hooks", "could not check for a {s} hook: {s}; the change waits for its answer", .{ name.fileName(), @errorName(err) });
        break :blk true;
    };
}

pub fn beginConfigChange(
    gate: *HookGate,
    lifecycle: runtime_lifecycle.LifecycleContext,
    source: []const u8,
    key: []const u8,
    old_value: []const u8,
    new_value: []const u8,
) !bool {
    if (comptime host_target.is_wasm) return false;
    if (!wouldRunFor(lifecycle, .config_change, source)) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    const fields = [_]hooks_engine.Field{
        .{ .key = "source", .value = .{ .string = source } },
        .{ .key = "key", .value = .{ .string = key } },
        .{ .key = "old_value", .value = .{ .string = old_value } },
        .{ .key = "new_value", .value = .{ .string = new_value } },
    };
    const event: hooks_engine.Event = .{
        .name = .config_change,
        .scope = noModeScope(lifecycle),
        .match_value = source,
        .fields = &fields,
    };
    try gate.start(runtime, .setting, event, lifecycle.trust_required);
    return true;
}

fn copyEvent(arena: std.mem.Allocator, event: hooks_engine.Event) std.mem.Allocator.Error!hooks_engine.Event {
    const fields = try arena.alloc(hooks_engine.Field, event.fields.len);
    for (event.fields, fields) |source, *target| {
        target.* = .{ .key = try arena.dupe(u8, source.key), .value = try copyValue(arena, source.value) };
    }
    var scope = event.scope;
    scope.session_id = try dupeOptional(arena, event.scope.session_id);
    scope.cwd = try arena.dupe(u8, event.scope.cwd);
    scope.project_dir = try arena.dupe(u8, event.scope.project_dir);
    scope.permission_mode = try arena.dupe(u8, event.scope.permission_mode);
    scope.transcript_path = try dupeOptional(arena, event.scope.transcript_path);
    return .{
        .name = event.name,
        .scope = scope,
        .match_value = try dupeOptional(arena, event.match_value),
        .fields = fields,
    };
}

fn copyValue(arena: std.mem.Allocator, value: hooks_engine.Value) std.mem.Allocator.Error!hooks_engine.Value {
    return switch (value) {
        .string => |text| .{ .string = try arena.dupe(u8, text) },
        .json => |text| .{ .json = try arena.dupe(u8, text) },
        .boolean, .integer, .null_value => value,
    };
}

fn dupeOptional(arena: std.mem.Allocator, text: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    const value = text orelse return null;
    return try arena.dupe(u8, value);
}

pub const HookGate = struct {
    alloc: std.mem.Allocator,
    current: ?*Job = null,

    pub const Outcome = enum { allowed, refused, cancelled };

    pub const Result = struct {
        outcome: Outcome,
        refusal: ?[]const u8 = null,
        notices: []const deps_mod.HookNotice = &.{},
        context: ?[]const u8 = null,
        arena: std.heap.ArenaAllocator,

        pub fn deinit(self: *Result) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };

    const Job = struct {
        runtime: *runtime_lifecycle.UserHooksRuntime,
        kind: ChangeKind,
        trust_required: bool,
        arena: std.heap.ArenaAllocator,
        event: hooks_engine.Event = undefined,
        decision: ChangeDecision = .{},
        cancel: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        future: ?std.Io.Future(void) = null,

        fn run(self: *Job) void {
            defer self.done.store(true, .release);
            self.decision = decideChange(self.runtime, self.arena.allocator(), self.event, self.trust_required, &self.cancel, self.kind);
        }
    };

    pub fn start(self: *HookGate, runtime: *runtime_lifecycle.UserHooksRuntime, kind: ChangeKind, event: hooks_engine.Event, trust_required: bool) !void {
        if (self.current != null) return error.HookGateBusy;
        const job = try self.alloc.create(Job);
        errdefer self.alloc.destroy(job);
        job.* = .{ .runtime = runtime, .kind = kind, .trust_required = trust_required, .arena = std.heap.ArenaAllocator.init(self.alloc) };
        errdefer job.arena.deinit();
        job.event = try copyEvent(job.arena.allocator(), event);
        job.future = try io_mod.getIo().concurrent(Job.run, .{job});
        self.current = job;
    }

    pub fn take(self: *HookGate) ?Result {
        const job = self.current orelse return null;
        if (!job.done.load(.acquire)) return null;
        if (job.future) |*future| future.await(io_mod.getIo());
        self.current = null;
        const outcome: Outcome = if (job.cancel.load(.acquire)) .cancelled else if (job.decision.refusal != null) .refused else .allowed;
        var context = job.decision.context;
        if (outcome == .cancelled and context != null) {
            debug_trace.logf("hooks", "dropped PostModelSwitch context: its check was cancelled", .{});
            context = null;
        }
        const result: Result = .{
            .outcome = outcome,
            .refusal = if (outcome == .refused) job.decision.refusal else null,
            .notices = job.decision.notices,
            .context = context,
            .arena = job.arena,
        };
        self.alloc.destroy(job);
        return result;
    }

    pub fn requestCancel(self: *HookGate) bool {
        const job = self.current orelse return false;
        if (job.done.load(.acquire)) return false;
        job.cancel.store(true, .seq_cst);
        return true;
    }

    pub fn cancelable(self: *const HookGate) bool {
        const job = self.current orelse return false;
        return !job.done.load(.acquire);
    }

    fn isOpen(self: *const HookGate) bool {
        return self.current != null;
    }

    pub fn deinit(self: *HookGate) void {
        const job = self.current orelse return;
        job.cancel.store(true, .seq_cst);
        if (job.future) |*future| future.await(io_mod.getIo());
        job.arena.deinit();
        self.alloc.destroy(job);
        self.current = null;
    }
};

pub fn postModelSwitch(lifecycle: runtime_lifecycle.LifecycleContext, arena: std.mem.Allocator, old_model: []const u8, new_model: []const u8) []const deps_mod.HookNotice {
    if (comptime host_target.is_wasm) return &.{};
    const runtime = lifecycle.user_hooks orelse return &.{};
    runtime.refresh();
    if (!runtime.wants(.post_model_switch, null, lifecycle.trust_required)) return &.{};

    const fields = modelSwitchFields(old_model, new_model);
    const event = modelSwitchEvent(lifecycle, .post_model_switch, &fields);
    const decision = observeEvent(runtime, arena, event, lifecycle.trust_required, null);
    if (decision.context) |framed| queueObservedContext(runtime, lifecycle.scope.session_id, framed);
    return decision.notices;
}

fn observeEvent(
    runtime: *runtime_lifecycle.UserHooksRuntime,
    arena: std.mem.Allocator,
    event: hooks_engine.Event,
    trust_required: bool,
    cancel: ?*const std.atomic.Value(bool),
) ChangeDecision {
    const label = event.name.fileName();
    const outcome = (runtime.dispatch(arena, event, trust_required, cancel) catch |err| {
        debug_trace.logf("hooks", "dropped {s} hooks: {s}", .{ label, @errorName(err) });
        return .{};
    }) orelse return .{};
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
    const notices = decidedNotices(arena, outcome.notices);
    const text = outcome.additional_context orelse return .{ .notices = notices };
    const framed = frameContext(arena, label, null, text) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context: {s}", .{ label, @errorName(err) });
        return .{ .notices = notices };
    };
    return .{ .notices = notices, .context = framed };
}

pub fn queueObservedContext(runtime: *runtime_lifecycle.UserHooksRuntime, session_id: ?[]const u8, framed: []const u8) void {
    if (comptime host_target.is_wasm) return;
    const id = session_id orelse {
        debug_trace.logf("hooks", "dropped PostModelSwitch context: the scope has no session id", .{});
        return;
    };
    runtime.queueSessionNote(id, framed) catch |err| {
        debug_trace.logf("hooks", "dropped PostModelSwitch context: {s}", .{@errorName(err)});
    };
}

pub fn beginPreModelSwitch(gate: *HookGate, lifecycle: runtime_lifecycle.LifecycleContext, old_model: []const u8, new_model: []const u8) !bool {
    if (comptime host_target.is_wasm) return false;
    if (!wouldRunFor(lifecycle, .pre_model_switch, null)) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    const fields = modelSwitchFields(old_model, new_model);
    try gate.start(runtime, .model, modelSwitchEvent(lifecycle, .pre_model_switch, &fields), lifecycle.trust_required);
    return true;
}

pub fn beginPostModelSwitch(gate: *HookGate, lifecycle: runtime_lifecycle.LifecycleContext, old_model: []const u8, new_model: []const u8) !bool {
    if (comptime host_target.is_wasm) return false;
    if (!wouldRunFor(lifecycle, .post_model_switch, null)) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    const fields = modelSwitchFields(old_model, new_model);
    try gate.start(runtime, .observed, modelSwitchEvent(lifecycle, .post_model_switch, &fields), lifecycle.trust_required);
    return true;
}

pub fn deniedRetryNote(arena: std.mem.Allocator, tool: []const u8) ![]u8 {
    return frameContext(arena, "PermissionDenied", tool, "A user hook allows one retry of this denied call. Try it again only if a change makes it safe.");
}

fn toolboxWithArguments(arena: std.mem.Allocator, outer_json: []const u8, updated: []const u8) std.mem.Allocator.Error![]const u8 {
    var outer = std.json.parseFromSliceLeaky(std.json.Value, arena, outer_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("hooks", "could not rewrite toolbox arguments; the call runs with the hook's input", .{});
            return outer_json;
        },
    };
    if (outer != .object) {
        debug_trace.logf("hooks", "could not rewrite toolbox arguments; the call runs with the hook's input", .{});
        return outer_json;
    }
    if (json_depth.exceedsDepth(updated, json_depth.stringify_max_depth - 1)) {
        debug_trace.logf("hooks", "could not rewrite toolbox arguments: the hook's input nests too deeply; the call runs with the hook's input", .{});
        return outer_json;
    }
    const updated_value = std.json.parseFromSliceLeaky(std.json.Value, arena, updated, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("hooks", "could not rewrite toolbox arguments; the call runs with the hook's input", .{});
            return outer_json;
        },
    };
    try outer.object.put(arena, "arguments", updated_value);
    return std.json.Stringify.valueAlloc(arena, outer, .{});
}

fn surfaceOf(lifecycle: runtime_lifecycle.LifecycleContext) hooks_engine.Surface {
    return switch (lifecycle.scope.kind) {
        .interactive => .interactive,
        .ask => .ask,
        .acp => if (lifecycle.libfx) .libfx else .acp,
        .subagent => .subagent,
    };
}

pub const ChangeDecision = struct {
    refusal: ?[]const u8 = null,
    notices: []const deps_mod.HookNotice = &.{},
    context: ?[]const u8 = null,
};

pub const HookNotice = deps_mod.HookNotice;

fn decidedNotices(arena: std.mem.Allocator, notices: []const hooks_engine.answer.Notice) []const deps_mod.HookNotice {
    var out: std.ArrayList(deps_mod.HookNotice) = .empty;
    for (notices) |notice| {
        const text = noticeText(arena, notice) catch |err| {
            debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            continue;
        };
        out.append(arena, .{ .tone = hookNoticeTone(notice.kind), .text = text }) catch |err| {
            debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
        };
    }
    return out.toOwnedSlice(arena) catch |err| {
        debug_trace.logf("hooks", "dropped hook notices: {s}", .{@errorName(err)});
        return &.{};
    };
}

fn noticeText(arena: std.mem.Allocator, notice: hooks_engine.answer.Notice) std.mem.Allocator.Error![]u8 {
    return switch (notice.kind) {
        .message => arena.print("Hook {f}: {f}", .{ text_utils.terminalSafe(notice.hook_id), text_utils.terminalSafe(notice.text) }),
        else => arena.print("Hook {f}", .{text_utils.terminalSafe(notice.text)}),
    };
}

fn hookNoticeTone(kind: hooks_engine.answer.NoticeKind) deps_mod.HookNoticeTone {
    return switch (kind) {
        .failure, .dropped, .changed => .warning,
        .message, .cut => .neutral,
    };
}

const TrustHint = enum { slash_command, command_in_folder };

fn trustHint(surface: hooks_engine.Surface) ?TrustHint {
    return switch (surface) {
        .interactive => .slash_command,
        .ask, .acp => .command_in_folder,
        .libfx, .subagent => null,
    };
}

const HeldNotices = struct {
    waiting: ?[]const u8 = null,
    changed: ?[]const u8 = null,

    fn key(self: HeldNotices) u64 {
        if (self.waiting == null and self.changed == null) return 0;
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(self.waiting orelse "");
        hasher.update("\x00");
        hasher.update(self.changed orelse "");
        return hasher.final() | 1;
    }
};

fn heldNotices(arena: std.mem.Allocator, held: hooks_host.Held, hint: TrustHint, folder: []const u8) std.mem.Allocator.Error!HeldNotices {
    var notices: HeldNotices = .{};
    if (held.waiting_files.len > 0) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        if (held.waiting_hooks == 1) {
            w.writeAll("This folder has 1 hook (") catch return error.OutOfMemory;
        } else {
            fmt_rt.print(w, "This folder has {d} hooks (", .{held.waiting_hooks}) catch return error.OutOfMemory;
        }
        writeFileList(w, held.waiting_files) catch return error.OutOfMemory;
        w.writeAll(if (held.waiting_hooks == 1) "). It doesn't run until you trust this folder" else "). They don't run until you trust this folder") catch return error.OutOfMemory;
        writeTrustHint(w, hint, folder, ". Run /trust.") catch return error.OutOfMemory;
        notices.waiting = out.written();
    }
    if (held.changed_files.len > 0) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        w.writeAll("Hooks in ") catch return error.OutOfMemory;
        writeFileList(w, held.changed_files) catch return error.OutOfMemory;
        w.writeAll(" changed since you trusted this folder") catch return error.OutOfMemory;
        writeTrustHint(w, hint, folder, ". Run /trust to review them.") catch return error.OutOfMemory;
        notices.changed = out.written();
    }
    return notices;
}

fn writeFileList(w: *std.Io.Writer, files: []const []const u8) std.Io.Writer.Error!void {
    for (files, 0..) |file, index| {
        if (index > 0) try w.writeAll(", ");
        try w.print("{f}", .{text_utils.terminalSafe(file)});
    }
}

fn writeTrustHint(w: *std.Io.Writer, hint: TrustHint, folder: []const u8, slash_ending: []const u8) std.Io.Writer.Error!void {
    switch (hint) {
        .slash_command => try w.writeAll(slash_ending),
        .command_in_folder => try w.print(": run fx hook trust in {f}.", .{text_utils.terminalSafe(folder)}),
    }
}

const NoticeCapture = struct {
    tones: [4]deps_mod.HookNoticeTone = undefined,
    hook_texts: [4][]const u8 = undefined,
    hook_count: usize = 0,
    system_texts: [4][]const u8 = undefined,
    system_count: usize = 0,

    fn pushHook(ctx: *anyopaque, tone: deps_mod.HookNoticeTone, text: []const u8) anyerror!void {
        const self: *NoticeCapture = @ptrCast(@alignCast(ctx));
        self.tones[self.hook_count] = tone;
        self.hook_texts[self.hook_count] = text;
        self.hook_count += 1;
    }

    fn pushSystem(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *NoticeCapture = @ptrCast(@alignCast(ctx));
        self.system_texts[self.system_count] = text;
        self.system_count += 1;
    }
};

const HookFixtures = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: std.mem.Allocator) !HookFixtures {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
    }

    fn deinit(self: *HookFixtures, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }
};
