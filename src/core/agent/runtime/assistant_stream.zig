const std = @import("std");
const command_admission = @import("../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const types = @import("../../shared/types.zig");
const text_utils = @import("../../shared/text_utils.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const display_width = @import("../../shared/display_width.zig");
const assistant_presentation = @import("../assistant_presentation.zig");
const io_mod = @import("../../shared/io.zig");
const file_mutation = @import("../../tooling/file_mutation.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const worker_runtime = @import("../worker_runtime.zig");
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../../builtins/tools.zig")
else
    struct {};

const runtime_deps = @import("deps.zig");
const runtime_telemetry = @import("telemetry.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const runtime_tool_presentation = @import("tool_presentation.zig");
const response_language = @import("response_language.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const WorkerEvent = worker_runtime.WorkerEvent;
const sanitizeAssistantText = text_utils.sanitizeAssistantText;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const DiffEntryPayload = runtime_tool_contracts.DiffEntryPayload;
const SecondaryPublicationReport = runtime_tool_contracts.SecondaryPublicationReport;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;
const TablePayload = assistant_presentation.TablePayload;
const CodeBlockPayload = assistant_presentation.CodeBlockPayload;
const staged_tail_preview_cap_bytes: usize = 4096;
const staged_tail_preview_stride_words: usize = 16;
const max_word_steps_per_chunk: usize = 32;
const max_paced_tail_bytes: usize = 8 * 1024;

const test_tools = [_]tool_dispatch.Tool{
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_builtin_tools.shell,
    test_builtin_tools.ask_user_question,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };

pub const SemanticPresentationSink = struct {
    ctx: *anyopaque,
    table: *const fn (ctx: *anyopaque, table: TablePayload) anyerror!void,
    code_block: *const fn (ctx: *anyopaque, block: CodeBlockPayload) anyerror!void,
    thematic_rule: *const fn (ctx: *anyopaque) anyerror!void,
    assistant_tail: ?*const fn (ctx: *anyopaque, alloc: Allocator, events: []assistant_presentation.Event) anyerror!void,
    paced_steps: bool = false,
};

pub const StreamedToolStarts = struct {
    pub const capacity = 64;
    const max_name_bytes = 64;
    const Start = struct {
        id_hash: u64,
        name_len: u8,
        name: [max_name_bytes]u8,
    };

    starts: [capacity]Start = undefined,
    kept: usize = 0,

    fn hash(id: []const u8) u64 {
        return std.hash.Wyhash.hash(0, id);
    }

    pub fn record(self: *StreamedToolStarts, id: []const u8, name: []const u8) void {
        const id_hash = hash(id);
        for (self.starts[0..self.kept]) |start| {
            if (start.id_hash == id_hash) return;
        }
        if (self.kept == capacity) return;
        const kept_name = text_utils.utf8PrefixByBytes(name, max_name_bytes);
        var start: Start = .{ .id_hash = id_hash, .name_len = @intCast(kept_name.len), .name = undefined };
        @memcpy(start.name[0..kept_name.len], kept_name);
        self.starts[self.kept] = start;
        self.kept += 1;
    }

    pub fn clear(self: *StreamedToolStarts) void {
        self.kept = 0;
    }

    pub const Unfinished = struct {
        count: usize = 0,
        first_tool: ?[]const u8 = null,
    };

    fn isCall(start: Start, call: ToolCall) bool {
        if (hash(call.id) == start.id_hash) return true;
        const provisional_id = call.provisional_id orelse return false;
        return hash(provisional_id) == start.id_hash;
    }

    pub fn unfinished(self: *const StreamedToolStarts, calls: []const ToolCall) Unfinished {
        var result: Unfinished = .{};
        starts: for (self.starts[0..self.kept]) |*start| {
            for (calls) |call| {
                if (isCall(start.*, call)) continue :starts;
            }
            result.count += 1;
            if (result.first_tool == null) result.first_tool = start.name[0..start.name_len];
        }
        return result;
    }

    pub fn startedBefore(self: *const StreamedToolStarts, call: ToolCall) bool {
        for (self.starts[0..self.kept], 0..) |start, index| {
            if (isCall(start, call)) return index + 1 < self.kept;
        }
        return false;
    }
};

pub const StreamChunkContext = struct {
    hooks: *const AgentRuntimeDeps,
    flush_assistant_stream_per_content_chunk: bool = false,
    semantic_presentation: ?SemanticPresentationSink = null,
    token_progress: ?*runtime_telemetry.TurnSummaryAccumulator = null,
    turn_id: u64,
    step_id: u64 = 0,
    alloc: Allocator = std.heap.c_allocator,
    saw_visible_text: bool = false,
    saw_tool_start: bool = false,
    tool_starts: StreamedToolStarts = .{},
    saw_provider_tool_start: bool = false,
    saw_unrepeatable_provider_tool_start: bool = false,
    saw_visible_text_after_tool_start: bool = false,
    last_byte_was_newline: bool = false,
    trailing_newline_count: u8 = 0,
    first_model_output_at_ms: ?i64 = null,
    markdown: assistant_presentation.MarkdownProcessor = .{},
    raw_text: std.ArrayList(u8) = .empty,
    streamed_output_bytes: usize = 0,
    interrupted_source: std.ArrayList(u8) = .empty,
    response_started: bool = false,
    published_phase: ?types.TurnPhase = null,
    initial_line_prefix: std.ArrayList(u8) = .empty,
    provisional_statuses: runtime_tool_presentation.ProvisionalToolStatuses = .{},
    response_language_expected: ?response_language.Script = null,
    response_language_accepted: bool = false,
    response_language_hold_until_completion: bool = false,
    response_language_next_probe_bytes: usize = 5,
    staged_markdown: assistant_presentation.MarkdownProcessor = .{},
    staged_link_id: u32 = 1,
    staged_out: std.ArrayList(u8) = .empty,
    staged_saw_visible_text: bool = false,
    staged_initial_line_prefix: std.ArrayList(u8) = .empty,
    staged_shown_bytes: usize = 0,
    staged_words_since_preview: usize = 0,
    staged_preview_cap_traced: bool = false,
    paced_tail_fallback_traced: bool = false,
    sent_tail: std.ArrayList(assistant_presentation.Event) = .empty,
    committed_since_tail: bool = false,
    tail_previews_built: usize = 0,

    fn markModelOutput(self: *StreamChunkContext) void {
        if (self.first_model_output_at_ms == null) self.first_model_output_at_ms = io_mod.milliTimestamp();
    }

    fn recordTextOutput(self: *StreamChunkContext, text: []const u8) void {
        if (text.len > 0) self.committed_since_tail = true;
        if (text.len > 0 and self.saw_tool_start) {
            self.saw_visible_text_after_tool_start = true;
        }
        var trailing: usize = 0;
        while (trailing < text.len and text[text.len - trailing - 1] == '\n') : (trailing += 1) {}
        if (trailing == 0) {
            self.last_byte_was_newline = false;
            self.trailing_newline_count = 0;
            return;
        }

        self.last_byte_was_newline = true;
        const bounded: u8 = @intCast(@min(trailing, @as(usize, 2)));
        self.trailing_newline_count = if (trailing == text.len)
            @min(2, self.trailing_newline_count + bounded)
        else
            bounded;
    }

    fn recordSemanticBoundary(self: *StreamChunkContext) void {
        self.committed_since_tail = true;
        if (self.saw_tool_start) {
            self.saw_visible_text_after_tool_start = true;
        }
        self.last_byte_was_newline = true;
        self.trailing_newline_count = 1;
    }

    pub fn deinit(self: *StreamChunkContext) void {
        self.markdown.deinit(self.alloc);
        self.raw_text.deinit(self.alloc);
        self.interrupted_source.deinit(self.alloc);
        self.initial_line_prefix.deinit(self.alloc);
        self.provisional_statuses.deinit(self.alloc);
        self.resetStagedPresentation();
        deinitEventList(self.alloc, &self.sent_tail);
    }

    fn resetStagedPresentation(self: *StreamChunkContext) void {
        self.staged_markdown.deinit(self.alloc);
        self.staged_markdown = .{};
        self.staged_link_id = self.markdown.link_ids.*;
        self.staged_out.deinit(self.alloc);
        self.staged_out = .empty;
        self.staged_initial_line_prefix.deinit(self.alloc);
        self.staged_initial_line_prefix = .empty;
        self.staged_saw_visible_text = false;
        self.staged_shown_bytes = 0;
        self.staged_words_since_preview = 0;
        self.staged_preview_cap_traced = false;
    }

    pub fn start_response(self: *StreamChunkContext) !void {
        if (self.response_started) return;
        try self.hooks.push_text(self.hooks.ctx, .assistant_started);
        self.response_started = true;
    }

    pub fn forgetInterruptedSource(self: *StreamChunkContext) void {
        self.interrupted_source.clearRetainingCapacity();
    }

    pub fn beginRecoveryAttempt(self: *StreamChunkContext) !void {
        if (self.response_language_staging()) {
            self.drop_staged_response_language_candidate();
        }
        if (self.raw_text.items.len > 0) {
            try flushAssistantStream(self);
            try self.hooks.push_text(self.hooks.ctx, .{
                .assistant_restarted = "\n\n↻ Restarted the answer\n\n",
            });
            debug_trace.logf("agent", "restarting response preview_bytes={d} superseded_preview_bytes={d}", .{
                self.raw_text.items.len,
                self.interrupted_source.items.len,
            });
            std.mem.swap(std.ArrayList(u8), &self.raw_text, &self.interrupted_source);
            self.raw_text.clearRetainingCapacity();
        }
        self.markdown.deinit(self.alloc);
        self.markdown = .{};
        self.initial_line_prefix.clearRetainingCapacity();
        self.resetStagedPresentation();
        self.saw_visible_text = false;
        self.response_started = false;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
        self.response_language_accepted = false;
        self.response_language_next_probe_bytes = 5;
        self.saw_tool_start = false;
        self.tool_starts.clear();
        self.saw_provider_tool_start = false;
        self.saw_unrepeatable_provider_tool_start = false;
        self.saw_visible_text_after_tool_start = false;
        self.first_model_output_at_ms = null;
        self.streamed_output_bytes = 0;
        self.published_phase = null;
        self.paced_tail_fallback_traced = false;
        try sendAssistantTail(self);
    }

    pub fn accepted_source(self: *const StreamChunkContext) []const u8 {
        return if (self.response_language_staging()) "" else self.raw_text.items;
    }

    pub fn accepted_source_or(self: *const StreamChunkContext, fallback: []const u8) []const u8 {
        if (self.response_language_staging()) return "";
        return if (self.raw_text.items.len > 0) self.raw_text.items else fallback;
    }

    pub fn interruption_source_or(self: *const StreamChunkContext, fallback: []const u8) []const u8 {
        if (!self.response_language_staging()) {
            if (self.raw_text.items.len > 0) return self.raw_text.items;
            return if (fallback.len > 0) fallback else self.interrupted_source.items;
        }
        const candidate = if (self.raw_text.items.len > 0) self.raw_text.items else fallback;
        if (candidate.len == 0) return self.interrupted_source.items;
        const actual = response_language.evidence(candidate).script orelse return candidate;
        return if (actual == self.response_language_expected.?) candidate else self.interrupted_source.items;
    }

    pub fn accept_staged_response_language(self: *StreamChunkContext) !void {
        if (!self.response_language_staging()) return;
        self.response_language_accepted = true;
        const shown_len = @min(self.staged_shown_bytes, self.raw_text.items.len);
        defer self.resetStagedPresentation();
        if (shown_len > 0) {
            try publishAssistantChunkResolvedWithMode(self, self.raw_text.items[0..shown_len], .one_shot);
        }
        if (shown_len < self.raw_text.items.len) {
            try publishAssistantChunkResolvedWithMode(self, self.raw_text.items[shown_len..], .split_words);
        }
    }

    pub fn drop_staged_response_language_candidate(self: *StreamChunkContext) void {
        if (!self.response_language_staging()) return;
        if (self.raw_text.items.len > 0) {
            debug_trace.logf(
                "agent",
                "dropping rejected response language candidate kind=staged_response size={d} reason=language_mismatch",
                .{self.raw_text.items.len},
            );
        }
        self.raw_text.clearRetainingCapacity();
        self.initial_line_prefix.clearRetainingCapacity();
        self.saw_visible_text = false;
        self.last_byte_was_newline = false;
        self.trailing_newline_count = 0;
        self.response_language_next_probe_bytes = 5;
        self.resetStagedPresentation();
        finishAssistantTail(self) catch |err| {
            debug_trace.logf(
                "agent",
                "staged assistant tail dropped kind=staged_tail size=1 reason=clear_failed err={s}",
                .{@errorName(err)},
            );
        };
    }

    fn response_language_staging(self: *const StreamChunkContext) bool {
        return self.response_language_expected != null and
            !self.response_language_accepted;
    }

    pub fn restoreRecoverySource(
        self: *StreamChunkContext,
        source: []const u8,
        already_presented: bool,
    ) !void {
        if (source.len == 0) return;
        if (already_presented) {
            try self.raw_text.appendSlice(self.alloc, source);
            self.response_language_accepted = true;
            return;
        }
        try streamAssistantChunk(self, source);
        try flushAssistantStream(self);
    }
};

pub fn onStreamContentChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.markModelOutput();
    stream_ctx.streamed_output_bytes += chunk.len;
    publishTurnPhase(stream_ctx, .generating);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeContent(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=content err={s}", .{@errorName(err)});
        };
    }
    streamAssistantChunk(stream_ctx, chunk) catch {};
    if (stream_ctx.flush_assistant_stream_per_content_chunk) {
        flushAssistantStream(stream_ctx) catch {};
    }
}

pub fn onStreamReasoningChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.markModelOutput();
    stream_ctx.streamed_output_bytes += chunk.len;
    publishTurnPhase(stream_ctx, .thinking);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeReasoning(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=reasoning err={s}", .{@errorName(err)});
        };
    }
    if (stream_ctx.hooks.push_reasoning_delta) |push| {
        push(stream_ctx.hooks.ctx, chunk) catch |err| {
            debug_trace.logf("agent", "reasoning publication failed err={s}", .{@errorName(err)});
        };
    }
}

pub fn publishTurnPhase(stream_ctx: *StreamChunkContext, phase: types.TurnPhase) void {
    if (stream_ctx.published_phase == phase) return;
    stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_phase_update = .{
        .turn_id = stream_ctx.turn_id,
        .step_id = stream_ctx.step_id,
        .phase = phase,
    } }) catch |err| {
        debug_trace.logf("agent", "turn phase publication failed phase={s} err={s}", .{ @tagName(phase), @errorName(err) });
        return;
    };
    stream_ctx.published_phase = phase;
}

