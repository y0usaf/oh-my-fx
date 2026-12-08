const std = @import("std");
const types = @import("../../shared/types.zig");
const compactor = @import("../../compactor/compactor.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const session = @import("../../session/session.zig");

const Allocator = std.mem.Allocator;

pub fn sessionAnchor(arena: Allocator, history: []const types.HistoryTurn) Allocator.Error!?types.ReasoningEffort {
    var anchor: ?types.ReasoningEffort = null;
    for (history, 0..) |turn, index| {
        if (session.isSupersededResume(history, index)) continue;
        const saved = switch (turn) {
            .compacted_summary => |entry| {
                anchor = try blockAnchor(arena, entry.summary);
                continue;
            },
            .assistant => |entry| entry.execution.turn_effort,
            .interrupted => |entry| entry.execution.turn_effort,
        };
        if (anchor == null) anchor = saved;
    }
    return anchor;
}

pub const Decision = struct {
    anchor: types.ReasoningEffort,
    update: ?types.ReasoningEffort,
};

pub fn decide(arena: Allocator, history: []const types.HistoryTurn, listed: []const types.ReasoningEffort, asked: types.ReasoningEffort) Allocator.Error!Decision {
    const anchor = (try sessionAnchor(arena, history)) orelse asked;
    const runs_at = lastUpdate(history, listed) orelse model_capabilities.requestEffort(listed, anchor);
    return .{ .anchor = anchor, .update = model_capabilities.effortUpdate(listed, runs_at, asked) };
}

fn lastUpdate(history: []const types.HistoryTurn, listed: []const types.ReasoningEffort) ?types.ReasoningEffort {
    var update: ?types.ReasoningEffort = null;
    for (history, 0..) |turn, index| {
        if (session.isSupersededResume(history, index)) continue;
        const saved = switch (turn) {
            .compacted_summary => {
                update = null;
                continue;
            },
            .assistant => |entry| entry.execution.effort_update,
            .interrupted => |entry| entry.execution.effort_update,
        };
        if (saved) |value| if (model_capabilities.listsEffort(listed, value)) {
            update = value;
        };
    }
    return update;
}

pub const SavedState = struct {
    anchor: ?types.ReasoningEffort,
    updates: usize,
};

pub fn savedState(arena: Allocator, history: []const types.HistoryTurn) Allocator.Error!?SavedState {
    const anchor = try sessionAnchor(arena, history);
    const named = if (anchor != null and !anchor.?.isDefault()) anchor else null;
    var updates: usize = 0;
    for (history, 0..) |turn, index| {
        if (session.isSupersededResume(history, index)) continue;
        const saved = switch (turn) {
            .compacted_summary => {
                updates = 0;
                continue;
            },
            .assistant => |entry| entry.execution.effort_update,
            .interrupted => |entry| entry.execution.effort_update,
        };
        if (saved != null) updates += 1;
    }
    if (named == null and updates == 0) return null;
    return .{ .anchor = named, .updates = updates };
}

fn blockAnchor(arena: Allocator, summary: []const u8) Allocator.Error!?types.ReasoningEffort {
    const block = (try compactor.providerBlock(arena, summary)) orelse return null;
    const label = block.reasoning_anchor orelse return null;
    return types.ReasoningEffort.parse(label);
}
