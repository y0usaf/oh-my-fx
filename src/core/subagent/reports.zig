const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const child_state = @import("child_state.zig");
const session_adapter = @import("../session/session_adapter.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const json_decode = @import("../shared/json_decode.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");

const Allocator = std.mem.Allocator;

pub const Rule = enum {
    final,
    every_turn,
    never,
};

pub const StartedBy = enum {
    user,
    parent,
    child,
};

pub fn reportable(rule: Rule, started_by: StartedBy, outcome: child_state.Outcome, stopped_by_parent: bool) bool {
    if (stopped_by_parent) return false;
    return switch (outcome) {
        .failed, .interrupted, .lost => true,
        .completed, .cancelled => switch (started_by) {
            .parent, .child => rule != .never,
            .user => rule == .every_turn,
        },
    };
}

pub const Pending = struct {
    child_id: []const u8,
    work_id: []const u8,
    outcome: child_state.Outcome,
    end: child_state.EndFacts = .{},
    failure: ?types.ModelFailureDiagnostic = null,
};

pub const PendingFold = struct {
    started: std.ArrayList(Key) = .empty,
    pending: std.ArrayList(Pending) = .empty,

    const Key = struct { child_id: []const u8, work_id: []const u8, started_by: StartedBy };

    pub fn deinit(self: *PendingFold, alloc: Allocator) void {
        self.started.deinit(alloc);
        self.pending.deinit(alloc);
    }

    pub fn step(self: *PendingFold, alloc: Allocator, line: session_adapter.ReportLine) error{OutOfMemory}!void {
        switch (line) {
            .spawned => |spawned| {
                self.dropReplaced(spawned.child, spawned.data);
                if (child_state.spawnNamesRule(spawned.data)) {
                    try self.started.append(alloc, .{
                        .child_id = spawned.child,
                        .work_id = spawned.work_id,
                        .started_by = child_state.spawnStartedBy(spawned.data),
                    });
                }
            },
            .finished => |finished| {
                const started = self.takeStarted(finished.child, finished.work_id);
                const owed = child_state.finishOwed(finished.data, finished.outcome, started);
                if (owed.owed and self.findPending(finished.child, finished.work_id) == null) try self.pending.append(alloc, .{
                    .child_id = finished.child,
                    .work_id = finished.work_id,
                    .outcome = child_state.fxOutcome(finished.outcome),
                    .end = owed.end,
                    .failure = child_state.finishFailure(finished.data),
                });
            },
            .taken => |taken| if (self.findPending(taken.child, taken.work_id)) |index| {
                _ = self.pending.orderedRemove(index);
            },
        }
    }

    fn dropReplaced(self: *PendingFold, child_id: []const u8, data: ?[]const u8) void {
        var index: usize = 0;
        while (index < self.pending.items.len) {
            const item = self.pending.items[index];
            if (std.mem.eql(u8, item.child_id, child_id) and child_state.spawnReplaces(data, item.work_id)) {
                debug_trace.logf("subagent", "report dropped child={s} work_id={s} reason=replaced_by_continuation", .{ child_id, item.work_id });
                _ = self.pending.orderedRemove(index);
            } else {
                index += 1;
            }
        }
    }

    fn takeStarted(self: *PendingFold, child_id: []const u8, work_id: []const u8) ?StartedBy {
        for (self.started.items, 0..) |key, index| {
            if (std.mem.eql(u8, key.child_id, child_id) and std.mem.eql(u8, key.work_id, work_id)) {
                return self.started.swapRemove(index).started_by;
            }
        }
        return null;
    }

    fn findPending(self: *const PendingFold, child_id: []const u8, work_id: []const u8) ?usize {
        for (self.pending.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.child_id, child_id) and std.mem.eql(u8, item.work_id, work_id)) return index;
        }
        return null;
    }
};

pub fn pendingReports(alloc: Allocator, lines: []const session_adapter.ReportLine) error{OutOfMemory}![]Pending {
    var fold: PendingFold = .{};
    defer fold.started.deinit(alloc);
    errdefer fold.pending.deinit(alloc);
    for (lines) |line| try fold.step(alloc, line);
    return fold.pending.toOwnedSlice(alloc);
}

pub const Report = struct {
    agent: []const u8,
    child_id: []const u8,
    work_id: []const u8,
    call_id: []const u8 = "",
    outcome: child_state.Outcome,
    output: []const u8,
    dropped: usize = 0,
    end: child_state.EndFacts = .{},
    idle: bool = false,
};

const header = agent_frame.report_header;
const message_header = agent_frame.message_header;

pub const Message = struct {
    to: enum { owner, owners_parent },
    agent: []const u8,
    child_id: []const u8,
    text: []const u8,
    user_typed: []const []const u8 = &.{},
};