pub fn onStreamToolInputChunk(ctx: *anyopaque, chunk: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.streamed_output_bytes += chunk.len;
    publishTurnPhase(stream_ctx, .running);
    if (stream_ctx.token_progress) |progress| {
        pushTokenProgressUpdate(stream_ctx, progress.consumeToolInput(chunk)) catch |err| {
            debug_trace.logf("agent", "token progress publication failed source=tool_input err={s}", .{@errorName(err)});
        };
    }
}

pub fn onStreamToolInputProgress(ctx: *anyopaque, tool_id: []const u8, arguments: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.provisional_statuses.observeArguments(
        stream_ctx.hooks,
        stream_ctx.alloc,
        stream_ctx.turn_id,
        tool_id,
        arguments,
    ) catch |err| {
        debug_trace.logf("ui_activity", "streamed tool row not named call_id={s} err={s}", .{ tool_id, @errorName(err) });
    };
}

pub fn pushTokenProgressUpdate(stream_ctx: *StreamChunkContext, update: runtime_telemetry.TokenProgressUpdate) !void {
    switch (update) {
        .unchanged => {},
        .changed => {
            const progress = stream_ctx.token_progress orelse return;
            try stream_ctx.hooks.push_event(stream_ctx.hooks.ctx, .{ .turn_token_update = progress.tokenProgress() });
        },
        .invalid => debug_trace.logf("agent", "token progress observation ignored reason=invalid_sequence", .{}),
    }
}

