const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const local_time = @import("../shared/local_time.zig");
const types = @import("../shared/types.zig");

pub const model_call_topic = "model call";

pub fn formatClock(buf: []u8, timestamp_ms: i64) ?[]const u8 {
    if (timestamp_ms <= 0) return null;
    const reading = local_time.local(timestamp_ms) orelse return null;
    return fmt_rt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ reading.hour, reading.minute, reading.second }) catch null;
}

pub fn formatDateClock(buf: []u8, timestamp_ms: i64) ?[]const u8 {
    if (timestamp_ms <= 0) return null;
    const reading = local_time.local(timestamp_ms) orelse return null;
    const month = @tagName(reading.month);
    return fmt_rt.bufPrint(buf, "{c}{s} {d} {d:0>2}:{d:0>2}:{d:0>2}", .{
        std.ascii.toUpper(month[0]),
        month[1..],
        reading.day,
        reading.hour,
        reading.minute,
        reading.second,
    }) catch null;
}

pub fn formatLineTime(buf: []u8, timestamp_ms: i64, previous_ms: ?i64) ?[]const u8 {
    const previous = previous_ms orelse return formatClock(buf, timestamp_ms);
    const day = local_time.local(timestamp_ms) orelse return null;
    const before = local_time.local(previous) orelse return formatClock(buf, timestamp_ms);
    const same_day = day.year == before.year and day.month == before.month and day.day == before.day;
    return if (same_day) formatClock(buf, timestamp_ms) else formatDateClock(buf, timestamp_ms);
}

pub fn writeDuration(writer: *std.Io.Writer, elapsed_ms: u64) !void {
    if (elapsed_ms < std.time.ms_per_min) {
        return fmt_rt.print(writer, "{d}.{d} s", .{ elapsed_ms / std.time.ms_per_s, elapsed_ms % std.time.ms_per_s / 100 });
    }
    const seconds = elapsed_ms / std.time.ms_per_s;
    if (seconds < std.time.s_per_hour) return fmt_rt.print(writer, "{d}m {d}s", .{ seconds / 60, seconds % 60 });
    return fmt_rt.print(writer, "{d}h {d}m", .{ seconds / std.time.s_per_hour, seconds % std.time.s_per_hour / 60 });
}

pub fn writeCount(writer: *std.Io.Writer, count: u64) !void {
    var digits: [20]u8 = undefined;
    const text = fmt_rt.bufPrint(&digits, "{d}", .{count}) catch unreachable;
    for (text, 0..) |digit, index| {
        if (index > 0 and (text.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}

const no_generation_id = "no gen ID returned";

fn bareModel(model: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, model, '/') orelse return model;
    return model[slash + 1 ..];
}

pub fn writeModelCallText(writer: *std.Io.Writer, record: types.ModelCallRecord) !void {
    const model = bareModel(record.model);
    if (record.outcome == .failed) {
        const failure = record.failure orelse "request failed";
        const cause = retryCause(record);
        if (cause) |words| try writer.writeAll(words) else try writeFailureLabel(writer, failure);
        if (record.next_try) |try_number| try fmt_rt.print(writer, " · retrying (try {d})", .{try_number});
        try fmt_rt.print(writer, "\n{s} · {s}", .{ record.provider, model });
        if (record.served_by) |served_by| try fmt_rt.print(writer, " via {s}", .{served_by});
        if (cause != null) {
            try writer.writeAll(" · ");
            try writeFailureLabel(writer, failure);
        }
        if (record.retry_after_s) |seconds| try fmt_rt.print(writer, " · server asked to wait {d} s", .{seconds});
        try writer.writeAll(" · ");
        try writer.writeAll(record.generation_id orelse no_generation_id);
        return;
    }
    try writer.writeAll(model);
    if (record.served_by) |served_by| try fmt_rt.print(writer, " via {s}", .{served_by});
    try writer.writeAll(" · ");
    try writeDuration(writer, record.elapsed_ms);
    if (record.input_tokens) |count| {
        try writer.writeAll(" · in ");
        try writeCount(writer, count);
    }
    if (record.output_tokens) |count| {
        try writer.writeAll(" · out ");
        try writeCount(writer, count);
    }
    if (record.recovered_on_try) |try_number| try fmt_rt.print(writer, " · recovered on try {d}", .{try_number});
    try fmt_rt.print(writer, " · {s}", .{record.generation_id orelse no_generation_id});
    if (record.outcome == .cancelled) try writer.writeAll(" · cancelled");
    if (record.purpose != .turn) try fmt_rt.print(writer, " ({s})", .{purposeLabel(record.purpose)});
}

fn retryCause(record: types.ModelCallRecord) ?[]const u8 {
    if (record.next_try == null) return null;
    const cause = record.retry_cause orelse return null;
    return if (types.validModelCallText(cause)) cause else null;
}

pub fn modelCallTone(record: types.ModelCallRecord) types.NoticeTone {
    if (record.outcome != .failed) return .neutral;
    return if (record.next_try != null) .warning else .@"error";
}

fn purposeLabel(purpose: types.ModelCallPurpose) []const u8 {
    return switch (purpose) {
        .turn => "turn",
        .compaction => "compaction",
    };
}

pub const StepCalls = struct {
    before: []const types.ModelCallRecord = &.{},
    after: []const types.ModelCallRecord = &.{},
    all: []const types.ModelCallRecord = &.{},
};

pub fn stepModelCalls(records: []const types.ModelCallRecord, step: usize) StepCalls {
    var start: usize = 0;
    while (start < records.len and records[start].after_tool_step_count < step) start += 1;
    var end = start;
    while (end < records.len and records[end].after_tool_step_count == step) end += 1;
    const own = records[start..end];
    const writer = textWriter(own) orelse return .{ .before = own, .all = own };
    return .{ .before = own[0..writer], .after = own[writer..], .all = own };
}

fn textWriter(own: []const types.ModelCallRecord) ?usize {
    var index = own.len;
    while (index > 0) {
        index -= 1;
        if (own[index].showed_text) return index;
    }
    if (own.len == 0 or own[own.len - 1].outcome == .failed) return null;
    return own.len - 1;
}

pub fn savedNextTry(records: []const types.ModelCallRecord, index: usize) ?u32 {
    const later = nextTurnCall(records, index) orelse return null;
    return later.resent_as_try;
}

pub fn savedRetryCause(records: []const types.ModelCallRecord, index: usize) ?[]const u8 {
    const later = nextTurnCall(records, index) orelse return null;
    if (later.resent_as_try == null) return null;
    return later.resent_cause;
}

fn nextTurnCall(records: []const types.ModelCallRecord, index: usize) ?types.ModelCallRecord {
    const record = records[index];
    if (record.outcome != .failed or record.purpose != .turn) return null;
    for (records[index + 1 ..]) |later| {
        if (later.after_tool_step_count != record.after_tool_step_count) return null;
        if (later.purpose == .turn) return later;
    }
    return null;
}

fn writeFailureLabel(writer: *std.Io.Writer, kind: []const u8) !void {
    for (kind) |byte| try writer.writeByte(if (byte == '_') ' ' else byte);
}