pub fn messageText(alloc: Allocator, agent: []const u8, child_id: []const u8, text: []const u8, max_output_bytes: usize, started_by: ?StartedBy, user_typed: []const []const u8) error{OutOfMemory}![]u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const body = try tool_result_limits.prepareModelOutput(scratch.allocator(), "subagent", text, max_output_bytes);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll(message_header) catch return error.OutOfMemory;
    std.json.Stringify.value(.{
        .agent = agent,
        .child_id = child_id,
        .message = body,
        .started_by = if (started_by == .user) @as(?[]const u8, "user") else null,
        .user_typed = if (user_typed.len > 0) @as(?[]const []const u8, user_typed) else null,
    }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn message(alloc: Allocator, report: Report, max_output_bytes: usize) error{OutOfMemory}![]u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const output = try tool_result_limits.prepareModelOutput(scratch.allocator(), "subagent", report.output, max_output_bytes);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll(header) catch return error.OutOfMemory;
    std.json.Stringify.value(.{
        .agent = report.agent,
        .child_id = report.child_id,
        .work_id = report.work_id,
        .outcome = @tagName(report.outcome),
        .output = output,
        .dropped = if (report.dropped > 0) @as(?usize, report.dropped) else null,
        .started_by = if (report.end.started_by == .user) @as(?[]const u8, "user") else null,
        .cause = if (report.end.cause) |cause| @as(?[]const u8, @tagName(cause)) else null,
        .next = if (report.idle) @as(?[]const u8, try idleNote(scratch.allocator(), report.agent)) else null,
    }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn idleNote(alloc: Allocator, agent: []const u8) error{OutOfMemory}![]const u8 {
    return fmt_rt.allocPrint(alloc, "{s} is idle now and keeps this conversation. Keep it if related work may follow, close it if its work is done, or ask the user if you cannot tell.", .{agent});
}

pub fn traceTaken(alloc: Allocator, ctx: debug_trace.TraceContext, text: []const u8) void {
    if (!debug_trace.isScopeEnabled("mailbox")) return;
    const parsed = (agent_frame.reportSender(alloc, text) catch return) orelse return;
    defer parsed.deinit();
    debug_trace.eventf("mailbox", "deliver", ctx, "from={s} kind=report work={s}", .{ parsed.value.child_id, parsed.value.work_id });
}

pub const Row = struct {
    outcome: types.ToolOutcomeKind,
    status: []u8,
    text: []u8,

    pub const call: types.ToolCall = .{ .id = "", .name = "subagent", .arguments_json = "{}" };

    pub fn result(self: Row, created_at_ms: i64) types.PersistedToolResult {
        return .{
            .tool_call_id = @constCast(""),
            .tool_name = @constCast("subagent"),
            .status = if (self.outcome == .completed) .success else .failure,
            .output = self.text,
            .output_bytes = self.text.len,
            .stored_output_bytes = self.text.len,
            .created_at_ms = created_at_ms,
        };
    }

    pub fn deinit(self: Row, alloc: Allocator) void {
        alloc.free(self.status);
        alloc.free(self.text);
    }
};

pub fn row(alloc: Allocator, user: types.UserTurn) error{OutOfMemory}!?Row {
    if (user.author != .child) return null;
    const is_report = std.mem.startsWith(u8, user.text, header);
    const is_monitor = std.mem.startsWith(u8, user.text, agent_frame.monitor_header);
    if (!is_report and !is_monitor and !std.mem.startsWith(u8, user.text, message_header)) return null;
    const header_len: usize = if (is_report) header.len else if (is_monitor) agent_frame.monitor_header.len else message_header.len;
    const json_line = std.mem.trimEnd(u8, user.text[header_len..], "\n");
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const Fields = struct { agent: []const u8 = "", outcome: []const u8 = "", output: []const u8 = "", message: []const u8 = "" };
    const fields = json_decode.text_only.parseFromSliceLeaky(Fields, scratch, json_line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const agent = (try text_utils.encodeTerminalSafe(scratch, if (fields.agent.len > 0) fields.agent else "a subagent", 64)).bytes;
    const outcome = if (is_report) std.meta.stringToEnum(child_state.Outcome, fields.outcome) else null;
    const lead = if (!is_report)
        try scratch.print("from {s}", .{agent})
    else if (outcome) |ended|
        try scratch.print("{s} {s}", .{ agent, @tagName(ended) })
    else
        try scratch.print("report from {s}", .{agent});
    const body = if (is_report) fields.output else fields.message;
    const preview = try tool_presentation.subagentPreview(scratch, body);
    const status = if (preview.len == 0) try alloc.dupe(u8, lead) else try alloc.print("{s} · {s}", .{ lead, preview });
    errdefer alloc.free(status);
    const failed = if (outcome) |ended| switch (ended) {
        .completed, .cancelled => false,
        .failed, .interrupted, .lost => true,
    } else false;
    return .{ .outcome = if (failed) .failed else .completed, .status = status, .text = try alloc.dupe(u8, body) };
}