pub fn onStreamToolStart(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8, label_value: ?[]const u8, arguments_json: ?[]const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    const first_tool_in_step = !stream_ctx.saw_tool_start;
    recordStreamToolStart(ctx, tool_id, tool_name);
    const preflight = runtime_tool_presentation.ProvisionalToolStatuses.preflight(stream_ctx.hooks.tool_registry, tool_name) orelse {
        publishTurnPhase(stream_ctx, .running);
        return;
    };
    stream_ctx.markModelOutput();
    flushAssistantStream(stream_ctx) catch {};
    if (stream_ctx.saw_visible_text and !stream_ctx.last_byte_was_newline) {
        stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = "\n" }) catch {};
        stream_ctx.recordTextOutput("\n");
    }
    if (first_tool_in_step and
        stream_ctx.saw_visible_text and
        stream_ctx.turn_id != 0 and
        stream_ctx.step_id != 0)
    {
        stream_ctx.provisional_statuses.presentation_group_id = .{
            .turn_id = stream_ctx.turn_id,
            .anchor_step_id = stream_ctx.step_id,
        };
    }
    publishTurnPhase(stream_ctx, .running);
    switch (preflight) {
        .ineligible => {},
        .eligible => |metadata| stream_ctx.provisional_statuses.publish(
            stream_ctx.hooks,
            stream_ctx.alloc,
            stream_ctx.turn_id,
            tool_id,
            tool_name,
            metadata.activity_kind,
            metadata.action_label,
            label_value,
            arguments_json,
        ) catch {},
    }
}

pub fn recordStreamToolStart(ctx: *anyopaque, tool_id: []const u8, tool_name: []const u8) void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(ctx));
    stream_ctx.saw_tool_start = true;
    stream_ctx.tool_starts.record(tool_id, tool_name);
    if (runtime_tool_presentation.streamStartMayHaveExecutedAtProvider(
        stream_ctx.hooks.tool_registry,
        tool_name,
    )) {
        stream_ctx.saw_provider_tool_start = true;
        if (!runtime_tool_presentation.providerToolOnlyReads(stream_ctx.hooks.tool_registry, tool_name)) {
            stream_ctx.saw_unrepeatable_provider_tool_start = true;
        }
    }
}

fn streamAssistantChunk(stream_ctx: *StreamChunkContext, chunk: []const u8) !void {
    if (chunk.len == 0) return;
    const alloc = stream_ctx.alloc;
    try stream_ctx.raw_text.appendSlice(alloc, chunk);
    if (stream_ctx.response_language_staging()) {
        if (!stream_ctx.response_language_hold_until_completion and
            stream_ctx.raw_text.items.len >= stream_ctx.response_language_next_probe_bytes)
        {
            const prefix = text_utils.utf8PrefixByBytes(
                stream_ctx.raw_text.items,
                response_language.probe_limit_bytes,
            );
            if (response_language.evidence(prefix).script == stream_ctx.response_language_expected) {
                try stream_ctx.accept_staged_response_language();
                return;
            } else if (stream_ctx.raw_text.items.len >= response_language.probe_limit_bytes) {
                stream_ctx.response_language_next_probe_bytes = std.math.maxInt(usize);
            } else {
                stream_ctx.response_language_next_probe_bytes = @min(
                    response_language.probe_limit_bytes,
                    @max(stream_ctx.raw_text.items.len +| 1, stream_ctx.raw_text.items.len *| 2),
                );
            }
        }
        try pushStagedAssistantTail(stream_ctx, chunk);
        return;
    }
    try publishAssistantChunkResolved(stream_ctx, chunk);
}

