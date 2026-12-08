const std = @import("std");
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
const diff = @import("../../core/output/diff.zig");
const types = @import("../../core/shared/types.zig");
const command_output_content = @import("../../core/tooling/command_output_content.zig");
const command_output_runtime = @import("command_output_runtime.zig");
const source_preparation = @import("source_preparation.zig");
const transcript_runtime = @import("runtime.zig");
const transcript_store = @import("store.zig");
const question_resolution = @import("../render_engine/question_resolution.zig");

const Allocator = std.mem.Allocator;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

pub const ResumeProjection = struct {
    runtime: TranscriptRuntime,
    alloc: Allocator,
    created_at_ms: i64,
    publication_source: ?transcript_runtime.TranscriptPreparationSource = null,
    pending_diffs: std.ArrayList(diff.DiffEntry) = .empty,
    next_diff_id: u32,
    finalized: bool = false,
    consumed: bool = false,

    pub fn init(
        alloc: Allocator,
        source: *TranscriptRuntime,
        created_at_ms: i64,
        next_diff_id: u32,
    ) !ResumeProjection {
        return .{
            .runtime = try transcript_store.cloneDetachedPresentationState(source, alloc),
            .alloc = alloc,
            .created_at_ms = created_at_ms,
            .next_diff_id = next_diff_id,
        };
    }

    pub fn initEmpty(
        alloc: Allocator,
        source: *TranscriptRuntime,
        created_at_ms: i64,
        next_diff_id: u32,
    ) !ResumeProjection {
        var projection = try init(alloc, source, created_at_ms, next_diff_id);
        projection.runtime.clearTranscript(alloc);
        projection.runtime.notebook.next_entry_id = 1;
        return projection;
    }

    pub fn deinit(self: *ResumeProjection) void {
        if (!self.consumed) self.runtime.deinit(self.alloc);
        if (self.publication_source) |*source| source.deinit(self.alloc);
        for (self.pending_diffs.items) |*entry| entry.deinit(std.heap.c_allocator);
        self.pending_diffs.deinit(std.heap.c_allocator);
        self.* = undefined;
    }

    fn appendEntry(self: *ResumeProjection, entry: transcript_runtime.TranscriptEntry) !u32 {
        const entry_id = entry.id();
        try self.runtime.notebook.entries.append(self.alloc, entry);
        self.runtime.notebook.next_entry_id +%= 1;
        self.runtime.notebook.replaceable_last_line = false;
        self.runtime.notebook.replaceable_start = 0;
        return entry_id;
    }

    pub fn setCreatedAtMs(self: *ResumeProjection, created_at_ms: i64) void {
        if (created_at_ms > 0) self.created_at_ms = created_at_ms;
    }

    pub fn appendNotice(self: *ResumeProjection, notice: types.SemanticNotice) !u32 {
        const owned = try types.dupeSemanticNotice(self.alloc, notice);
        errdefer types.freeSemanticNotice(self.alloc, owned);
        return self.appendEntry(.{ .semantic_notice = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .topic = owned.topic,
            .tone = owned.tone,
            .body = owned.body,
            .visibility = owned.visibility,
            .detail = owned.detail,
            .detail_visibility = owned.detail_visibility,
        } });
    }

    pub fn appendUserTurn(self: *ResumeProjection, turn: types.UserTurn) !u32 {
        const owned = try types.dupeUserTurn(self.alloc, turn);
        errdefer {
            types.freeUserTurn(self.alloc, owned);
        }
        return self.appendEntry(.{ .user_turn = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .turn = owned,
        } });
    }

    pub fn appendRawClassified(
        self: *ResumeProjection,
        text: []const u8,
        class: transcript_runtime.RawEntryClass,
    ) !u32 {
        if (text.len == 0) return 0;
        const owned = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(owned);
        return self.appendRawOwned(owned, class);
    }

    fn appendRawOwned(
        self: *ResumeProjection,
        owned: []u8,
        class: transcript_runtime.RawEntryClass,
    ) !u32 {
        errdefer self.alloc.free(owned);
        return self.appendEntry(.{ .raw_bytes = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .bytes = owned,
            .class = class,
        } });
    }

    pub fn appendToolStatus(
        self: *ResumeProjection,
        kind: types.ToolOutcomeKind,
        summary: []const u8,
    ) !u32 {
        const line = try transcript_runtime.formatHistoricalToolStatusLine(
            self.alloc,
            kind,
            summary,
        );
        return self.appendRawOwned(line, .tool_status);
    }

    pub fn appendAssistantText(self: *ResumeProjection, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.runtime.tailAssistantSegments()) |segments| {
            try segments.text.appendSlice(self.alloc, text);
            return;
        }
        var segments: transcript_runtime.AssistantTurnSegments = .{};
        errdefer segments.deinit(self.alloc);
        try segments.text.appendSlice(self.alloc, text);
        _ = try self.appendEntry(.{ .assistant_turn = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .segments = segments,
        } });
    }

    pub fn appendAssistantTable(
        self: *ResumeProjection,
        table: assistant_presentation.TablePayload,
    ) !void {
        _ = try self.appendEntry(.{ .assistant_table = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .table = table,
        } });
    }

    pub fn appendAssistantCodeBlock(
        self: *ResumeProjection,
        block: assistant_presentation.CodeBlockPayload,
    ) !void {
        _ = try self.appendEntry(.{ .assistant_code_block = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .block = block,
        } });
    }

    pub fn appendQuestionAnswers(self: *ResumeProjection, answers: []const types.QuestionAnswer) !u32 {
        const owned = try question_resolution.dupeAnswers(self.alloc, answers);
        errdefer question_resolution.freeAnswers(self.alloc, owned);
        return self.appendEntry(.{ .question_answers = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
            .answers = owned,
        } });
    }

    pub fn appendAssistantThematicRule(self: *ResumeProjection) !void {
        _ = try self.appendEntry(.{ .assistant_thematic_rule = .{
            .id = self.runtime.notebook.next_entry_id,
            .created_at_ms = self.created_at_ms,
        } });
    }

    pub fn appendTurnSummary(self: *ResumeProjection, summary: types.TurnSummary) !void {
        _ = try self.runtime.appendTurnSummaryEntry(self.alloc, summary);
    }

    pub fn appendCommandOutput(
        self: *ResumeProjection,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_output_content.Stream,
        text: []const u8,
    ) !void {
        var metrics: types.Metrics = .{};
        _ = try command_output_runtime.writeCommandOutputChunkDetached(
            &self.runtime,
            self.alloc,
            &metrics,
            self.runtime.retainedTranscriptStyles(),
            lifecycle_id,
            stream,
            text,
            true,
            self.created_at_ms,
        );
    }

    pub fn finishCommandOutput(
        self: *ResumeProjection,
        lifecycle_id: ?types.ToolLifecycleId,
    ) !void {
        try command_output_runtime.flushCommandOutputSummaryDetached(
            &self.runtime,
            self.alloc,
            self.runtime.retainedTranscriptStyles(),
            lifecycle_id,
            self.created_at_ms,
        );
    }

    pub fn attachHistoricalToolDetail(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
    ) !void {
        try self.runtime.attachHistoricalToolDetail(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
        );
    }

    pub fn attachSubagentReportDetail(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
    ) !void {
        try self.runtime.attachSubagentReportDetail(self.alloc, entry_id, call, result);
    }

    pub fn setHistoricalToolCommandMetadata(
        self: *ResumeProjection,
        entry_id: u32,
        display: []const u8,
        action_label: []const u8,
    ) !void {
        try self.runtime.setToolCommandMetadataForEntry(
            self.alloc,
            entry_id,
            display,
            action_label,
        );
    }

    pub fn attachHistoricalToolDetailWithLifecycle(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
        lifecycle_id: types.ToolLifecycleId,
    ) !void {
        try self.runtime.attachHistoricalToolDetailWithLifecycle(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
            lifecycle_id,
        );
    }

    pub fn attachHistoricalToolDetailAfterCommandOutput(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
        result: types.PersistedToolResult,
    ) !void {
        try self.runtime.attachHistoricalToolDetailAfterCommandOutputDetached(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
        );
    }

    pub fn attachHistoricalBridgeCall(
        self: *ResumeProjection,
        entry_id: u32,
        tool: []const u8,
        outcome: types.ToolOutcomeKind,
    ) !void {
        try self.runtime.attachHistoricalBridgeCall(self.alloc, entry_id, tool, outcome);
    }

    pub fn attachHistoricalMcpToolName(self: *ResumeProjection, entry_id: u32, name: types.McpToolName) !void {
        try self.runtime.attachHistoricalMcpToolName(self.alloc, entry_id, name);
    }

    pub fn attachHistoricalToolCallWithoutResult(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
    ) !void {
        try self.runtime.attachHistoricalToolCallWithoutResult(
            self.alloc,
            entry_id,
            call,
        );
    }

    pub fn attachHistoricalCommandOutput(
        self: *ResumeProjection,
        entry_id: u32,
    ) void {
        self.runtime.attachHistoricalCommandOutput(self.alloc, entry_id);
    }

    pub fn attachHistoricalCancelledCommandDetail(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        command_artifact_handle: ?[]const u8,
        replayed_output: bool,
    ) !void {
        try self.runtime.attachHistoricalCancelledCommandDetail(
            self.alloc,
            entry_id,
            call,
            command_artifact_handle,
            replayed_output,
        );
    }

    pub fn attachHistoricalCancelledCallDetail(
        self: *ResumeProjection,
        entry_id: u32,
        call: types.ToolCall,
        activity_kind: types.ToolActivityKind,
    ) !void {
        try self.runtime.attachHistoricalCancelledCallDetail(self.alloc, entry_id, call, activity_kind);
    }

    pub fn appendDiff(self: *ResumeProjection, payload: diff.DiffEntryPayload) !void {
        const c_alloc = std.heap.c_allocator;
        var owns_payload = true;
        errdefer if (owns_payload) diff.freeDiffEntryPayload(c_alloc, payload);

        const id = self.next_diff_id;
        const wrapped = try diff.wrapWithMarkers(c_alloc, id, payload.preview);
        defer c_alloc.free(wrapped);
        _ = try self.appendRawClassified(wrapped, .diff_block);
        try self.pending_diffs.append(c_alloc, .{ .id = id, .full = payload.full, .deferred = payload.deferred });
        c_alloc.free(payload.preview);
        owns_payload = false;
        self.next_diff_id += 1;
    }

    pub fn finalize(self: *ResumeProjection) !void {
        return self.finalizeForPresentation(false);
    }

    pub fn finalizeLivePresentation(self: *ResumeProjection) !void {
        return self.finalizeForPresentation(true);
    }

    fn finalizeForPresentation(
        self: *ResumeProjection,
        allow_open_command_block: bool,
    ) !void {
        return self.finalizeInner(allow_open_command_block) catch |err| switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => err,
        };
    }

    fn finalizeInner(
        self: *ResumeProjection,
        allow_open_command_block: bool,
    ) !void {
        std.debug.assert(!self.finalized);
        std.debug.assert(!self.consumed);
        std.debug.assert(
            allow_open_command_block or
                self.runtime.notebook.command_output_display.open_command_block == null,
        );

        _ = try command_output_runtime.syncCommandOutputBlockEntries(
            &self.runtime,
            self.alloc,
        );
        const retention_changed = try self.runtime.pruneOrphanedCommandStateAndReport(self.alloc);
        var source = try source_preparation.prepareTranscriptSource(
            &self.runtime,
            self.alloc,
            null,
        );
        source.ensureLineIndex(self.alloc) catch |err| {
            source.deinit(self.alloc);
            return err;
        };
        self.publication_source = source;

        if (!retention_changed) {
            self.runtime.notebook.transcript.clearRetainingCapacity();
            self.runtime.notebook.replaceable_last_line = false;
            self.runtime.notebook.replaceable_start = 0;
            _ = try transcript_store.appendCappedWithinCapacity(
                &self.runtime.notebook.transcript,
                self.alloc,
                self.publication_source.?.bytes,
                self.runtime.notebook.max_transcript_bytes,
                &self.runtime.notebook.replaceable_last_line,
                &self.runtime.notebook.replaceable_start,
            );
            self.runtime.notebook.last_rendered_cols = self.runtime.layout.cols;
            self.runtime.notebook.transcript_cache_origin_untrimmed =
                self.runtime.notebook.transcript.items.len == self.publication_source.?.bytes.len;
        }
        self.runtime.recomputeCursorFromTranscript();
        self.finalized = true;
    }

    pub fn install(self: *ResumeProjection, target: *TranscriptRuntime) void {
        std.debug.assert(self.finalized);
        std.debug.assert(!self.consumed);

        std.mem.swap(@TypeOf(target.notebook.entries), &target.notebook.entries, &self.runtime.notebook.entries);
        std.mem.swap(@TypeOf(target.notebook.tool_details), &target.notebook.tool_details, &self.runtime.notebook.tool_details);
        std.mem.swap(
            @TypeOf(target.notebook.folded_command_blocks),
            &target.notebook.folded_command_blocks,
            &self.runtime.notebook.folded_command_blocks,
        );
        std.mem.swap(
            @TypeOf(target.notebook.command_output_blocks),
            &target.notebook.command_output_blocks,
            &self.runtime.notebook.command_output_blocks,
        );
        std.mem.swap(@TypeOf(target.notebook.transcript), &target.notebook.transcript, &self.runtime.notebook.transcript);
        target.notebook.next_entry_id = self.runtime.notebook.next_entry_id;
        target.notebook.last_rendered_cols = self.runtime.notebook.last_rendered_cols;
        target.notebook.transcript_cache_origin_untrimmed =
            self.runtime.notebook.transcript_cache_origin_untrimmed;
        target.notebook.command_output_display = self.runtime.notebook.command_output_display;
        target.command_output_render = self.runtime.command_output_render;
        target.notebook.replaceable_last_line = self.runtime.notebook.replaceable_last_line;
        target.replaceable_row = self.runtime.replaceable_row;
        target.notebook.replaceable_start = self.runtime.notebook.replaceable_start;
        const installed = self.publication_source.?;
        self.publication_source = null;
        target.recomputeCursorFromTranscript();
        target.reconcileDetachedInstallSource(installed.bytes);
        target.markTranscriptDirty();
        target.adoptInstalledFlowSource(self.alloc, installed);

        self.consumed = true;
        self.runtime.deinit(self.alloc);
    }

    pub fn intoArchivedRuntime(self: *ResumeProjection) !TranscriptRuntime {
        std.debug.assert(!self.finalized);
        std.debug.assert(!self.consumed);
        _ = try command_output_runtime.syncCommandOutputBlockEntries(&self.runtime, self.alloc);
        self.finalized = true;
        self.consumed = true;
        return self.runtime;
    }

    pub fn intoRuntime(self: *ResumeProjection) TranscriptRuntime {
        std.debug.assert(self.finalized);
        std.debug.assert(!self.consumed);
        const installed = self.publication_source.?;
        self.publication_source = null;
        self.runtime.reconcileDetachedInstallSource(installed.bytes);
        self.runtime.markTranscriptDirty();
        self.runtime.adoptInstalledFlowSource(self.alloc, installed);

        self.consumed = true;
        return self.runtime;
    }

    pub fn takePendingDiffs(
        self: *ResumeProjection,
    ) std.ArrayList(diff.DiffEntry) {
        std.debug.assert(self.finalized);
        std.debug.assert(!self.consumed);
        const pending = self.pending_diffs;
        self.pending_diffs = .empty;
        return pending;
    }
};
