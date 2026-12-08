const std = @import("std");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const runtime_profile = @import("../core/hosts/runtime_profile.zig");
const jsonrpc = @import("jsonrpc.zig");

const Allocator = std.mem.Allocator;
const RequestId = jsonrpc.RequestId;

pub const max_message_bytes: usize = 64 * 1024;
pub const max_messages: usize = 64;
pub const max_queued_bytes: usize = 1024 * 1024;

const max_input_id_bytes: usize = 128;

pub const EnqueueError = Allocator.Error || error{
    EmptySteeringMessage,
    SteeringMessageTooLarge,
    SteeringQueueFull,
    SteeringNotActive,
};

const InputError = EnqueueError || error{InvalidInputId};

const Entry = struct {
    text: []u8,
    request_id: ?RequestId = null,
    input_id: ?[]u8 = null,
    v2_input_id: ?u64 = null,
};

pub const Drained = struct {
    texts: [][]u8,
    request_ids: []?RequestId,
    input_ids: []?[]u8 = &.{},
    v2_input_ids: []?u64 = &.{},
};

pub const QueuedRequest = struct {
    v2_input_id: ?u64 = null,
};

pub fn validInputId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_input_id_bytes) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') return false;
    }
    return true;
}

pub const Finished = struct {
    absorbed: []RequestId,
    dropped: []RequestId,

    pub fn deinit(self: Finished, alloc: Allocator) void {
        freeRequestIds(alloc, self.absorbed);
        freeRequestIds(alloc, self.dropped);
    }
};

pub const Phase = enum { reply, tools };