const ChunkSplitMode = enum {
    split_words,
    one_shot,
};

fn publishAssistantChunkResolved(stream_ctx: *StreamChunkContext, chunk: []const u8) !void {
    try publishAssistantChunkResolvedWithMode(stream_ctx, chunk, .split_words);
}

fn publishAssistantChunkResolvedWithMode(
    stream_ctx: *StreamChunkContext,
    chunk: []const u8,
    split_mode: ChunkSplitMode,
) !void {
    if (chunk.len == 0) return;
    const alloc = stream_ctx.alloc;
    try stream_ctx.start_response();
    try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_source = chunk });
    if (!stream_ctx.hooks.render_assistant_text) {
        if (std.mem.trim(u8, chunk, " \t\r\n").len > 0) stream_ctx.saw_visible_text = true;
        stream_ctx.recordTextOutput(chunk);
        return;
    }

    var start: usize = 0;
    var initial_prefix_to_emit: ?[]const u8 = null;
    var clear_initial_line_prefix = false;
    defer if (clear_initial_line_prefix) stream_ctx.initial_line_prefix.clearRetainingCapacity();
    if (!stream_ctx.saw_visible_text) {
        while (start < chunk.len and isTrimmedAssistantPrefixByte(chunk[start])) : (start += 1) {
            switch (chunk[start]) {
                ' ', '\t' => try stream_ctx.initial_line_prefix.append(alloc, chunk[start]),
                '\n' => stream_ctx.initial_line_prefix.clearRetainingCapacity(),
                else => {},
            }
        }
        if (start == chunk.len) return;
        if (hasResponseLeadingIndentedCodePrefix(stream_ctx.initial_line_prefix.items)) {
            initial_prefix_to_emit = stream_ctx.initial_line_prefix.items;
        }
        stream_ctx.saw_visible_text = true;
        clear_initial_line_prefix = true;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var completion = assistant_presentation.TableCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticTable,
    };
    var code_completion = assistant_presentation.CodeBlockCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticCodeBlock,
    };
    var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticThematicRule,
    };
    const table_completion: ?*const assistant_presentation.TableCompletion = if (stream_ctx.semantic_presentation != null)
        &completion
    else
        null;
    const semantic_code_completion: ?*const assistant_presentation.CodeBlockCompletion = if (stream_ctx.semantic_presentation != null)
        &code_completion
    else
        null;
    const semantic_thematic_rule_completion: ?*const assistant_presentation.ThematicRuleCompletion = if (stream_ctx.semantic_presentation != null)
        &thematic_rule_completion
    else
        null;
    const paces_steps = if (stream_ctx.semantic_presentation) |sink|
        sink.assistant_tail != null and sink.paced_steps
    else
        false;
    const EmitState = struct {
        stream_ctx: *StreamChunkContext,
        out: *std.ArrayList(u8),
        initial_prefix_to_emit: ?[]const u8,
        table_completion: ?*const assistant_presentation.TableCompletion,
        semantic_code_completion: ?*const assistant_presentation.CodeBlockCompletion,
        semantic_thematic_rule_completion: ?*const assistant_presentation.ThematicRuleCompletion,

        fn emitSlice(self: *@This(), alloc_arg: Allocator, slice: []const u8, _: usize, _: bool) !void {
            if (self.initial_prefix_to_emit) |prefix| {
                self.initial_prefix_to_emit = null;
                try self.stream_ctx.markdown.pushWithCompletions(alloc_arg, prefix, self.out, .{
                    .table = self.table_completion,
                    .code = self.semantic_code_completion,
                    .thematic_rule = self.semantic_thematic_rule_completion,
                });
            }
            try self.stream_ctx.markdown.pushWithCompletions(alloc_arg, slice, self.out, .{
                .table = self.table_completion,
                .code = self.semantic_code_completion,
                .thematic_rule = self.semantic_thematic_rule_completion,
            });
            if (self.out.items.len > 0) {
                try self.stream_ctx.hooks.push_text(self.stream_ctx.hooks.ctx, .{ .assistant_rendered = self.out.items });
                self.stream_ctx.recordTextOutput(self.out.items);
                self.out.clearRetainingCapacity();
            }
            try sendAssistantTail(self.stream_ctx);
        }
    };
    var emit_state = EmitState{
        .stream_ctx = stream_ctx,
        .out = &out,
        .initial_prefix_to_emit = initial_prefix_to_emit,
        .table_completion = table_completion,
        .semantic_code_completion = semantic_code_completion,
        .semantic_thematic_rule_completion = semantic_thematic_rule_completion,
    };
    try pushPacedMarkdownSteps(
        stream_ctx,
        alloc,
        &stream_ctx.markdown,
        chunk,
        start,
        paces_steps,
        !paces_steps or split_mode == .one_shot,
        &emit_state,
        EmitState.emitSlice,
    );
}

fn pushPacedMarkdownSteps(
    stream_ctx: *StreamChunkContext,
    alloc: Allocator,
    md: anytype,
    chunk: []const u8,
    start: usize,
    paces_steps: bool,
    force_one_shot: bool,
    emit_ctx: anytype,
    comptime emit_fn: anytype,
) !void {
    const open_tail_bytes = md.openTailByteCount();
    if (paces_steps and !force_one_shot and open_tail_bytes >= max_paced_tail_bytes) {
        traceLargeOpenTailFallback(stream_ctx, open_tail_bytes);
    }
    if (force_one_shot or open_tail_bytes >= max_paced_tail_bytes) {
        try emit_fn(emit_ctx, alloc, chunk[start..], chunk.len, true);
        return;
    }

    const total_pieces = countWordPieces(chunk, start);
    var step_index: usize = 0;
    var pos = start;
    while (pos < chunk.len) : (step_index += 1) {
        const current_open_bytes = md.openTailByteCount();
        if (step_index > 0 and current_open_bytes >= max_paced_tail_bytes) {
            traceLargeOpenTailFallback(stream_ctx, current_open_bytes);
            try emit_fn(emit_ctx, alloc, chunk[pos..], chunk.len, true);
            break;
        }
        const piece_end = nextGroupedPieceEnd(chunk, pos, step_index, total_pieces, max_word_steps_per_chunk);
        try emit_fn(emit_ctx, alloc, chunk[pos..piece_end], piece_end, false);
        pos = piece_end;
    }
}

fn traceLargeOpenTailFallback(stream_ctx: *StreamChunkContext, open_bytes: usize) void {
    if (stream_ctx.paced_tail_fallback_traced) return;
    stream_ctx.paced_tail_fallback_traced = true;
    debug_trace.logf(
        "agent",
        "paced tail split skipped kind=open_tail size={d} cap_bytes={d} reason=tail_bytes_limit",
        .{ open_bytes, max_paced_tail_bytes },
    );
}

