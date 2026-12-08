const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const recent_capacity: usize = 64;
pub const held_capacity: usize = 32;
pub const max_call_id_len: usize = 96;
pub const max_tool_name_len: usize = 64;
pub const max_action_kind_len: usize = 16;
pub const max_reason_len: usize = 48;
pub const max_action_len: usize = 240;
pub const max_rationale_len: usize = 1024;

pub const max_attempts: usize = 16;
pub const max_error_name_len: usize = 40;

pub const AttemptResult = enum(u8) { answered, malformed, timed_out, transient_failure, permanent_failure, call_failed, cancelled };

pub const Attempt = struct {
    result: AttemptResult,
    elapsed_ms: u32,
    error_name_buf: [max_error_name_len]u8 = @splat(0),
    error_name_len: u8 = 0,
    http_status: u16 = 0,

    pub fn init(result: AttemptResult, elapsed_ms: u32, error_name: []const u8, http_status: u16) Attempt {
        var attempt: Attempt = .{ .result = result, .elapsed_ms = elapsed_ms, .http_status = http_status };
        attempt.error_name_len = @intCast(copyInto(&attempt.error_name_buf, error_name));
        return attempt;
    }

    pub fn errorName(self: *const Attempt) []const u8 {
        return self.error_name_buf[0..self.error_name_len];
    }
};

pub const Outcome = enum(u8) {
    clear,
    caution,
    unavailable,
    held,
    @"error",
};

pub const Origin = enum(u8) { root, subagent };

pub const Risk = enum(u8) { none, low, medium, high, critical };

pub const Review = struct {
    at_ms: i64 = 0,
    elapsed_ms: u32 = 0,
    outcome: Outcome = .clear,
    risk: Risk = .none,
    origin: Origin = .root,
    reused: bool = false,
    call_id_buf: [max_call_id_len]u8 = @splat(0),
    call_id_len: u8 = 0,
    tool_name_buf: [max_tool_name_len]u8 = @splat(0),
    tool_name_len: u8 = 0,
    action_kind_buf: [max_action_kind_len]u8 = @splat(0),
    action_kind_len: u8 = 0,
    reason_buf: [max_reason_len]u8 = @splat(0),
    reason_len: u8 = 0,
    action_buf: [max_action_len]u8 = @splat(0),
    action_len: u8 = 0,
    action_total_bytes: u32 = 0,
    rationale_buf: [max_rationale_len]u8 = @splat(0),
    rationale_len: u16 = 0,
    rationale_total_bytes: u32 = 0,
    attempts_buf: [max_attempts]Attempt = @splat(.{ .result = .answered, .elapsed_ms = 0 }),
    attempts_len: u8 = 0,
    attempts_omitted: u16 = 0,

    pub fn callId(self: *const Review) []const u8 {
        return self.call_id_buf[0..self.call_id_len];
    }

    pub fn toolName(self: *const Review) []const u8 {
        return self.tool_name_buf[0..self.tool_name_len];
    }

    pub fn actionKind(self: *const Review) []const u8 {
        return self.action_kind_buf[0..self.action_kind_len];
    }

    pub fn reason(self: *const Review) []const u8 {
        return self.reason_buf[0..self.reason_len];
    }

    pub fn action(self: *const Review) []const u8 {
        return self.action_buf[0..self.action_len];
    }

    pub fn rationale(self: *const Review) []const u8 {
        return self.rationale_buf[0..self.rationale_len];
    }

    pub fn attempts(self: *const Review) []const Attempt {
        return self.attempts_buf[0..self.attempts_len];
    }
};

pub const Record = struct {
    outcome: Outcome,
    risk: Risk = .none,
    origin: Origin = .root,
    reused: bool = false,
    elapsed_ms: u32 = 0,
    call_id: []const u8,
    tool_name: []const u8,
    action_kind: []const u8 = "",
    action: []const u8 = "",
    reason: []const u8 = "",
    rationale: []const u8 = "",
    attempts: []const Attempt = &.{},
    attempts_omitted: u16 = 0,
    at_ms: i64,
};

