const std = @import("std");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");

pub const ring_capacity: usize = 128;
pub const max_session_id_len: usize = 64;
pub const max_model_len: usize = 96;
pub const max_label_len: usize = 16;
pub const max_prompt_len: usize = 240;

pub const running_label = "running";

pub const Turn = struct {
    subagent_id: u64 = 0,
    started_at_ms: i64 = 0,
    ended_at_ms: i64 = 0,
    session_id_buf: [max_session_id_len]u8 = @splat(0),
    session_id_len: u8 = 0,
    model_buf: [max_model_len]u8 = @splat(0),
    model_len: u8 = 0,
    effort_buf: [max_label_len]u8 = @splat(0),
    effort_len: u8 = 0,
    outcome_buf: [max_label_len]u8 = @splat(0),
    outcome_len: u8 = 0,
    prompt_buf: [max_prompt_len]u8 = @splat(0),
    prompt_len: u8 = 0,
    prompt_total_bytes: u32 = 0,

    pub fn sessionId(self: *const Turn) []const u8 {
        return self.session_id_buf[0..self.session_id_len];
    }

    pub fn model(self: *const Turn) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    pub fn effort(self: *const Turn) []const u8 {
        return self.effort_buf[0..self.effort_len];
    }

    pub fn outcome(self: *const Turn) []const u8 {
        if (self.outcome_len == 0) return running_label;
        return self.outcome_buf[0..self.outcome_len];
    }

    pub fn prompt(self: *const Turn) []const u8 {
        return self.prompt_buf[0..self.prompt_len];
    }
};

pub const Start = struct {
    subagent_id: u64,
    session_id: []const u8,
    model: []const u8,
    effort: []const u8,
    prompt: []const u8,
    started_at_ms: i64,
};

var mutex: std.Io.Mutex = .init;
var ring: [ring_capacity]Turn = std.mem.zeroes([ring_capacity]Turn);
var head: usize = 0;
var stored: usize = 0;
var total: u64 = 0;

fn copyInto(buf: []u8, len: *u8, value: []const u8) void {
    const kept = text_utils.utf8PrefixByBytes(value, buf.len);
    @memcpy(buf[0..kept.len], kept);
    len.* = @intCast(kept.len);
}

fn keptPrompt(prompt: []const u8) []const u8 {
    return prompt[0..text_utils.secretSafePrefixLen(prompt, max_prompt_len)];
}

pub fn recordStart(start: Start) void {
    if (start.subagent_id == 0) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const slot = &ring[head];
    head = (head + 1) % ring_capacity;
    if (stored < ring_capacity) stored += 1;
    total += 1;
    slot.subagent_id = start.subagent_id;
    slot.started_at_ms = start.started_at_ms;
    slot.ended_at_ms = 0;
    slot.outcome_len = 0;
    copyInto(&slot.session_id_buf, &slot.session_id_len, start.session_id);
    copyInto(&slot.model_buf, &slot.model_len, start.model);
    copyInto(&slot.effort_buf, &slot.effort_len, start.effort);
    copyInto(&slot.prompt_buf, &slot.prompt_len, keptPrompt(start.prompt));
    slot.prompt_total_bytes = @intCast(@min(start.prompt.len, std.math.maxInt(u32)));
}

pub fn recordEnd(subagent_id: u64, outcome: []const u8, ended_at_ms: i64) void {
    if (subagent_id == 0) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    var i: usize = 0;
    while (i < stored) : (i += 1) {
        const idx = (head + ring_capacity - 1 - i) % ring_capacity;
        const slot = &ring[idx];
        if (slot.subagent_id != subagent_id) continue;
        if (slot.ended_at_ms != 0) return;
        slot.ended_at_ms = @max(ended_at_ms, 1);
        copyInto(&slot.outcome_buf, &slot.outcome_len, outcome);
        return;
    }
}

pub fn snapshot(out: []Turn) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    const n = @min(stored, out.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        out[i] = ring[(head + ring_capacity - n + i) % ring_capacity];
    }
    return n;
}

pub fn totalTurns() u64 {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return total;
}

pub fn reset() void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    head = 0;
    stored = 0;
    total = 0;
}

const testing = std.testing;