fn countWordPieces(text: []const u8, start: usize) usize {
    var count: usize = 0;
    var pos = start;
    while (pos < text.len) {
        pos = display_width.nextWordPieceEnd(text, pos, false);
        count += 1;
    }
    return count;
}

fn nextGroupedPieceEnd(
    text: []const u8,
    pos: usize,
    step_index: usize,
    total_pieces: usize,
    max_steps: usize,
) usize {
    if (total_pieces <= max_steps) return display_width.nextWordPieceEnd(text, pos, false);
    const base = total_pieces / max_steps;
    const rem = total_pieces % max_steps;
    const group_count = base + @intFromBool(step_index < rem);
    var end = pos;
    var taken: usize = 0;
    while (taken < group_count and end < text.len) : (taken += 1) {
        end = display_width.nextWordPieceEnd(text, end, false);
    }
    return end;
}

fn pushStagedAssistantTail(stream_ctx: *StreamChunkContext, chunk: []const u8) !void {
    if (comptime !assistant_presentation.builds_previews) return;
    if (!stream_ctx.hooks.render_assistant_text) return;
    const sink = stream_ctx.semantic_presentation orelse return;
    if (sink.assistant_tail == null) return;

    const alloc = stream_ctx.alloc;
    if (!stream_ctx.staged_saw_visible_text) {
        stream_ctx.staged_link_id = stream_ctx.markdown.link_ids.*;
    }
    stream_ctx.staged_markdown.link_ids = &stream_ctx.staged_link_id;
    var start: usize = 0;
    var clear_staged_initial_prefix = false;
    defer if (clear_staged_initial_prefix) stream_ctx.staged_initial_line_prefix.clearRetainingCapacity();
    if (!stream_ctx.staged_saw_visible_text) {
        while (start < chunk.len and isTrimmedAssistantPrefixByte(chunk[start])) : (start += 1) {
            switch (chunk[start]) {
                ' ', '\t' => try stream_ctx.staged_initial_line_prefix.append(alloc, chunk[start]),
                '\n' => stream_ctx.staged_initial_line_prefix.clearRetainingCapacity(),
                else => {},
            }
        }
        if (start == chunk.len) return;
        if (hasResponseLeadingIndentedCodePrefix(stream_ctx.staged_initial_line_prefix.items)) {
            try stream_ctx.staged_markdown.pushWithCompletions(
                alloc,
                stream_ctx.staged_initial_line_prefix.items,
                &stream_ctx.staged_out,
                .{},
            );
        }
        stream_ctx.staged_saw_visible_text = true;
        clear_staged_initial_prefix = true;
    }

    const chunk_raw_start = stream_ctx.raw_text.items.len - chunk.len;
    const StagedEmitState = struct {
        stream_ctx: *StreamChunkContext,
        sink: SemanticPresentationSink,
        chunk_raw_start: usize,

        fn emitSlice(self: *@This(), alloc_arg: Allocator, slice: []const u8, piece_end: usize, force_deliver: bool) !void {
            try self.stream_ctx.staged_markdown.pushWithCompletions(
                alloc_arg,
                slice,
                &self.stream_ctx.staged_out,
                .{},
            );
            if (force_deliver or self.stream_ctx.staged_out.items.len < staged_tail_preview_cap_bytes) {
                try deliverStagedTailSnapshot(self.sink, self.stream_ctx);
                self.stream_ctx.staged_shown_bytes = if (force_deliver)
                    self.stream_ctx.raw_text.items.len
                else
                    self.chunk_raw_start + piece_end;
                self.stream_ctx.staged_words_since_preview = 0;
                return;
            }
            if (!self.stream_ctx.staged_preview_cap_traced) {
                self.stream_ctx.staged_preview_cap_traced = true;
                debug_trace.logf(
                    "agent",
                    "staged tail preview throttled staged_bytes={d} cap_bytes={d} stride_words={d}",
                    .{
                        self.stream_ctx.staged_out.items.len,
                        staged_tail_preview_cap_bytes,
                        staged_tail_preview_stride_words,
                    },
                );
            }
            self.stream_ctx.staged_words_since_preview += 1;
            if (self.stream_ctx.staged_words_since_preview >= staged_tail_preview_stride_words) {
                self.stream_ctx.staged_words_since_preview = 0;
                try deliverStagedTailSnapshot(self.sink, self.stream_ctx);
                self.stream_ctx.staged_shown_bytes = self.chunk_raw_start + piece_end;
            }
        }
    };
    var staged_state = StagedEmitState{
        .stream_ctx = stream_ctx,
        .sink = sink,
        .chunk_raw_start = chunk_raw_start,
    };
    try pushPacedMarkdownSteps(
        stream_ctx,
        alloc,
        &stream_ctx.staged_markdown,
        chunk,
        start,
        sink.paced_steps,
        !sink.paced_steps,
        &staged_state,
        StagedEmitState.emitSlice,
    );
}

fn deliverStagedTailSnapshot(
    sink: SemanticPresentationSink,
    stream_ctx: *StreamChunkContext,
) !void {
    const alloc = stream_ctx.alloc;
    var tail: std.ArrayList(assistant_presentation.Event) = .empty;
    defer deinitEventList(alloc, &tail);

    if (stream_ctx.staged_out.items.len > 0) {
        const text = try alloc.dupe(u8, stream_ctx.staged_out.items);
        errdefer alloc.free(text);
        try tail.append(alloc, .{ .text = text });
    }
    stream_ctx.tail_previews_built += 1;
    _ = try stream_ctx.staged_markdown.renderProvisional(alloc, &tail);
    if (tailAlreadyShown(stream_ctx, tail.items)) return;
    try deliverAssistantTail(sink, stream_ctx, try tail.toOwnedSlice(alloc));
}

fn tailAlreadyShown(stream_ctx: *const StreamChunkContext, tail: []const assistant_presentation.Event) bool {
    if (stream_ctx.committed_since_tail and tail.len > 0) return false;
    return eventSlicesEqual(tail, stream_ctx.sent_tail.items);
}

fn eventSlicesEqual(a: []const assistant_presentation.Event, b: []const assistant_presentation.Event) bool {
    if (a.len != b.len) return false;
    for (a, b) |lhs, rhs| {
        if (!eventsEqual(lhs, rhs)) return false;
    }
    return true;
}

