const std = @import("std");
const plan = @import("plan.zig");

pub const max_answer_bytes: usize = 64 * 1024;

const records_key = "records";
const owner_key = "owner";
const pid_key = "pid";
const trusted_key = "trusted";
const reason_key = "untrusted_reason";
const no_rule_reason = "no_rule";

pub fn ownRecord(arena: std.mem.Allocator, json: []const u8, pid: u32) plan.RecordState {
    if (json.len > max_answer_bytes) return .other;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return .other;
    const records = recordList(root) orelse return .other;
    var answer: plan.RecordState = .none;
    for (records) |item| {
        const record = objectOf(item) orelse return .other;
        const record_pid = ownerPid(record) orelse return .other;
        if (answer == .none and record_pid == pid) answer = classify(record);
    }
    return answer;
}

fn recordList(root: std.json.Value) ?[]const std.json.Value {
    const top = objectOf(root) orelse return null;
    const records = top.get(records_key) orelse return null;
    return switch (records) {
        .array => |array| array.items,
        else => null,
    };
}

fn objectOf(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn ownerPid(record: std.json.ObjectMap) ?i64 {
    const owner = objectOf(record.get(owner_key) orelse return null) orelse return null;
    const pid = owner.get(pid_key) orelse return null;
    return switch (pid) {
        .integer => |number| number,
        else => null,
    };
}

fn classify(record: std.json.ObjectMap) plan.RecordState {
    if (record.get(trusted_key)) |trusted| switch (trusted) {
        .bool => |is_trusted| if (is_trusted) return .trusted,
        else => {},
    };
    if (record.get(reason_key)) |reason| switch (reason) {
        .string => |text| if (std.mem.eql(u8, text, no_rule_reason)) return .no_rule,
        else => {},
    };
    return .other;
}
