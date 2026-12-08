const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const max_questions: u32 = 20;

const EncodeError = Allocator.Error || error{
    AnswerCountMismatch,
};

fn writeEncodedJson(
    writer: *std.Io.Writer,
    entries: []const types.QuestionBatchEntry,
    answers: []const []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll("[");
    for (entries, 0..) |entry, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"question\":");
        try text_utils.writeJsonCompact(entry.question, writer);
        try writer.writeAll(",\"answer\":");
        try text_utils.writeJsonCompact(answers[index], writer);
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
}

pub fn encodeJson(
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    answers: []const []const u8,
) EncodeError![]u8 {
    if (entries.len != answers.len) return error.AnswerCountMismatch;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    writeEncodedJson(&out.writer, entries, answers) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };

    return out.toOwnedSlice();
}

pub fn decodeJson(
    arena: Allocator,
    output: []const u8,
) Allocator.Error!?[]const types.QuestionAnswer {
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        output,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    if (root != .array) return null;
    const items = root.array.items;
    if (items.len < 1 or items.len > max_questions) return null;

    const answers = try arena.alloc(types.QuestionAnswer, items.len);
    for (items, 0..) |item, index| {
        if (item != .object) return null;
        const question = item.object.get("question") orelse return null;
        const answer = item.object.get("answer") orelse return null;
        if (question != .string or answer != .string) return null;
        answers[index] = .{
            .question = question.string,
            .answer = answer.string,
        };
    }

    return answers;
}