fn eventsEqual(a: assistant_presentation.Event, b: assistant_presentation.Event) bool {
    const Tag = std.meta.Tag(assistant_presentation.Event);
    if (@as(Tag, a) != @as(Tag, b)) return false;
    return switch (a) {
        .text => |t| std.mem.eql(u8, t, b.text),
        .attempt_restart => |t| std.mem.eql(u8, t, b.attempt_restart),
        .thematic_rule, .attempt_start, .operational_text_shown => true,
        .code_block => |cb| std.mem.eql(u8, cb.language, b.code_block.language) and
            std.mem.eql(u8, cb.code, b.code_block.code),
        .table => |t| blk: {
            if (t.column_count != b.table.column_count) break :blk false;
            if (!std.mem.eql(assistant_presentation.TableColumnAlign, t.alignments, b.table.alignments)) break :blk false;
            if (t.rows.len != b.table.rows.len) break :blk false;
            for (t.rows, b.table.rows) |r1, r2| {
                if (r1.cells.len != r2.cells.len) break :blk false;
                for (r1.cells, r2.cells) |c1, c2| {
                    if (!std.mem.eql(u8, c1, c2)) break :blk false;
                }
            }
            break :blk true;
        },
        .assistant_tail => |events| eventSlicesEqual(events, b.assistant_tail),
    };
}

pub fn flushAssistantStream(stream_ctx: *StreamChunkContext) !void {
    if (stream_ctx.response_language_staging()) return;
    if (!stream_ctx.hooks.render_assistant_text) return;
    const alloc = stream_ctx.alloc;
    stream_ctx.initial_line_prefix.clearRetainingCapacity();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    var completion = assistant_presentation.TableCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticTable,
    };
    var code_completion = assistant_presentation.CodeBlockCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticCodeBlock,
    };
    var thematic_rule_completion = assistant_presentation.ThematicRuleCompletion{
        .ctx = stream_ctx,
        .deliver = deliverSemanticThematicRule,
    };
    const table_completion: ?*const assistant_presentation.TableCompletion = if (stream_ctx.semantic_presentation != null)
        &completion
    else
        null;
    const semantic_code_completion: ?*const assistant_presentation.CodeBlockCompletion = if (stream_ctx.semantic_presentation != null)
        &code_completion
    else
        null;
    const semantic_thematic_rule_completion: ?*const assistant_presentation.ThematicRuleCompletion = if (stream_ctx.semantic_presentation != null)
        &thematic_rule_completion
    else
        null;
    try stream_ctx.markdown.flushWithCompletions(alloc, &out, .{
        .table = table_completion,
        .code = semantic_code_completion,
        .thematic_rule = semantic_thematic_rule_completion,
    });
    if (out.items.len > 0) {
        const text = if (stream_ctx.trailing_newline_count >= 2 and beginsFootnoteProjection(out.items))
            out.items[1..]
        else
            out.items;
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = text });
        stream_ctx.recordTextOutput(text);
    }
    try sendAssistantTail(stream_ctx);
}

pub fn finishAssistantTail(stream_ctx: *StreamChunkContext) !void {
    if (comptime !assistant_presentation.builds_previews) return;
    const sink = stream_ctx.semantic_presentation orelse return;
    if (sink.assistant_tail == null) return;
    const empty = try stream_ctx.alloc.alloc(assistant_presentation.Event, 0);
    try deliverAssistantTail(sink, stream_ctx, empty);
}

fn sendAssistantTail(stream_ctx: *StreamChunkContext) !void {
    if (comptime !assistant_presentation.builds_previews) return;
    const sink = stream_ctx.semantic_presentation orelse return;
    if (sink.assistant_tail == null) return;
    const alloc = stream_ctx.alloc;
    var tail: std.ArrayList(assistant_presentation.Event) = .empty;
    defer deinitEventList(alloc, &tail);
    stream_ctx.tail_previews_built += 1;
    _ = try stream_ctx.markdown.renderProvisional(alloc, &tail);
    if (tailAlreadyShown(stream_ctx, tail.items)) return;
    try deliverAssistantTail(sink, stream_ctx, try tail.toOwnedSlice(alloc));
}

fn deliverAssistantTail(
    sink: SemanticPresentationSink,
    stream_ctx: *StreamChunkContext,
    events: []assistant_presentation.Event,
) !void {
    const alloc = stream_ctx.alloc;
    errdefer assistant_presentation.freeEventSlice(alloc, events);
    var sent: std.ArrayList(assistant_presentation.Event) = .empty;
    errdefer deinitEventList(alloc, &sent);
    try appendClonedEvents(alloc, &sent, events);
    try sink.assistant_tail.?(sink.ctx, alloc, events);
    deinitEventList(alloc, &stream_ctx.sent_tail);
    stream_ctx.sent_tail = sent;
    stream_ctx.committed_since_tail = false;
}

fn appendClonedEvents(
    alloc: Allocator,
    list: *std.ArrayList(assistant_presentation.Event),
    source: []const assistant_presentation.Event,
) !void {
    for (source) |event| {
        var cloned = try event.clone(alloc);
        errdefer cloned.deinit(alloc);
        try list.append(alloc, cloned);
    }
}

fn deinitEventList(alloc: Allocator, list: *std.ArrayList(assistant_presentation.Event)) void {
    for (list.items) |*event| event.deinit(alloc);
    list.deinit(alloc);
}

fn beginsFootnoteProjection(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "\n\x1b[2m[");
}

fn deliverSemanticTable(raw: *anyopaque, table: TablePayload, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));
    const alloc = stream_ctx.alloc;

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    var compatibility: std.ArrayList(u8) = .empty;
    defer compatibility.deinit(alloc);
    try assistant_presentation.renderTablePayload(alloc, table, &compatibility);
    const sink = stream_ctx.semantic_presentation orelse return error.MissingTableSink;
    try sink.table(sink.ctx, table);
    stream_ctx.recordSemanticBoundary();
}

fn deliverSemanticCodeBlock(raw: *anyopaque, block: CodeBlockPayload, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));
    const alloc = stream_ctx.alloc;

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    var compatibility: std.ArrayList(u8) = .empty;
    defer compatibility.deinit(alloc);
    try assistant_presentation.renderCodeBlockPayload(alloc, block, &compatibility);
    const sink = stream_ctx.semantic_presentation orelse return error.MissingCodeBlockSink;
    try sink.code_block(sink.ctx, block);
    stream_ctx.recordSemanticBoundary();
}

