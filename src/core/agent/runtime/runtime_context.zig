const std = @import("std");
const types = @import("../../shared/types.zig");
const compactor = @import("../../compactor/compactor.zig");
const model_context_encoding = @import("../../shared/model_context_encoding.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

pub const update_open_tag = "<" ++ model_context_encoding.context_update_tag ++ ">";
const update_close_tag = "</" ++ model_context_encoding.context_update_tag ++ ">";
const update_preface =
    "The runtime context changed during this session. These blocks replace the turn context and runtime notes in the instructions above, and any earlier update:\n";

pub const State = struct {
    frozen: ?[]const ChatMessage,
    captured: ?[][]u8 = null,
    known_update: ?[]const u8,

    pub fn init(
        arena: Allocator,
        history: []const types.HistoryTurn,
        checkpoint: ?types.ExecutionMemory,
    ) Allocator.Error!State {
        var known_update: ?[]const u8 = null;
        if (checkpoint) |execution| {
            known_update = newestUpdate(execution);
            if (execution.runtime_context) |texts| {
                const captured = try types.dupeRuntimeContext(arena, texts);
                return .{ .frozen = try messagesFrom(arena, captured), .captured = captured, .known_update = known_update };
            }
        }
        var index = history.len;
        while (index > 0) {
            index -= 1;
            const execution = switch (history[index]) {
                .compacted_summary => |entry| {
                    const saved = try compactor.savedRuntimeContext(arena, entry.summary);
                    if (saved.len == 0) break;
                    return .{ .frozen = try messagesFrom(arena, saved), .known_update = known_update };
                },
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
            };
            if (known_update == null) known_update = newestUpdate(execution);
            if (execution.runtime_context) |texts| {
                return .{ .frozen = try messagesFrom(arena, texts), .known_update = known_update };
            }
        }
        return .{ .frozen = null, .known_update = known_update };
    }

    pub fn messages(self: State) []const ChatMessage {
        return self.frozen orelse &.{};
    }

    pub fn refresh(self: *State, arena: Allocator, scratch: Allocator, current: []const ChatMessage) Allocator.Error!?[]const u8 {
        if (self.frozen == null) {
            const texts = try scratch.alloc([]const u8, current.len);
            defer scratch.free(texts);
            for (current, texts) |message, *text| text.* = message.content orelse "";
            const captured = try types.dupeRuntimeContext(arena, texts);
            self.frozen = try messagesFrom(arena, captured);
            if (captured.len > 0) self.captured = captured;
        }
        if (self.known_update) |known| {
            if (try matchesUpdate(scratch, current, known)) return null;
        } else if (sameTexts(current, self.frozen.?)) {
            return null;
        }
        const note = try renderUpdate(arena, current);
        self.known_update = note;
        return note;
    }

    pub fn restartAfterSummary(
        self: *State,
        arena: Allocator,
        scratch: Allocator,
        history: []const types.HistoryTurn,
        kept: []const ChatMessage,
        current: []const ChatMessage,
    ) Allocator.Error!?Restart {
        if (self.captured != null) return null;
        if (history.len == 0) return null;
        const summary = switch (history[0]) {
            .compacted_summary => |entry| entry.summary,
            .assistant, .interrupted => return null,
        };
        if (try compactor.providerBlock(arena, summary)) |block| {
            if (block.runtime_context.len > 0) return null;
        }
        var next = try State.init(arena, history, null);
        if (next.frozen == null) return null;
        if (newestUpdateIn(kept)) |note| next.known_update = note;
        self.* = next;
        return .{ .update = try self.refresh(arena, scratch, current) };
    }
};

const Restart = struct {
    update: ?[]const u8,
};

pub fn renderUpdate(alloc: Allocator, current: []const ChatMessage) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    renderUpdateTo(&out.writer, current) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn renderUpdateTo(writer: *std.Io.Writer, current: []const ChatMessage) std.Io.Writer.Error!void {
    try writer.writeAll(update_open_tag ++ "\n" ++ update_preface);
    for (current) |message| {
        try writer.writeByte('\n');
        try writer.writeAll(message.content orelse "");
        try writer.writeByte('\n');
    }
    try writer.writeAll(update_close_tag);
}

fn matchesUpdate(scratch: Allocator, current: []const ChatMessage, known: []const u8) Allocator.Error!bool {
    const rendered = try renderUpdate(scratch, current);
    defer scratch.free(rendered);
    return std.mem.eql(u8, rendered, known);
}

fn sameTexts(current: []const ChatMessage, frozen: []const ChatMessage) bool {
    if (current.len != frozen.len) return false;
    for (current, frozen) |a, b| {
        if (!std.mem.eql(u8, a.content orelse "", b.content orelse "")) return false;
    }
    return true;
}

fn newestUpdate(execution: types.ExecutionMemory) ?[]const u8 {
    var index = execution.context_notes.len;
    while (index > 0) {
        index -= 1;
        const text = execution.context_notes[index].text;
        if (std.mem.startsWith(u8, text, update_open_tag)) return text;
    }
    return null;
}

fn newestUpdateIn(messages: []const ChatMessage) ?[]const u8 {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        if (!messages[index].context_note) continue;
        const text = messages[index].content orelse continue;
        if (std.mem.startsWith(u8, text, update_open_tag)) return text;
    }
    return null;
}

fn messagesFrom(arena: Allocator, texts: []const []const u8) Allocator.Error![]ChatMessage {
    const messages = try arena.alloc(ChatMessage, texts.len);
    for (texts, messages) |text, *message| message.* = .{ .role = .system, .content = text };
    return messages;
}