pub const Counts = struct {
    reviews: u64 = 0,
    reused: u64 = 0,
    clear: u64 = 0,
    caution: u64 = 0,
    unavailable: u64 = 0,
    held: u64 = 0,
    @"error": u64 = 0,
};

fn Ring(comptime capacity: usize) type {
    return struct {
        slots: [capacity]Review = std.mem.zeroes([capacity]Review),
        head: usize = 0,
        stored: usize = 0,

        const Self = @This();

        fn next(self: *Self) *Review {
            const slot = &self.slots[self.head];
            self.head = (self.head + 1) % capacity;
            if (self.stored < capacity) self.stored += 1;
            return slot;
        }

        fn copyOut(self: *const Self, out: []Review) usize {
            const n = @min(self.stored, out.len);
            var i: usize = 0;
            while (i < n) : (i += 1) {
                out[i] = self.slots[(self.head + capacity - n + i) % capacity];
            }
            return n;
        }
    };
}

var mutex: std.Io.Mutex = .init;
var recent: Ring(recent_capacity) = .{};
var held: Ring(held_capacity) = .{};
var counts: Counts = .{};

fn copyInto(buf: []u8, value: []const u8) usize {
    const kept = text_utils.utf8PrefixByBytes(value, buf.len);
    @memcpy(buf[0..kept.len], kept);
    return kept.len;
}

fn copySecretSafe(buf: []u8, value: []const u8) usize {
    const n = text_utils.secretSafePrefixLen(value, buf.len);
    @memcpy(buf[0..n], value[0..n]);
    return n;
}

fn fill(slot: *Review, input: Record) void {
    slot.* = .{
        .at_ms = input.at_ms,
        .elapsed_ms = input.elapsed_ms,
        .outcome = input.outcome,
        .risk = input.risk,
        .origin = input.origin,
        .reused = input.reused,
        .action_total_bytes = @intCast(@min(input.action.len, std.math.maxInt(u32))),
        .rationale_total_bytes = @intCast(@min(input.rationale.len, std.math.maxInt(u32))),
    };
    slot.call_id_len = @intCast(copyInto(&slot.call_id_buf, input.call_id));
    slot.tool_name_len = @intCast(copyInto(&slot.tool_name_buf, input.tool_name));
    slot.action_kind_len = @intCast(copyInto(&slot.action_kind_buf, input.action_kind));
    slot.reason_len = @intCast(copyInto(&slot.reason_buf, input.reason));
    slot.action_len = @intCast(copySecretSafe(&slot.action_buf, input.action));
    slot.rationale_len = @intCast(copySecretSafe(&slot.rationale_buf, input.rationale));
    const kept = @min(input.attempts.len, max_attempts);
    @memcpy(slot.attempts_buf[0..kept], input.attempts[0..kept]);
    slot.attempts_len = @intCast(kept);
    slot.attempts_omitted = input.attempts_omitted +| @as(u16, @intCast(@min(input.attempts.len - kept, std.math.maxInt(u16))));
}

pub fn record(input: Record) void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    fill(recent.next(), input);
    if (input.outcome != .clear) fill(held.next(), input);
    if (input.reused) {
        counts.reused += 1;
        return;
    }
    counts.reviews += 1;
    switch (input.outcome) {
        .clear => counts.clear += 1,
        .caution => counts.caution += 1,
        .unavailable => counts.unavailable += 1,
        .held => counts.held += 1,
        .@"error" => counts.@"error" += 1,
    }
}

pub fn snapshotRecent(out: []Review) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return recent.copyOut(out);
}

pub fn snapshotHeld(out: []Review) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return held.copyOut(out);
}

pub fn totals() Counts {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return counts;
}

pub fn reset() void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    recent.head = 0;
    recent.stored = 0;
    held.head = 0;
    held.stored = 0;
    counts = .{};
}

const testing = std.testing;