pub const Runtime = struct {
    mutex: std.Io.Mutex = .init,
    messages: std.ArrayList(Entry) = .empty,
    absorbed: std.ArrayList(RequestId) = .empty,
    queued_bytes: usize = 0,
    accepting: bool = false,
    step: ?u64 = null,
    phase: Phase = .reply,
    tool_calls: std.ArrayList([]u8) = .empty,
    interrupt_pending: bool = false,
    user_cancelled: bool = false,
    handoff_pending: bool = false,

    pub fn open(self: *Runtime, alloc: Allocator) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.clearLocked(alloc, "new_turn");
        self.accepting = true;
        self.step = null;
        self.phase = .reply;
        self.clearToolCallsLocked(alloc);
        self.interrupt_pending = false;
        self.user_cancelled = false;
        self.handoff_pending = false;
    }

    pub fn notePhase(self: *Runtime, step: u64, phase: Phase, cancel_flag: *std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.step != step) {
            self.step = step;
            self.phase = phase;
        } else if (phase == .tools) {
            self.phase = .tools;
        }
        return self.claimInterruptLocked(cancel_flag);
    }

    pub fn noteToolStarted(self: *Runtime, alloc: Allocator, call_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.tool_calls.items) |id| if (std.mem.eql(u8, id, call_id)) return;
        const owned = alloc.dupe(u8, call_id) catch return self.untrackedToolLocked();
        self.tool_calls.append(alloc, owned) catch {
            alloc.free(owned);
            return self.untrackedToolLocked();
        };
    }

    pub fn noteToolsPhase(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.step != null) self.phase = .tools;
    }

    fn untrackedToolLocked(self: *Runtime) void {
        debug_trace.logf("acp", "libfx steering could not track a tool call; the step waits for its boundary", .{});
        self.phase = .tools;
    }

    pub fn noteToolEnded(self: *Runtime, alloc: Allocator, call_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.tool_calls.items, 0..) |id, index| {
            if (!std.mem.eql(u8, id, call_id)) continue;
            alloc.free(self.tool_calls.swapRemove(index));
            return;
        }
    }

    fn clearToolCallsLocked(self: *Runtime, alloc: Allocator) void {
        for (self.tool_calls.items) |id| alloc.free(id);
        self.tool_calls.clearRetainingCapacity();
    }

    pub fn claimInterrupt(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.claimInterruptLocked(cancel_flag);
    }

    pub fn claimHostInterrupt(self: *Runtime, queued: usize, cancel_flag: *std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.claimInterruptForLocked(queued > 0, cancel_flag);
    }

    pub fn noteBoundary(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.step = null;
    }

    fn claimInterruptLocked(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) bool {
        return self.claimInterruptForLocked(self.messages.items.len > 0 or self.handoff_pending, cancel_flag);
    }

    pub fn requestHandoff(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.accepting or self.user_cancelled) return false;
        self.handoff_pending = true;
        return self.claimInterruptLocked(cancel_flag);
    }

    pub fn handoffPending(self: *Runtime) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.handoff_pending and !self.user_cancelled;
    }

    fn claimInterruptForLocked(self: *Runtime, steering_queued: bool, cancel_flag: *std.atomic.Value(bool)) bool {
        if (!self.accepting or self.user_cancelled or self.interrupt_pending) return false;
        if (self.step == null or self.phase != .reply or self.tool_calls.items.len > 0) return false;
        if (!steering_queued) return false;
        self.interrupt_pending = true;
        cancel_flag.store(true, .seq_cst);
        return true;
    }

    pub const Interrupt = enum {
        steering,
        handoff,
    };

    pub fn takeInterrupt(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) ?Interrupt {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.interrupt_pending) return null;
        self.interrupt_pending = false;
        if (self.user_cancelled) return null;
        if (self.handoff_pending) return .handoff;
        cancel_flag.store(false, .seq_cst);
        return .steering;
    }

    pub fn releaseInterrupt(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.interrupt_pending or self.user_cancelled) return;
        self.interrupt_pending = false;
        cancel_flag.store(false, .seq_cst);
    }

    pub fn cancelForUser(self: *Runtime, cancel_flag: *std.atomic.Value(bool)) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = false;
        self.user_cancelled = true;
        self.interrupt_pending = false;
        cancel_flag.store(true, .seq_cst);
    }

    pub fn takeUnplacedInputs(self: *Runtime, backing: Allocator, result_alloc: Allocator) Allocator.Error![][]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = false;
        var count: usize = 0;
        for (self.messages.items) |entry| {
            if (entry.input_id != null) count += 1;
        }
        if (count == 0) return &.{};
        const ids = try result_alloc.alloc([]u8, count);
        errdefer result_alloc.free(ids);
        var copied: usize = 0;
        errdefer for (ids[0..copied]) |id| result_alloc.free(id);
        for (self.messages.items) |entry| {
            const id = entry.input_id orelse continue;
            ids[copied] = try result_alloc.dupe(u8, id);
            copied += 1;
        }
        var index: usize = 0;
        while (index < self.messages.items.len) {
            if (self.messages.items[index].input_id == null) {
                index += 1;
                continue;
            }
            const removed = self.messages.orderedRemove(index);
            self.queued_bytes -= removed.text.len;
            freeEntry(backing, removed);
        }
        return ids;
    }

    pub fn enqueue(self: *Runtime, alloc: Allocator, text: []const u8) EnqueueError!void {
        return self.enqueueRequest(alloc, text, null);
    }

    pub fn enqueueInput(self: *Runtime, alloc: Allocator, text: []const u8, input_id: []const u8) InputError!void {
        if (!validInputId(input_id)) return error.InvalidInputId;
        return self.enqueueEntry(alloc, text, null, input_id, null);
    }

    pub fn hasInput(self: *Runtime, input_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.messages.items) |entry| {
            const id = entry.input_id orelse continue;
            if (std.mem.eql(u8, id, input_id)) return true;
        }
        return false;
    }

    pub fn withdraw(self: *Runtime, alloc: Allocator, input_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.messages.items, 0..) |entry, index| {
            const id = entry.input_id orelse continue;
            if (!std.mem.eql(u8, id, input_id)) continue;
            const removed = self.messages.orderedRemove(index);
            self.queued_bytes -= removed.text.len;
            freeEntry(alloc, removed);
            return true;
        }
        return false;
    }

    pub fn findQueuedRequest(self: *Runtime, request_id: RequestId) ?QueuedRequest {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.messages.items) |entry| {
            const id = entry.request_id orelse continue;
            if (requestIdsEqual(id, request_id)) return .{ .v2_input_id = entry.v2_input_id };
        }
        return null;
    }

    pub fn withdrawRequest(self: *Runtime, alloc: Allocator, request_id: RequestId) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.messages.items, 0..) |entry, index| {
            const id = entry.request_id orelse continue;
            if (!requestIdsEqual(id, request_id)) continue;
            const removed = self.messages.orderedRemove(index);
            self.queued_bytes -= removed.text.len;
            freeEntry(alloc, removed);
            return true;
        }
        return false;
    }

    pub fn collectV2InputIdsChunk(self: *Runtime, start_index: *usize, out: []u64) []const u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var count: usize = 0;
        while (start_index.* < self.messages.items.len and count < out.len) {
            const entry = self.messages.items[start_index.*];
            start_index.* += 1;
            if (entry.v2_input_id) |id| {
                out[count] = id;
                count += 1;
            }
        }
        return out[0..count];
    }

    pub fn validateEnqueue(self: *Runtime, text_len: usize) EnqueueError!void {
        if (text_len == 0) return error.EmptySteeringMessage;
        if (text_len > max_message_bytes) return error.SteeringMessageTooLarge;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.accepting) return error.SteeringNotActive;
        if (self.messages.items.len >= max_messages or
            self.queued_bytes > max_queued_bytes - text_len)
        {
            return error.SteeringQueueFull;
        }
    }

    pub fn enqueueRequest(
        self: *Runtime,
        alloc: Allocator,
        text: []const u8,
        request_id: ?RequestId,
    ) EnqueueError!void {
        return self.enqueueRequestWithV2Id(alloc, text, request_id, null);
    }

    pub fn enqueueRequestWithV2Id(
        self: *Runtime,
        alloc: Allocator,
        text: []const u8,
        request_id: ?RequestId,
        v2_input_id: ?u64,
    ) EnqueueError!void {
        return self.enqueueEntry(alloc, text, request_id, null, v2_input_id) catch |err| switch (err) {
            error.InvalidInputId => unreachable,
            else => |other| other,
        };
    }

    fn enqueueEntry(
        self: *Runtime,
        alloc: Allocator,
        text: []const u8,
        request_id: ?RequestId,
        input_id: ?[]const u8,
        v2_input_id: ?u64,
    ) InputError!void {
        if (text.len == 0) return error.EmptySteeringMessage;
        if (text.len > max_message_bytes) return error.SteeringMessageTooLarge;

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.accepting) return error.SteeringNotActive;
        if (self.messages.items.len >= max_messages or
            self.queued_bytes > max_queued_bytes - text.len)
        {
            return error.SteeringQueueFull;
        }
        if (input_id) |id| {
            for (self.messages.items) |entry| {
                if (entry.input_id) |queued| if (std.mem.eql(u8, queued, id)) return error.InvalidInputId;
            }
        }
        try self.messages.ensureUnusedCapacity(alloc, 1);
        try self.absorbed.ensureTotalCapacity(alloc, self.absorbed.items.len + self.messages.items.len + 1);
        const owned = try alloc.dupe(u8, text);
        errdefer alloc.free(owned);
        const owned_input = if (input_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (owned_input) |id| alloc.free(id);
        const owned_id = if (request_id) |id| try dupeRequestId(alloc, id) else null;
        self.messages.appendAssumeCapacity(.{
            .text = owned,
            .request_id = owned_id,
            .input_id = owned_input,
            .v2_input_id = v2_input_id,
        });
        self.queued_bytes += owned.len;
    }

    pub fn takeAll(
        self: *Runtime,
        backing: Allocator,
        result_alloc: Allocator,
        close_if_empty: bool,
    ) Allocator.Error!Drained {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.user_cancelled) return .{ .texts = &.{}, .request_ids = &.{} };
        self.step = null;
        if (self.messages.items.len == 0) {
            if (close_if_empty) self.accepting = false;
            return .{ .texts = &.{}, .request_ids = &.{} };
        }

        const count = self.messages.items.len;
        const texts = try result_alloc.alloc([]u8, count);
        errdefer result_alloc.free(texts);
        const request_ids = try result_alloc.alloc(?RequestId, count);
        errdefer result_alloc.free(request_ids);
        const input_ids = try result_alloc.alloc(?[]u8, count);
        errdefer result_alloc.free(input_ids);
        const v2_input_ids: []?u64 = if (comptime runtime_profile.host.durable_sessions)
            try result_alloc.alloc(?u64, count)
        else
            &.{};
        errdefer if (comptime runtime_profile.host.durable_sessions) result_alloc.free(v2_input_ids);
        var copied: usize = 0;
        errdefer for (0..copied) |index| {
            result_alloc.free(texts[index]);
            if (request_ids[index]) |id| freeRequestId(result_alloc, id);
            if (input_ids[index]) |id| result_alloc.free(id);
        };
        for (self.messages.items, 0..) |entry, index| {
            texts[index] = try result_alloc.dupe(u8, entry.text);
            errdefer result_alloc.free(texts[index]);
            input_ids[index] = if (entry.input_id) |id| try result_alloc.dupe(u8, id) else null;
            errdefer if (input_ids[index]) |id| result_alloc.free(id);
            request_ids[index] = if (entry.request_id) |id| try dupeRequestId(result_alloc, id) else null;
            if (comptime runtime_profile.host.durable_sessions) {
                v2_input_ids[index] = entry.v2_input_id;
            }
            copied += 1;
        }
        for (self.messages.items) |entry| {
            backing.free(entry.text);
            if (entry.input_id) |id| backing.free(id);
            if (entry.request_id) |id| self.absorbed.appendAssumeCapacity(id);
        }
        self.messages.clearRetainingCapacity();
        self.queued_bytes = 0;
        return .{ .texts = texts, .request_ids = request_ids, .input_ids = input_ids, .v2_input_ids = v2_input_ids };
    }

    pub fn finishTurn(
        self: *Runtime,
        backing: Allocator,
        result_alloc: Allocator,
        reason: []const u8,
    ) Allocator.Error!Finished {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = false;

        var dropped_count: usize = 0;
        for (self.messages.items) |entry| {
            if (entry.request_id != null) dropped_count += 1;
        }
        const absorbed = try result_alloc.alloc(RequestId, self.absorbed.items.len);
        errdefer result_alloc.free(absorbed);
        const dropped = try result_alloc.alloc(RequestId, dropped_count);
        errdefer result_alloc.free(dropped);
        var copied_absorbed: usize = 0;
        errdefer freeRequestIdItems(result_alloc, absorbed[0..copied_absorbed]);
        for (self.absorbed.items, 0..) |id, index| {
            absorbed[index] = try dupeRequestId(result_alloc, id);
            copied_absorbed += 1;
        }
        var copied_dropped: usize = 0;
        errdefer freeRequestIdItems(result_alloc, dropped[0..copied_dropped]);
        for (self.messages.items) |entry| {
            const id = entry.request_id orelse continue;
            dropped[copied_dropped] = try dupeRequestId(result_alloc, id);
            copied_dropped += 1;
        }
        self.clearLocked(backing, reason);
        return .{ .absorbed = absorbed, .dropped = dropped };
    }

    pub fn close(self: *Runtime, alloc: Allocator, reason: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.accepting = false;
        self.clearLocked(alloc, reason);
    }

    pub fn clear(self: *Runtime, alloc: Allocator, reason: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.clearLocked(alloc, reason);
    }

    fn clearLocked(self: *Runtime, alloc: Allocator, reason: []const u8) void {
        if (self.messages.items.len > 0) {
            debug_trace.logf(
                "acp",
                "dropped steering messages={d} bytes={d} reason={s}",
                .{ self.messages.items.len, self.queued_bytes, reason },
            );
        }
        for (self.messages.items) |entry| freeEntry(alloc, entry);
        self.messages.clearRetainingCapacity();
        freeRequestIdItems(alloc, self.absorbed.items);
        self.absorbed.clearRetainingCapacity();
        self.queued_bytes = 0;
    }

    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        self.close(alloc, "runtime_deinit");
        self.clearToolCallsLocked(alloc);
        self.messages.deinit(alloc);
        self.absorbed.deinit(alloc);
        self.tool_calls.deinit(alloc);
        self.* = .{};
    }
};