fn deliverSemanticThematicRule(raw: *anyopaque, out: *std.ArrayList(u8)) !void {
    const stream_ctx: *StreamChunkContext = @ptrCast(@alignCast(raw));
    const alloc = stream_ctx.alloc;

    if (out.items.len > 0) {
        try stream_ctx.hooks.push_text(stream_ctx.hooks.ctx, .{ .assistant_rendered = out.items });
        stream_ctx.recordTextOutput(out.items);
        out.clearRetainingCapacity();
    }

    var compatibility: std.ArrayList(u8) = .empty;
    defer compatibility.deinit(alloc);
    try assistant_presentation.writeHorizontalRule(alloc, &compatibility);
    const sink = stream_ctx.semantic_presentation orelse return error.MissingThematicRuleSink;
    try sink.thematic_rule(sink.ctx);
    stream_ctx.recordSemanticBoundary();
}

pub fn emitProviderLengthNotice(hooks: *const AgentRuntimeDeps, disposition: types.ProviderCompletionDisposition) !void {
    if (disposition != .length_limited) return;
    try hooks.pushWarningNotice("The response hit the provider's length limit and may be incomplete.");
}

pub fn finishLengthLimitedToolCallCompletion(
    hooks: *const AgentRuntimeDeps,
    arena: Allocator,
    completion: types.ModelCompletion,
    streamed_content_len: usize,
    earlier: []const u8,
    blocker: []const u8,
) ![]const u8 {
    const has_content = completion.content != null and completion.content.?.len > 0;
    const normalized = if (has_content) try normalizeAssistantTextForDisplay(arena, completion.content.?) else "";
    const whole = if (earlier.len == 0)
        normalized
    else
        try normalizeAssistantTextForDisplay(arena, try std.mem.concat(arena, u8, &.{ earlier, completion.content orelse "" }));
    const rendered = if (whole.len > 0)
        try arena.print("{s}\n\n{s}", .{ whole, blocker })
    else
        blocker;

    if (!has_content or streamed_content_len == 0) {
        if (has_content) {
            try hooks.push_text(hooks.ctx, .{ .assistant_source = completion.content.? });
            try hooks.push_text(hooks.ctx, .{ .assistant_rendered = normalized });
            try hooks.push_text(hooks.ctx, .{ .saved_reply = "\n\n" });
        }
        try hooks.push_text(hooks.ctx, .{ .saved_reply = blocker });
        try hooks.push_text(hooks.ctx, .{ .saved_reply = "\n" });
    } else {
        try hooks.push_text(hooks.ctx, .{ .saved_reply = "\n" });
        try hooks.push_text(hooks.ctx, .{ .saved_reply = blocker });
        try hooks.push_text(hooks.ctx, .{ .saved_reply = "\n" });
    }
    return rendered;
}

pub fn normalizeAssistantTextForDisplay(alloc: Allocator, raw_text: []const u8) Allocator.Error![]u8 {
    const base = sanitizeAssistantText(raw_text);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var saw_visible_text = false;
    var pending_stars: u8 = 0;

    for (base) |byte| {
        if (!saw_visible_text and isTrimmedAssistantPrefixByte(byte)) {
            continue;
        }
        saw_visible_text = true;

        if (byte == '*') {
            if (pending_stars < std.math.maxInt(u8)) {
                pending_stars += 1;
            }
            continue;
        }
        pending_stars = 0;

        if (byte == '`') continue;
        out.writer.writeByte(byte) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
    }

    out.shrinkRetainingCapacity(std.mem.trimEnd(u8, out.written(), " \t\r\n").len);
    return out.toOwnedSlice();
}

pub fn textForCompletedPresentation(raw_text: []const u8, normalized_text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, raw_text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            return raw_text;
        }
    }
    return normalized_text;
}

fn isTrimmedAssistantPrefixByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn hasResponseLeadingIndentedCodePrefix(prefix: []const u8) bool {
    return prefix.len > 0 and (prefix[0] == '\t' or (prefix.len >= 4 and std.mem.eql(u8, prefix[0..4], "    ")));
}

