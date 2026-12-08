const std = @import("std");
const durable_model = @import("../../shared/durable_model.zig");
const types = @import("../../shared/types.zig");
const checkpoint_codec = @import("checkpoint.zig");
const session_codec = @import("../../session/session_codec.zig");
const runtime_prompt_context = @import("prompt_context.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const toolbox = @import("../../tooling/toolbox.zig");
const compactor = @import("../../compactor/compactor.zig");

const Allocator = std.mem.Allocator;

pub const ToolboxMenu = struct {
    bytes: ?[]u8 = null,
    entries_hash: u64 = 0,
    noted_hash: u64 = 0,

    pub fn clear(self: *ToolboxMenu, alloc: Allocator) void {
        if (self.bytes) |buf| alloc.free(buf);
        self.* = .{};
    }

    pub fn get(self: *const ToolboxMenu) ?[]const u8 {
        return self.bytes;
    }

    pub fn keep(self: *ToolboxMenu, alloc: Allocator, lead: []const u8, menu: []const u8, entries_hash: u64) Allocator.Error!void {
        std.debug.assert(menu.len <= toolbox.max_menu_bytes);
        const kept_lead = if (lead.len <= toolbox.max_lead_bytes) lead else "";
        const buf = try alloc.alloc(u8, kept_lead.len + menu.len);
        @memcpy(buf[0..kept_lead.len], kept_lead);
        @memcpy(buf[kept_lead.len..][0..menu.len], menu);
        if (self.bytes) |old| alloc.free(old);
        self.bytes = buf;
        self.entries_hash = entries_hash;
        self.noted_hash = entries_hash;
    }

    fn keepSaved(self: *ToolboxMenu, alloc: Allocator, text: []const u8, entries_hash: u64) Allocator.Error!void {
        if (text.len > toolbox.max_lead_bytes + toolbox.max_menu_bytes) {
            debug_trace.logf("toolbox", "saved menu dropped bytes={d}: larger than any menu; the next request renders one", .{text.len});
            self.clear(alloc);
            return;
        }
        const buf = try alloc.dupe(u8, text);
        if (self.bytes) |old| alloc.free(old);
        self.bytes = buf;
        self.entries_hash = entries_hash;
        self.noted_hash = entries_hash;
    }

    fn restoreTurn(self: *ToolboxMenu, alloc: Allocator, execution: types.ExecutionMemory, compactions: usize) Allocator.Error!void {
        if (self.bytes == null) if (execution.toolbox_menu) |menu| try self.keepSaved(alloc, menu.text, menu.entries_hash);
        const noted = execution.toolbox_noted orelse return;
        if (self.bytes != null and noted.compaction_count >= compactions) self.noted_hash = noted.entries_hash;
    }
};

pub fn compactionCount(history: []const types.HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| switch (turn) {
        .compacted_summary => |entry| if (compactor.replacesPriorContext(entry.summary)) {
            count = entry.compaction_count;
        },
        .assistant, .interrupted => {},
    };
    return count;
}

pub const Agent = struct {
    history: std.ArrayList(types.HistoryTurn) = .empty,
    turn_usage: types.Usage = .{},
    fresh: bool = true,
    request_token_calibration: ?RequestTokenCalibrationState = null,
    request_fixed_tokens: ?usize = null,
    request_byte_limit: ?RequestByteLimitState = null,
    requested_compaction: ?RequestedCompaction = null,
    toolbox_menu: ToolboxMenu = .{},

    pub fn deinit(self: *Agent, alloc: Allocator) void {
        self.clearHistory(alloc);
        self.history.deinit(alloc);
        self.* = undefined;
    }

    pub fn startTurn(self: *Agent) void {
        self.fresh = false;
        self.turn_usage = .{};
    }

    pub fn checkpoint(self: *const Agent, alloc: Allocator, meta: checkpoint_codec.Meta) checkpoint_codec.Error![]u8 {
        return checkpoint_codec.encode(alloc, self.history.items, self.turn_usage, meta);
    }

    pub fn checkpointNamingImages(
        self: *const Agent,
        alloc: Allocator,
        meta: checkpoint_codec.Meta,
        stored: *const session_codec.StoredImages,
    ) checkpoint_codec.Error![]u8 {
        return checkpoint_codec.encodeNamingImages(alloc, self.history.items, self.turn_usage, meta, stored);
    }

    pub fn restoreCheckpoint(
        self: *Agent,
        alloc: Allocator,
        bytes: []const u8,
    ) (checkpoint_codec.Error || error{AgentNotFresh})!checkpoint_codec.Meta {
        if (!self.fresh or self.history.items.len != 0) {
            return error.AgentNotFresh;
        }
        var decoded = try checkpoint_codec.decode(alloc, bytes);
        defer decoded.deinit(alloc);
        var previous = self.history;
        self.history = .fromOwnedSlice(decoded.history);
        decoded.history = &.{};
        for (previous.items) |turn| types.freeHistoryTurn(alloc, turn);
        previous.deinit(alloc);
        self.turn_usage = decoded.usage;
        self.fresh = false;
        const meta = decoded.meta;
        decoded.meta = .{};
        return meta;
    }

    pub fn observeUsage(self: *Agent, usage: types.Usage) void {
        self.turn_usage.add(usage);
    }

    pub fn appendHistoryEntry(
        self: *Agent,
        alloc: Allocator,
        turn: types.HistoryTurn,
    ) Allocator.Error!void {
        const copy = try types.dupeHistoryTurn(alloc, turn);
        errdefer types.freeHistoryTurn(alloc, copy);
        try self.history.append(alloc, copy);
        self.fresh = false;
    }

    pub fn requestCompaction(self: *Agent, model: []const u8) void {
        var requested: RequestedCompaction = .{};
        if (model.len <= max_request_calibration_model_bytes) {
            @memcpy(requested.model[0..model.len], model);
            requested.model_len = model.len;
        }
        self.requested_compaction = requested;
    }

    pub fn compactionRequestedFor(self: *const Agent, model: []const u8) bool {
        const requested = self.requested_compaction orelse return false;
        return requested.model_len > 0 and std.mem.eql(u8, requested.modelSlice(), model);
    }

    pub fn cancelRequestedCompaction(self: *Agent) bool {
        if (self.requested_compaction == null) return false;
        debug_trace.logf("agent", "dropping the requested compaction: the person cancelled it", .{});
        self.requested_compaction = null;
        return true;
    }

    pub fn clearHistory(self: *Agent, alloc: Allocator) void {
        self.dropHistory(alloc);
        self.toolbox_menu.clear(alloc);
        if (self.requested_compaction != null) debug_trace.logf("agent", "dropping the requested compaction: the conversation was cleared", .{});
        self.requested_compaction = null;
        self.request_fixed_tokens = null;
    }

    pub fn dropHistory(self: *Agent, alloc: Allocator) void {
        for (self.history.items) |turn| types.freeHistoryTurn(alloc, turn);
        self.history.clearRetainingCapacity();
        self.request_token_calibration = null;
        self.request_byte_limit = null;
        self.toolbox_menu.noted_hash = self.toolbox_menu.entries_hash;
    }

    pub fn restoreToolboxMenu(
        self: *Agent,
        alloc: Allocator,
        arena: Allocator,
        history: []const types.HistoryTurn,
        attempt: ?types.ExecutionMemory,
    ) Allocator.Error!void {
        if (self.toolbox_menu.bytes != null) return;
        var compactions: usize = 0;
        for (history) |turn| switch (turn) {
            .compacted_summary => |entry| {
                if (!compactor.replacesPriorContext(entry.summary)) continue;
                self.toolbox_menu.clear(alloc);
                compactions = entry.compaction_count;
                const kept = (try compactor.toolboxMenu(arena, entry.summary)) orelse {
                    debug_trace.logf("toolbox", "checkpoint without a saved menu compaction={d}: the next request renders one unless a later turn saved one", .{entry.compaction_count});
                    continue;
                };
                try self.toolbox_menu.keepSaved(alloc, kept.text, kept.entries_hash);
            },
            .assistant => |entry| try self.toolbox_menu.restoreTurn(alloc, entry.execution, compactions),
            .interrupted => |entry| try self.toolbox_menu.restoreTurn(alloc, entry.execution, compactions),
        };
        if (attempt) |execution| try self.toolbox_menu.restoreTurn(alloc, execution, compactions);
        if (self.toolbox_menu.bytes) |buf| debug_trace.logf("toolbox", "menu restored bytes={d} noted_changed={}", .{ buf.len, self.toolbox_menu.noted_hash != self.toolbox_menu.entries_hash });
    }

    pub fn compactionToolboxMenu(self: *Agent, alloc: Allocator, arena: Allocator, history: []const types.HistoryTurn) Allocator.Error!?compactor.ToolboxMenu {
        if (comptime !toolbox.built) return null;
        try self.restoreToolboxMenu(alloc, arena, history, null);
        const text = self.toolbox_menu.get() orelse return null;
        return .{ .text = text, .entries_hash = self.toolbox_menu.entries_hash };
    }

    pub fn requestByteLimit(self: *const Agent, model: []const u8) ?usize {
        const state = self.request_byte_limit orelse return null;
        if (!std.mem.eql(u8, state.modelSlice(), model)) return null;
        return state.bytes;
    }

    pub fn lowerRequestByteLimit(self: *Agent, model: []const u8, bytes: usize) void {
        if (model.len == 0 or model.len > max_request_calibration_model_bytes) {
            debug_trace.logf("agent", "request size limit not learned: unmatchable model id len={d}", .{model.len});
            return;
        }
        const limit = if (self.requestByteLimit(model)) |current| @min(current, bytes) else bytes;
        var state = RequestByteLimitState{ .model_len = model.len, .bytes = limit };
        @memcpy(state.model[0..model.len], model);
        self.request_byte_limit = state;
    }

    pub fn storeRequestTokenCalibration(
        self: *Agent,
        model: []const u8,
        cost: runtime_prompt_context.RequestTokenCalibration,
    ) void {
        if (model.len == 0 or model.len > max_request_calibration_model_bytes) {
            if (self.request_token_calibration != null)
                debug_trace.logf("agent", "dropping request token calibration: unmatchable model id len={d}", .{model.len});
            self.request_token_calibration = null;
            return;
        }
        var state = RequestTokenCalibrationState{ .model_len = model.len, .cost = cost };
        @memcpy(state.model[0..model.len], model);
        self.request_token_calibration = state;
    }

    pub fn restoreRequestTokenCalibration(
        self: *Agent,
        history: []const types.HistoryTurn,
        model: []const u8,
    ) void {
        if (self.request_token_calibration != null) return;
        var compactions: usize = 0;
        var kept_left: usize = 0;
        for (history) |turn| switch (turn) {
            .compacted_summary => |entry| if (compactor.replacesPriorContext(entry.summary)) {
                self.request_token_calibration = null;
                compactions = entry.compaction_count;
                kept_left = entry.kept_turns;
            },
            .assistant => |entry| self.restoreCalibrationFromCalls(entry.execution.model_calls, model, nextCallPlace(compactions, &kept_left)),
            .interrupted => |entry| self.restoreCalibrationFromCalls(entry.execution.model_calls, model, nextCallPlace(compactions, &kept_left)),
        };
    }

    const CallPlace = struct {
        compactions: usize,
        kept: bool,
    };

    fn nextCallPlace(compactions: usize, kept_left: *usize) CallPlace {
        const kept = kept_left.* > 0;
        if (kept) kept_left.* -= 1;
        return .{ .compactions = compactions, .kept = kept };
    }

    fn measuredAfterNewestCompaction(estimate: types.RequestEstimate, place: CallPlace) bool {
        if (estimate.compaction_count) |count| return count == place.compactions;
        return !place.kept;
    }

    fn restoreCalibrationFromCalls(self: *Agent, calls: []const types.ModelCallRecord, model: []const u8, place: CallPlace) void {
        for (calls) |call| {
            if (call.purpose == .compaction) {
                if (call.outcome == .completed) self.request_token_calibration = null;
                continue;
            }
            if (!liveStoresCalibration(call, model)) continue;
            const exact_input_tokens = call.input_tokens orelse continue;
            const estimate = call.request_estimate orelse continue;
            if (!measuredAfterNewestCompaction(estimate, place)) continue;
            const request = runtime_prompt_context.costOfEstimate(estimate) orelse continue;
            self.storeRequestTokenCalibration(model, .{
                .request = request,
                .exact_input_tokens = std.math.cast(usize, exact_input_tokens) orelse continue,
            });
        }
    }

    fn liveStoresCalibration(call: types.ModelCallRecord, model: []const u8) bool {
        if (call.purpose != .turn or call.outcome != .completed) return false;
        if (!std.mem.eql(u8, call.model, model)) return false;
        if (call.input_tokens == null or call.request_estimate == null) return false;
        const reason = std.meta.stringToEnum(types.ProviderFinishReason, call.finish orelse return false) orelse return false;
        return switch (reason) {
            .stop, .tool_calls, .other, .length => true,
            .content_filter, .provider_error => false,
        };
    }

    pub fn snapshotHistory(
        self: *const Agent,
        alloc: Allocator,
    ) Allocator.Error![]types.HistoryTurn {
        const copy = try alloc.alloc(types.HistoryTurn, self.history.items.len);
        var copied: usize = 0;
        errdefer {
            for (copy[0..copied]) |turn| types.freeHistoryTurn(alloc, turn);
            alloc.free(copy);
        }
        for (self.history.items, 0..) |turn, index| {
            copy[index] = try types.dupeHistoryTurn(alloc, turn);
            copied += 1;
        }
        return copy;
    }

    pub fn restoreHistory(
        self: *Agent,
        alloc: Allocator,
        history: []const types.HistoryTurn,
    ) Allocator.Error!void {
        var replacement: std.ArrayList(types.HistoryTurn) = .empty;
        errdefer {
            for (replacement.items) |turn| types.freeHistoryTurn(alloc, turn);
            replacement.deinit(alloc);
        }
        try replacement.ensureTotalCapacity(alloc, history.len);
        for (history) |turn| {
            replacement.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
        }

        var previous = self.history;
        self.history = replacement;
        for (previous.items) |turn| types.freeHistoryTurn(alloc, turn);
        previous.deinit(alloc);
        self.request_token_calibration = null;
        self.request_byte_limit = null;
        self.request_fixed_tokens = null;
        if (self.requested_compaction != null) debug_trace.logf("agent", "dropping the requested compaction: the history was replaced turns={d}", .{history.len});
        self.requested_compaction = null;
        self.toolbox_menu.clear(alloc);
        self.fresh = false;
    }
};

pub const RequestedCompaction = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    model_len: usize = 0,

    pub fn modelSlice(self: *const RequestedCompaction) []const u8 {
        return self.model[0..self.model_len];
    }
};

pub const RequestByteLimitState = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    model_len: usize = 0,
    bytes: usize = 0,

    pub fn modelSlice(self: *const RequestByteLimitState) []const u8 {
        return self.model[0..self.model_len];
    }
};

const max_request_calibration_model_bytes: usize = durable_model.max_bytes;

pub const RequestTokenCalibrationState = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    model_len: usize = 0,
    cost: runtime_prompt_context.RequestTokenCalibration = .{
        .request = .{ .serialized_bytes = 0, .text_tokens = 0, .estimated_input_tokens = 0 },
        .exact_input_tokens = 0,
    },

    pub fn modelSlice(self: *const RequestTokenCalibrationState) []const u8 {
        return self.model[0..self.model_len];
    }
};