pub fn freeDrained(alloc: Allocator, drained: Drained) void {
    for (drained.texts) |text| alloc.free(text);
    if (drained.texts.len > 0) alloc.free(drained.texts);
    for (drained.request_ids) |maybe_id| if (maybe_id) |id| freeRequestId(alloc, id);
    if (drained.request_ids.len > 0) alloc.free(drained.request_ids);
    for (drained.input_ids) |maybe_id| if (maybe_id) |id| alloc.free(id);
    if (drained.input_ids.len > 0) alloc.free(drained.input_ids);
    if (comptime runtime_profile.host.durable_sessions) {
        if (drained.v2_input_ids.len > 0) alloc.free(drained.v2_input_ids);
    }
}

fn requestIdsEqual(lhs: RequestId, rhs: RequestId) bool {
    return switch (lhs) {
        .integer => |value| switch (rhs) {
            .integer => |other| value == other,
            else => false,
        },
        .string => |value| switch (rhs) {
            .string => |other| std.mem.eql(u8, value, other),
            else => false,
        },
        .null => rhs == .null,
    };
}

fn freeEntry(alloc: Allocator, entry: Entry) void {
    alloc.free(entry.text);
    if (entry.request_id) |id| freeRequestId(alloc, id);
    if (entry.input_id) |id| alloc.free(id);
}

fn dupeRequestId(alloc: Allocator, id: RequestId) Allocator.Error!RequestId {
    return switch (id) {
        .integer => |value| .{ .integer = value },
        .string => |value| .{ .string = try alloc.dupe(u8, value) },
        .null => .null,
    };
}

fn freeRequestId(alloc: Allocator, id: RequestId) void {
    switch (id) {
        .string => |value| alloc.free(value),
        .integer, .null => {},
    }
}

fn freeRequestIdItems(alloc: Allocator, ids: []const RequestId) void {
    for (ids) |id| freeRequestId(alloc, id);
}

fn freeRequestIds(alloc: Allocator, ids: []RequestId) void {
    freeRequestIdItems(alloc, ids);
    alloc.free(ids);
}