const StreamCapture = struct {
    lifecycle_events: std.ArrayList(types.ToolLifecycleEvent) = .empty,
    source_spans: std.ArrayList([]u8) = .empty,
    text_spans: std.ArrayList([]u8) = .empty,
    tables: std.ArrayList(TablePayload) = .empty,
    code_blocks: std.ArrayList(assistant_presentation.CodeBlockPayload) = .empty,
    thematic_rule_count: usize = 0,
    token_progress_updates: std.ArrayList(types.TurnTokenProgress) = .empty,
    phase_updates: std.ArrayList(types.TurnPhase) = .empty,
    trace: std.ArrayList(StreamTraceEntry) = .empty,
    presentation_order: std.ArrayList(PresentationEntry) = .empty,
    capture_alloc: Allocator = std.testing.allocator,
    event_error: ?anyerror = null,
    source_error: ?anyerror = null,
    text_error: ?anyerror = null,
    lifecycle_error: ?anyerror = null,
    event_calls: usize = 0,
    source_calls: usize = 0,
    text_calls: usize = 0,
    lifecycle_calls: usize = 0,

    fn deinit(self: *@This(), alloc: Allocator) void {
        self.lifecycle_events.deinit(alloc);
        for (self.source_spans.items) |text| alloc.free(text);
        self.source_spans.deinit(alloc);
        for (self.text_spans.items) |text| alloc.free(text);
        self.text_spans.deinit(alloc);
        for (self.tables.items) |*table| table.deinit(alloc);
        self.tables.deinit(alloc);
        for (self.code_blocks.items) |*block| block.deinit(alloc);
        self.code_blocks.deinit(alloc);
        self.token_progress_updates.deinit(alloc);
        self.phase_updates.deinit(alloc);
        self.trace.deinit(alloc);
        self.presentation_order.deinit(alloc);
    }

    fn hooks(self: *@This()) AgentRuntimeDeps {
        return .{
            .ctx = self,
            .tool_registry = test_tool_registry,
            .append_runtime_context = noopAppendRuntimeContext,
            .request_tool_permission = noopRequestPermission,
            .describe_tool_action = noopDescribeAction,
            .describe_tool_action_completed = noopDescribeAction,
            .describe_tool_action_denied = noopDescribeDenied,
            .permission_target_for_call = noopPermissionTarget,
            .execute_tool_call = noopExecute,
            .publish_committed_file_handoff = noopPublishCommittedFileHandoff,
            .propagate_history_turn = noopPropagateHistory,
            .propagate_grant = noopPropagateGrant,
            .push_event = captureEvent,
            .push_text = captureText,
            .push_tool_lifecycle = captureToolLifecycle,
            .push_diff_block = noopPushDiff,
            .push_system_notice = noopSystemNotice,
            .push_command_output_complete = noopCommandOutputComplete,
            .push_http_error = noopHttpError,
            .format_tool_execution_error = noopFormatError,
        };
    }

    fn captureAssistantTail(_: *anyopaque, alloc: Allocator, events: []assistant_presentation.Event) !void {
        assistant_presentation.freeEventSlice(alloc, events);
    }

    fn semanticPresentationSink(self: *@This()) SemanticPresentationSink {
        return .{
            .ctx = self,
            .table = captureTable,
            .code_block = captureCodeBlock,
            .thematic_rule = captureThematicRule,
            .assistant_tail = captureAssistantTail,
        };
    }

    fn noopAppendRuntimeContext(_: *anyopaque, _: Allocator, _: []const u8, _: *std.ArrayList(ChatMessage)) !void {}
    fn noopRequestPermission(_: *anyopaque, _: Allocator, _: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, _: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        return .{ .decision = .once, .execution_authority = .ordinary };
    }
    fn noopDescribeAction(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, call.name);
    }
    fn noopDescribeDenied(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        return arena.print("{s} {s}", .{ label, call.name });
    }
    fn noopPermissionTarget(_: *anyopaque, arena: Allocator, _: ToolCall, _: []const []const u8) ![]const u8 {
        return arena.dupe(u8, "");
    }
    fn noopExecute(_: *anyopaque, _: runtime_tool_contracts.ToolExecutionRequest) !ToolExecutionResult {
        return .{ .model_output = "" };
    }
    fn noopPublishCommittedFileHandoff(_: *anyopaque, _: file_mutation.CommittedFileHandoff) SecondaryPublicationReport {
        return .{ .diff = .skipped, .tracker = .skipped };
    }
    fn noopPropagateHistory(_: *anyopaque, _: HistoryTurn) !void {}
    fn noopPropagateGrant(_: *anyopaque, _: []const u8, _: []const u8, _: u64) !void {}
    fn noopPushDiff(_: *anyopaque, _: DiffEntryPayload) !void {}
    fn noopSystemNotice(_: *anyopaque, _: []const u8) !void {}
    fn noopCommandOutputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
    fn noopHttpError(_: *anyopaque, _: std.http.Status, _: []const u8, _: ?types.CredentialSource) !void {}
    fn noopFormatError(_: *anyopaque, arena: Allocator, _: []const u8, err: anyerror) ![]const u8 {
        return arena.print("{s}", .{@errorName(err)});
    }

    fn captureToolLifecycle(raw: *anyopaque, event: types.ToolLifecycleEvent) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        self.lifecycle_calls += 1;
        if (self.lifecycle_error) |err| return err;
        try self.lifecycle_events.append(self.capture_alloc, event);
        const index = self.lifecycle_events.items.len - 1;
        switch (event) {
            .provisional => try self.trace.append(self.capture_alloc, .{ .provisional = index }),
            .progress => try self.trace.append(self.capture_alloc, .{ .progress = index }),
            else => {},
        }
    }

    fn captureEvent(raw: *anyopaque, event: WorkerEvent) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        self.event_calls += 1;
        if (self.event_error) |err| return err;
        const progress = switch (event) {
            .turn_token_update => |update| update,
            .turn_phase_update => |update| {
                try self.phase_updates.append(self.capture_alloc, update.phase);
                try self.trace.append(self.capture_alloc, .{ .turn_phase = update.phase });
                return;
            },
            else => return,
        };
        try self.token_progress_updates.append(self.capture_alloc, progress);
    }

    fn captureText(raw: *anyopaque, emission: runtime_deps.TextEmission) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        switch (emission) {
            .assistant_started => return,
            .assistant_source => |text| {
                self.source_calls += 1;
                if (self.source_error) |err| return err;
                try self.source_spans.ensureUnusedCapacity(self.capture_alloc, 1);
                const owned = try self.capture_alloc.dupe(u8, text);
                self.source_spans.appendAssumeCapacity(owned);
                return;
            },
            .assistant_rendered, .assistant_restarted, .operational, .turn_failure, .saved_reply => {},
        }

        self.text_calls += 1;
        if (self.text_error) |err| return err;

        const text = switch (emission) {
            .assistant_started => unreachable,
            .assistant_source => unreachable,
            .assistant_rendered => |text| text,
            .assistant_restarted => |text| text,
            .operational, .turn_failure, .saved_reply => |text| text,
        };

        try self.text_spans.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.trace.ensureUnusedCapacity(self.capture_alloc, 1);
        const owned = try self.capture_alloc.dupe(u8, text);
        self.text_spans.appendAssumeCapacity(owned);
        self.presentation_order.appendAssumeCapacity(.text);
        self.trace.appendAssumeCapacity(.{ .text = self.text_spans.items.len - 1 });
    }

    fn captureTable(raw: *anyopaque, table: TablePayload) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.tables.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        self.tables.appendAssumeCapacity(table);
        self.presentation_order.appendAssumeCapacity(.table);
    }

    fn captureCodeBlock(raw: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.code_blocks.ensureUnusedCapacity(self.capture_alloc, 1);
        try self.presentation_order.ensureUnusedCapacity(self.capture_alloc, 1);
        self.code_blocks.appendAssumeCapacity(block);
        self.presentation_order.appendAssumeCapacity(.code_block);
    }

    fn captureThematicRule(raw: *anyopaque) !void {
        const self: *StreamCapture = @ptrCast(@alignCast(raw));
        try self.presentation_order.append(self.capture_alloc, .thematic_rule);
        self.thematic_rule_count += 1;
    }
};

const PresentationEntry = enum { text, table, code_block, thematic_rule };

const StreamTraceEntry = union(enum) {
    text: usize,
    provisional: usize,
    progress: usize,
    turn_phase: types.TurnPhase,
};

const StagedTailCapture = struct {
    alloc: Allocator,
    calls: usize = 0,
    last_events: usize = 0,
    last_text: std.ArrayList(u8) = .empty,

    fn deinit(self: *StagedTailCapture) void {
        self.last_text.deinit(self.alloc);
    }

    fn push(raw: *anyopaque, a: Allocator, events: []assistant_presentation.Event) anyerror!void {
        const self: *StagedTailCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last_events = events.len;
        self.last_text.clearRetainingCapacity();
        for (events) |event| switch (event) {
            .text => |text| try self.last_text.appendSlice(self.alloc, text),
            else => {},
        };
        assistant_presentation.freeEventSlice(a, events);
    }

    fn nopTable(_: *anyopaque, table: TablePayload) anyerror!void {
        var owned = table;
        owned.deinit(std.testing.allocator);
    }

    fn nopCodeBlock(_: *anyopaque, block: assistant_presentation.CodeBlockPayload) anyerror!void {
        var owned = block;
        owned.deinit(std.testing.allocator);
    }

    fn nopRule(_: *anyopaque) anyerror!void {}
};
