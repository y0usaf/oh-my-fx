const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const text_utils = @import("../../shared/text_utils.zig");
const types = @import("../../shared/types.zig");
const session_codec = @import("../../session/session_codec.zig");
const checkpoint_codec = @import("checkpoint.zig");
const compactor = @import("../../compactor/compactor.zig");

const Allocator = std.mem.Allocator;

pub const version: u8 = resumed_version;
const plain_version: u8 = 1;
const delta_version: u8 = 2;
const naming_version: u8 = 3;
const notes_version: u8 = 4;
const resumed_version: u8 = 5;
pub const max_load_bytes: usize = checkpoint_codec.max_checkpoint_bytes;
pub const max_snapshot_bytes: usize = checkpoint_codec.max_checkpoint_bytes;
const max_safe_position: u64 = (1 << 53) - 1;
pub const max_history_turns = checkpoint_codec.max_history_turns;

const EventType = enum {
    turn_committed,
    turn_progress,
    tool_intent,
    turn_progress_cleared,
    history_replaced,
    input_accepted,
    input_withdrawn,
    turn_yielded,
    tool_result,
    turn_resumed,
};

const InputKind = enum { steer, follow_up };

pub const Input = struct {
    id: []const u8,
    text: []const u8,
    kind: InputKind = .steer,
};

pub const Progress = struct {
    checkpoint: session_codec.RecoveryCheckpoint,
    placed: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
    delta: ?Delta = null,
};

pub const Delta = struct {
    base_seq: u64,
    from: session_codec.ExecutionCounts,
};

pub const ToolResult = struct {
    id: []const u8,
    name: []const u8,
    failed: bool,
    output: []const u8,
    images: []const types.ToolImage = &.{},
};

pub const max_turn_id_bytes = 128;

pub const Event = union(EventType) {
    turn_committed: types.HistoryTurn,
    turn_progress: Progress,
    tool_intent: []const types.ToolCall,
    turn_progress_cleared,
    history_replaced: []const types.HistoryTurn,
    input_accepted: Input,
    input_withdrawn: []const u8,
    turn_yielded,
    tool_result: ToolResult,
    turn_resumed: u8,

    fn eventVersion(self: Event, stored: ?*const session_codec.StoredImages) u8 {
        if (eventUsesNotesSchema(self)) return notes_version;
        if (eventNamesImages(self, stored)) return naming_version;
        return switch (self) {
            .tool_result => delta_version,
            .turn_resumed => resumed_version,
            .turn_progress => |progress| if (progress.delta != null) delta_version else plain_version,
            else => plain_version,
        };
    }
};

pub const PendingInput = struct {
    id: []u8,
    text: []u8,
};

pub const Cursor = struct {
    next_seq: u64 = 1,
    turn: u64 = 1,

    pub fn write(self: Cursor, writer: *std.Io.Writer, event: Event) !Cursor {
        return self.writeWith(writer, event, null);
    }

    pub fn writeNamingImages(self: Cursor, writer: *std.Io.Writer, event: Event, stored: *const session_codec.StoredImages) !Cursor {
        return self.writeWith(writer, event, stored);
    }

    fn writeWith(self: Cursor, writer: *std.Io.Writer, event: Event, stored: ?*const session_codec.StoredImages) !Cursor {
        try fmt_rt.print(writer, "{{\"v\":{d},\"seq\":{d},\"turn\":{d},\"type\":\"{s}\"", .{
            event.eventVersion(stored),
            self.next_seq,
            self.turn,
            @tagName(event),
        });
        switch (event) {
            .turn_committed => |turn| {
                try writer.writeAll(",\"data\":");
                if (stored) |names|
                    try session_codec.writeHistoryTurnNamingImages(writer, turn, .{ .stored = names })
                else
                    try session_codec.writeHistoryTurn(writer, turn);
            },
            .turn_progress => |progress| {
                try writer.writeAll(",\"data\":");
                if (progress.delta) |delta| {
                    if (delta.base_seq >= self.next_seq) return error.InvalidDurableField;
                    if (stored) |names|
                        try session_codec.writeRecoveryCheckpointDeltaNamingImages(writer, progress.checkpoint, delta.from, .{ .stored = names })
                    else
                        try session_codec.writeRecoveryCheckpointDelta(writer, progress.checkpoint, delta.from);
                    try fmt_rt.print(writer, ",\"base\":{d},\"steps\":{d}", .{ delta.base_seq, progress.checkpoint.execution.tool_steps.len });
                } else if (stored) |names| {
                    try session_codec.writeRecoveryCheckpointNamingImages(writer, progress.checkpoint, .{ .stored = names });
                } else {
                    try session_codec.writeRecoveryCheckpoint(writer, progress.checkpoint);
                }
                if (progress.placed.len > 0) {
                    try writer.writeAll(",\"inputs\":");
                    try text_utils.writeJsonCompact(progress.placed, writer);
                }
                if (progress.model) |model| {
                    try writer.writeAll(",\"model\":");
                    try text_utils.writeJsonCompact(model, writer);
                }
                if (progress.turn_id) |id| {
                    try writer.writeAll(",\"turnId\":");
                    try text_utils.writeJsonCompact(id, writer);
                }
            },
            .tool_intent => |calls| {
                try writer.writeAll(",\"data\":");
                try session_codec.writeToolCalls(writer, calls);
            },
            .turn_progress_cleared => {},
            .history_replaced => |history| {
                if (history.len > max_history_turns) return error.JournalTooLarge;
                try writer.writeAll(",\"data\":[");
                for (history, 0..) |turn, index| {
                    if (index > 0) try writer.writeByte(',');
                    if (stored) |names|
                        try session_codec.writeHistoryTurnNamingImages(writer, turn, .{ .stored = names })
                    else
                        try session_codec.writeHistoryTurn(writer, turn);
                }
                try writer.writeByte(']');
            },
            .input_accepted => |input| {
                try writer.writeAll(",\"data\":");
                try std.json.Stringify.value(.{ .id = input.id, .kind = @tagName(input.kind), .text = input.text }, .{}, writer);
            },
            .input_withdrawn => |id| {
                try writer.writeAll(",\"data\":");
                try text_utils.writeJsonCompact(.{ .id = id }, writer);
            },
            .turn_yielded => {},
            .tool_result => |result| {
                try writer.writeAll(",\"data\":{\"id\":");
                try text_utils.writeJsonCompact(result.id, writer);
                try writer.writeAll(",\"name\":");
                try text_utils.writeJsonCompact(result.name, writer);
                try fmt_rt.print(writer, ",\"status\":\"{s}\",\"output\":", .{if (result.failed) "failure" else "success"});
                try text_utils.writeJsonCompact(result.output, writer);
                if (result.images.len > 0) {
                    try writer.writeAll(",\"images\":");
                    try session_codec.writeToolImages(writer, result.images, stored != null);
                }
                try writer.writeByte('}');
            },
            .turn_resumed => |crashes| try fmt_rt.print(writer, ",\"data\":{{\"crashes\":{d}}}", .{crashes}),
        }
        try writer.writeByte('}');
        return .{
            .next_seq = self.next_seq + 1,
            .turn = if (event == .turn_committed) self.turn + 1 else self.turn,
        };
    }
};

fn eventUsesNotesSchema(event: Event) bool {
    return switch (event) {
        .turn_committed => |turn| session_codec.turnUsesNotesSchema(turn),
        .turn_progress => |progress| session_codec.executionUsesNotesSchema(progress.checkpoint.execution),
        .history_replaced => |history| for (history) |turn| {
            if (session_codec.turnUsesNotesSchema(turn)) break true;
        } else false,
        .tool_result, .tool_intent, .turn_progress_cleared, .input_accepted, .input_withdrawn, .turn_yielded, .turn_resumed => false,
    };
}

fn eventNamesImages(event: Event, stored: ?*const session_codec.StoredImages) bool {
    return switch (event) {
        .turn_committed => |turn| session_codec.turnNamesImages(turn, stored),
        .turn_progress => |progress| session_codec.checkpointNamesImages(progress.checkpoint, if (progress.delta) |delta| delta.from else null, stored),
        .history_replaced => |history| for (history) |turn| {
            if (session_codec.turnNamesImages(turn, stored)) break true;
        } else false,
        .tool_result => |result| session_codec.toolImagesNameImages(result.images, stored),
        .tool_intent, .turn_progress_cleared, .input_accepted, .input_withdrawn, .turn_yielded, .turn_resumed => false,
    };
}

const snapshot_magic = "FXSN";
const snapshot_version_quiet: u8 = 1;
const snapshot_version: u8 = 2;
const snapshot_naming_version: u8 = 3;
const snapshot_notes_version: u8 = 4;
const snapshot_header_bytes = snapshot_magic.len + 1 + 8 + 8 + 1;

pub const Snapshot = struct {
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: ?[]const u8 = null,
    checkpoint: []const u8,
};

pub fn encodeSnapshot(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: ?[]const u8,
    checkpoint: []const u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    return encodeSnapshotWith(alloc, seq, turn, last_turn_id, open_turn, checkpoint, snapshot_version);
}

pub fn encodeSnapshotNamingImages(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: []const u8,
    checkpoint: []const u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    return encodeSnapshotWith(alloc, seq, turn, last_turn_id, open_turn, checkpoint, snapshot_naming_version);
}

pub fn encodeSnapshotWithNotes(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: []const u8,
    checkpoint: []const u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    return encodeSnapshotWith(alloc, seq, turn, last_turn_id, open_turn, checkpoint, snapshot_notes_version);
}

fn encodeSnapshotWith(
    alloc: Allocator,
    seq: u64,
    turn: u64,
    last_turn_id: ?[]const u8,
    open_turn: ?[]const u8,
    checkpoint: []const u8,
    open_turn_version: u8,
) error{ OutOfMemory, SnapshotTooLarge }![]u8 {
    const id = last_turn_id orelse "";
    std.debug.assert(id.len <= max_turn_id_bytes);
    const open_bytes: usize = if (open_turn) |open| 4 + open.len else 0;
    if (open_turn) |open| if (open.len > std.math.maxInt(u32)) return error.SnapshotTooLarge;
    const bytes = try alloc.alloc(u8, snapshot_header_bytes + id.len + open_bytes + checkpoint.len);
    @memcpy(bytes[0..snapshot_magic.len], snapshot_magic);
    bytes[snapshot_magic.len] = if (open_turn == null) snapshot_version_quiet else open_turn_version;
    std.mem.writeInt(u64, bytes[snapshot_magic.len + 1 ..][0..8], seq, .little);
    std.mem.writeInt(u64, bytes[snapshot_magic.len + 9 ..][0..8], turn, .little);
    bytes[snapshot_header_bytes - 1] = @intCast(id.len);
    @memcpy(bytes[snapshot_header_bytes..][0..id.len], id);
    var at = snapshot_header_bytes + id.len;
    if (open_turn) |open| {
        std.mem.writeInt(u32, bytes[at..][0..4], @intCast(open.len), .little);
        @memcpy(bytes[at + 4 ..][0..open.len], open);
        at += open_bytes;
    }
    @memcpy(bytes[at..], checkpoint);
    return bytes;
}

pub fn parseSnapshot(bytes: []const u8) LoadError!Snapshot {
    if (bytes.len < snapshot_header_bytes or !std.mem.eql(u8, bytes[0..snapshot_magic.len], snapshot_magic)) {
        return error.InvalidJournal;
    }
    const found_version = bytes[snapshot_magic.len];
    if (found_version > snapshot_notes_version) return error.UnsupportedJournalVersion;
    if (found_version == 0) return error.InvalidJournal;
    const has_open_turn = found_version != snapshot_version_quiet;
    const seq = std.mem.readInt(u64, bytes[snapshot_magic.len + 1 ..][0..8], .little);
    const turn = std.mem.readInt(u64, bytes[snapshot_magic.len + 9 ..][0..8], .little);
    if (seq == 0 or turn == 0 or seq > max_safe_position or turn > max_safe_position) return error.InvalidJournal;
    const id_len = bytes[snapshot_header_bytes - 1];
    if (id_len > max_turn_id_bytes or bytes.len - snapshot_header_bytes < id_len) return error.InvalidJournal;
    var at: usize = snapshot_header_bytes + id_len;
    var open_turn: ?[]const u8 = null;
    if (has_open_turn) {
        if (bytes.len - at < 4) return error.InvalidJournal;
        const open_len = std.mem.readInt(u32, bytes[at..][0..4], .little);
        at += 4;
        if (open_len == 0 or bytes.len - at < open_len) return error.InvalidJournal;
        open_turn = bytes[at..][0..open_len];
        at += open_len;
    }
    return .{
        .seq = seq,
        .turn = turn,
        .last_turn_id = if (id_len == 0) null else bytes[snapshot_header_bytes..][0..id_len],
        .open_turn = open_turn,
        .checkpoint = bytes[at..],
    };
}

pub fn writeOpenTurn(writer: *std.Io.Writer, turn_id: ?[]const u8, progress: session_codec.RecoveryCheckpoint, crashes: u8) !void {
    return writeOpenTurnWith(writer, turn_id, progress, crashes, null);
}

pub fn writeOpenTurnNamingImages(
    writer: *std.Io.Writer,
    turn_id: ?[]const u8,
    progress: session_codec.RecoveryCheckpoint,
    stored: *const session_codec.StoredImages,
    crashes: u8,
) !bool {
    try writeOpenTurnWith(writer, turn_id, progress, crashes, stored);
    return session_codec.checkpointNamesImages(progress, null, stored);
}

fn writeOpenTurnWith(
    writer: *std.Io.Writer,
    turn_id: ?[]const u8,
    progress: session_codec.RecoveryCheckpoint,
    crashes: u8,
    stored: ?*const session_codec.StoredImages,
) !void {
    try writer.writeByte('{');
    if (turn_id) |id| {
        std.debug.assert(id.len > 0 and id.len <= max_turn_id_bytes);
        try writer.writeAll("\"turnId\":");
        try text_utils.writeJsonCompact(id, writer);
        try writer.writeByte(',');
    }
    if (crashes > 0) try fmt_rt.print(writer, "\"crashes\":{d},", .{crashes});
    try writer.writeAll("\"progress\":");
    if (stored) |names|
        try session_codec.writeRecoveryCheckpointNamingImages(writer, progress, .{ .stored = names })
    else
        try session_codec.writeRecoveryCheckpoint(writer, progress);
    try writer.writeByte('}');
}

pub const LoadError = Allocator.Error || error{
    InvalidJournal,
    UnsupportedJournalVersion,
    OutOfOrderJournalEvent,
    JournalTooLarge,
    JournalTooManyTurns,
};

pub const Folded = struct {
    history: []types.HistoryTurn,
    open_turn: ?session_codec.RecoveryCheckpoint,
    running_calls: []types.ToolCall = &.{},
    finished: []Finished = &.{},
    pending_inputs: []PendingInput = &.{},
    pending_follow_ups: []PendingInput = &.{},
    open_turn_id: ?[]u8 = null,
    last_turn_id: ?[]u8 = null,
    yielded: bool = false,
    open_crashes: u8 = 0,
    cursor: Cursor,

    pub fn deinit(self: *Folded, alloc: Allocator) void {
        types.freeHistoryTurnSlice(alloc, self.history);
        if (self.open_turn) |*checkpoint| checkpoint.deinit(alloc);
        types.freeToolCallSlice(alloc, self.running_calls);
        freeFinished(alloc, self.finished);
        freePendingInputs(alloc, self.pending_inputs);
        freePendingInputs(alloc, self.pending_follow_ups);
        if (self.open_turn_id) |id| alloc.free(id);
        if (self.last_turn_id) |id| alloc.free(id);
        self.* = undefined;
    }
};

pub const Finished = struct {
    id: []u8,
    failed: bool,
    output: []u8,
    images: []types.ToolImage = &.{},
};

fn freeFinished(alloc: Allocator, finished: []Finished) void {
    freeFinishedEntries(alloc, finished);
    alloc.free(finished);
}

fn freeFinishedEntries(alloc: Allocator, finished: []const Finished) void {
    for (finished) |entry| {
        alloc.free(entry.id);
        alloc.free(entry.output);
        types.freeToolImages(alloc, entry.images);
    }
}

pub fn freePendingInputs(alloc: Allocator, inputs: []PendingInput) void {
    for (inputs) |input| {
        alloc.free(input.id);
        alloc.free(input.text);
    }
    alloc.free(inputs);
}

const InputState = struct {
    id: []const u8,
    text: []const u8,
    kind: InputKind,
    placed: bool = false,
    withdrawn: bool = false,

    fn pending(self: InputState, kind: InputKind) bool {
        return self.kind == kind and !self.placed and !self.withdrawn;
    }
};

fn endTurnInputs(inputs: *std.ArrayList(InputState)) void {
    var kept: usize = 0;
    for (inputs.items) |input| {
        if (!input.pending(.follow_up)) continue;
        inputs.items[kept] = input;
        kept += 1;
    }
    inputs.shrinkRetainingCapacity(kept);
}

fn findInput(inputs: []InputState, id: []const u8) ?*InputState {
    for (inputs) |*input| if (std.mem.eql(u8, input.id, id)) return input;
    return null;
}

fn announcedCall(calls: []const std.json.Value, id: []const u8) bool {
    for (calls) |call| {
        if (call != .object) continue;
        const call_id = call.object.get("id") orelse continue;
        if (call_id == .string and std.mem.eql(u8, call_id.string, id)) return true;
    }
    return false;
}

fn finishedOf(alloc: Allocator, calls: []const types.ToolCall, results: []const std.json.Value, sources: session_codec.ImageSources) LoadError![]Finished {
    var finished: std.ArrayList(Finished) = .empty;
    errdefer {
        freeFinishedEntries(alloc, finished.items);
        finished.deinit(alloc);
    }
    for (calls) |call| {
        var newest: ?std.json.Value = null;
        for (results) |result| {
            if (std.mem.eql(u8, result.object.get("id").?.string, call.id)) newest = result;
        }
        const result = newest orelse continue;
        const id = try alloc.dupe(u8, call.id);
        errdefer alloc.free(id);
        const output = try alloc.dupe(u8, result.object.get("output").?.string);
        errdefer alloc.free(output);
        const images: []types.ToolImage = if (result.object.get("images")) |list|
            session_codec.parseToolImages(alloc, list.array.items, sources) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidJournal,
            }
        else
            &.{};
        errdefer types.freeToolImages(alloc, images);
        try finished.append(alloc, .{
            .id = id,
            .failed = std.mem.eql(u8, result.object.get("status").?.string, "failure"),
            .output = output,
            .images = images,
        });
    }
    return finished.toOwnedSlice(alloc);
}

fn stringField(value: std.json.Value, name: []const u8) LoadError![]const u8 {
    if (value != .object) return error.InvalidJournal;
    const field = value.object.get(name) orelse return error.InvalidJournal;
    if (field != .string or field.string.len == 0) return error.InvalidJournal;
    return field.string;
}

pub const Base = struct {
    history: []const types.HistoryTurn = &.{},
    cursor: Cursor = .{},
    last_turn_id: ?[]const u8 = null,
    open_turn: ?[]const u8 = null,
    images: ?*session_codec.ImageResolver = null,
};

pub fn fold(alloc: Allocator, events_json: []const u8) LoadError!Folded {
    return foldFrom(alloc, events_json, .{});
}

pub fn foldFrom(alloc: Allocator, events_json: []const u8, base: Base) LoadError!Folded {
    if (events_json.len > max_load_bytes) return error.JournalTooLarge;
    if (base.history.len > max_history_turns) return error.JournalTooManyTurns;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), events_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJournal,
    };
    if (parsed != .array) return error.InvalidJournal;

    var history: std.ArrayList(types.HistoryTurn) = .empty;
    defer {
        for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
        history.deinit(alloc);
    }
    try history.ensureTotalCapacity(alloc, base.history.len);
    for (base.history) |turn| history.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
    var open: ?std.json.Value = null;
    var open_seq: ?u64 = null;
    var running: std.ArrayList(std.json.Value) = .empty;
    defer running.deinit(alloc);
    var results: std.ArrayList(std.json.Value) = .empty;
    defer results.deinit(alloc);
    var inputs: std.ArrayList(InputState) = .empty;
    defer inputs.deinit(alloc);
    var open_id: ?[]const u8 = null;
    var last_id: ?[]const u8 = base.last_turn_id;
    var yielded = false;
    var crashes: u8 = 0;
    var cursor = base.cursor;
    if (base.open_turn) |text| {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJournal,
        };
        if (value != .object) return error.InvalidJournal;
        const progress = value.object.get("progress") orelse return error.InvalidJournal;
        if (progress != .object) return error.InvalidJournal;
        open = progress;
        open_id = try turnIdOf(value.object.get("turnId"));
        crashes = try snapshotCrashesOf(value.object);
        yielded = true;
    }
    for (parsed.array.items) |value| {
        const event = try envelope(value, cursor);
        if (event.kind != .turn_yielded) yielded = false;
        switch (event.kind) {
            .turn_committed => {
                const turn = try parseTurn(alloc, event.data orelse return error.InvalidJournal, base.images);
                if (replacesHistory(turn)) {
                    for (history.items) |old| types.freeHistoryTurn(alloc, old);
                    history.clearRetainingCapacity();
                }
                history.append(alloc, turn) catch |err| {
                    types.freeHistoryTurn(alloc, turn);
                    return err;
                };
                open = null;
                crashes = 0;
                open_seq = null;
                last_id = open_id;
                open_id = null;
                running.clearRetainingCapacity();
                results.clearRetainingCapacity();
                endTurnInputs(&inputs);
            },
            .turn_progress => {
                const data = event.data orelse return error.InvalidJournal;
                if (data != .object and data != .null) return error.InvalidJournal;
                const seq = cursor.next_seq;
                if (event.base) |extended| {
                    if (open == null or open_seq != extended) return error.InvalidJournal;
                    open = if (data == .null) data else try mergeDelta(arena_state.allocator(), open.?, data);
                } else {
                    if (open == null) open_id = try turnIdOf(event.turn_id);
                    open = data;
                }
                open_seq = seq;
                if (event.inputs) |placed| {
                    if (placed != .array) return error.InvalidJournal;
                    for (placed.array.items) |id| {
                        if (id != .string) return error.InvalidJournal;
                        const input = findInput(inputs.items, id.string) orelse return error.InvalidJournal;
                        if (input.placed or input.withdrawn) return error.InvalidJournal;
                        input.placed = true;
                    }
                }
            },
            .tool_intent => {
                const data = event.data orelse return error.InvalidJournal;
                if (data != .array or data.array.items.len == 0) return error.InvalidJournal;
                if (open == null) return error.InvalidJournal;
                try running.appendSlice(alloc, data.array.items);
            },
            .turn_progress_cleared => {
                if (event.data != null) return error.InvalidJournal;
                open = null;
                crashes = 0;
                open_seq = null;
                last_id = open_id;
                open_id = null;
                running.clearRetainingCapacity();
                results.clearRetainingCapacity();
                endTurnInputs(&inputs);
            },
            .tool_result => {
                const data = event.data orelse return error.InvalidJournal;
                if (open == null) return error.InvalidJournal;
                if (data != .null) {
                    const id = try stringField(data, "id");
                    _ = try stringField(data, "name");
                    const status = try stringField(data, "status");
                    if (!std.mem.eql(u8, status, "success") and !std.mem.eql(u8, status, "failure")) return error.InvalidJournal;
                    const output = data.object.get("output") orelse return error.InvalidJournal;
                    if (output != .string) return error.InvalidJournal;
                    if (data.object.get("images")) |images| if (images != .array) return error.InvalidJournal;
                    if (announcedCall(running.items, id)) try results.append(alloc, data);
                }
            },
            .input_accepted => {
                const data = event.data orelse return error.InvalidJournal;
                const id = try stringField(data, "id");
                const text = try stringField(data, "text");
                const kind: InputKind = if (data.object.get("kind")) |kind_value| parsed_kind: {
                    if (kind_value != .string) return error.InvalidJournal;
                    break :parsed_kind std.meta.stringToEnum(InputKind, kind_value.string) orelse return error.InvalidJournal;
                } else .steer;
                if (findInput(inputs.items, id) != null) return error.InvalidJournal;
                try inputs.append(alloc, .{ .id = id, .text = text, .kind = kind });
            },
            .input_withdrawn => {
                const data = event.data orelse return error.InvalidJournal;
                const input = findInput(inputs.items, try stringField(data, "id")) orelse return error.InvalidJournal;
                if (input.placed or input.withdrawn) return error.InvalidJournal;
                input.withdrawn = true;
            },
            .turn_yielded => {
                if (event.data != null) return error.InvalidJournal;
                if (open == null) return error.InvalidJournal;
                yielded = true;
            },
            .turn_resumed => {
                const data = event.data orelse return error.InvalidJournal;
                if (open == null) return error.InvalidJournal;
                crashes = try crashesOf(data);
            },
            .history_replaced => {
                const data = event.data orelse return error.InvalidJournal;
                if (data != .array) return error.InvalidJournal;
                if (data.array.items.len > max_history_turns) return error.JournalTooManyTurns;
                var replacement: std.ArrayList(types.HistoryTurn) = .empty;
                errdefer {
                    for (replacement.items) |turn| types.freeHistoryTurn(alloc, turn);
                    replacement.deinit(alloc);
                }
                try replacement.ensureTotalCapacity(alloc, data.array.items.len);
                for (data.array.items) |item| replacement.appendAssumeCapacity(try parseTurn(alloc, item, base.images));
                for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
                history.deinit(alloc);
                history = replacement;
            },
        }
        if (history.items.len > max_history_turns) return error.JournalTooManyTurns;
        cursor = .{
            .next_seq = cursor.next_seq + 1,
            .turn = if (event.kind == .turn_committed) cursor.turn + 1 else cursor.turn,
        };
    }

    var open_turn: ?session_codec.RecoveryCheckpoint = null;
    if (open) |data| open_turn = if (data == .null) return error.InvalidJournal else session_codec.parseRecoveryCheckpointWithImages(alloc, data, .{ .names = base.images }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJournal,
    };
    errdefer if (open_turn) |*checkpoint| checkpoint.deinit(alloc);
    const announced = session_codec.parseToolCalls(alloc, .{
        .array = std.json.Array.fromOwnedSlice(alloc, running.items),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJournal,
    };
    const execution: types.ExecutionMemory = if (open_turn) |checkpoint| checkpoint.execution else .{};
    const unanswered = dropAnswered(alloc, announced, execution) catch |err| {
        types.freeToolCallSlice(alloc, announced);
        return err;
    };
    errdefer types.freeToolCallSlice(alloc, unanswered);
    const finished = try finishedOf(alloc, unanswered, results.items, .{ .names = base.images });
    errdefer freeFinished(alloc, finished);
    const pending = try pendingInputsOf(alloc, if (open_turn != null) inputs.items else &.{}, .steer);
    errdefer freePendingInputs(alloc, pending);
    const follow_ups = try pendingInputsOf(alloc, inputs.items, .follow_up);
    errdefer freePendingInputs(alloc, follow_ups);
    const open_turn_id = if (open_id) |id| try alloc.dupe(u8, id) else null;
    errdefer if (open_turn_id) |id| alloc.free(id);
    const last_turn_id = if (last_id) |id| try alloc.dupe(u8, id) else null;
    errdefer if (last_turn_id) |id| alloc.free(id);
    const owned = try history.toOwnedSlice(alloc);
    return .{
        .history = owned,
        .open_turn = open_turn,
        .running_calls = unanswered,
        .finished = finished,
        .pending_inputs = pending,
        .pending_follow_ups = follow_ups,
        .open_turn_id = open_turn_id,
        .last_turn_id = last_turn_id,
        .yielded = yielded and open_turn != null,
        .open_crashes = crashes,
        .cursor = cursor,
    };
}

fn pendingInputsOf(alloc: Allocator, inputs: []const InputState, kind: InputKind) Allocator.Error![]PendingInput {
    var count: usize = 0;
    for (inputs) |input| {
        if (input.pending(kind)) count += 1;
    }
    const pending = try alloc.alloc(PendingInput, count);
    var filled: usize = 0;
    errdefer {
        for (pending[0..filled]) |input| {
            alloc.free(input.id);
            alloc.free(input.text);
        }
        alloc.free(pending);
    }
    for (inputs) |input| {
        if (!input.pending(kind)) continue;
        const id = try alloc.dupe(u8, input.id);
        errdefer alloc.free(id);
        pending[filled] = .{ .id = id, .text = try alloc.dupe(u8, input.text) };
        filled += 1;
    }
    return pending;
}

fn dropAnswered(alloc: Allocator, calls: []types.ToolCall, execution: types.ExecutionMemory) Allocator.Error![]types.ToolCall {
    var count: usize = 0;
    for (calls, 0..) |_, index| {
        if (keepCall(calls, index, execution)) count += 1;
    }
    const kept = try alloc.alloc(types.ToolCall, count);
    var next: usize = 0;
    for (calls, 0..) |call, index| {
        if (!keepCall(calls, index, execution)) continue;
        kept[next] = call;
        next += 1;
    }
    var index = calls.len;
    while (index > 0) {
        index -= 1;
        if (!keepCall(calls, index, execution)) types.freeToolCall(alloc, calls[index]);
    }
    alloc.free(calls);
    return kept;
}

fn keepCall(calls: []const types.ToolCall, index: usize, execution: types.ExecutionMemory) bool {
    for (calls[0..index]) |prior| if (std.mem.eql(u8, prior.id, calls[index].id)) return false;
    return !hasResult(execution, calls[index].id);
}

fn hasResult(execution: types.ExecutionMemory, call_id: []const u8) bool {
    for (execution.tool_steps) |step| {
        for (step.tool_results) |result| if (std.mem.eql(u8, result.tool_call_id, call_id)) return true;
    }
    return false;
}

const Envelope = struct {
    kind: EventType,
    data: ?std.json.Value,
    inputs: ?std.json.Value,
    turn_id: ?std.json.Value,
    base: ?u64,
};

fn envelope(value: std.json.Value, cursor: Cursor) LoadError!Envelope {
    if (value != .object) return error.InvalidJournal;
    const object = value.object;
    const event_version = try integerField(object, "v");
    if (event_version > version) return error.UnsupportedJournalVersion;
    if (event_version < plain_version) return error.InvalidJournal;
    if (try integerField(object, "seq") != cursor.next_seq) return error.OutOfOrderJournalEvent;
    if (try integerField(object, "turn") != cursor.turn) return error.OutOfOrderJournalEvent;
    const kind_value = object.get("type") orelse return error.InvalidJournal;
    if (kind_value != .string) return error.InvalidJournal;
    const kind = std.meta.stringToEnum(EventType, kind_value.string) orelse return error.InvalidJournal;
    const base: ?u64 = if (object.get("base") != null) try integerField(object, "base") else null;
    if (event_version == plain_version and (base != null or kind == .tool_result)) return error.InvalidJournal;
    if (base != null and kind != .turn_progress) return error.InvalidJournal;
    return .{ .kind = kind, .data = object.get("data"), .inputs = object.get("inputs"), .turn_id = object.get("turnId"), .base = base };
}

fn mergeDelta(arena: Allocator, base: std.json.Value, delta: std.json.Value) LoadError!std.json.Value {
    if (base != .object or delta != .object) return error.InvalidJournal;
    if (delta.object.get("user") != null) return error.InvalidJournal;
    const user = base.object.get("user") orelse return error.InvalidJournal;
    const base_execution = base.object.get("execution") orelse return error.InvalidJournal;
    const delta_execution = delta.object.get("execution") orelse return error.InvalidJournal;
    if (base_execution != .object or delta_execution != .object) return error.InvalidJournal;
    var execution = try delta_execution.object.clone(arena);
    for ([_][]const u8{ "tool_steps", "files", "steering" }) |name| {
        const earlier = base_execution.object.get(name) orelse return error.InvalidJournal;
        const later = delta_execution.object.get(name) orelse return error.InvalidJournal;
        if (earlier != .array or later != .array) return error.InvalidJournal;
        var items = try std.json.Array.initCapacity(arena, earlier.array.items.len + later.array.items.len);
        items.appendSliceAssumeCapacity(earlier.array.items);
        items.appendSliceAssumeCapacity(later.array.items);
        try execution.put(arena, name, .{ .array = items });
    }
    var merged = try delta.object.clone(arena);
    try merged.put(arena, "user", user);
    try merged.put(arena, "execution", .{ .object = execution });
    return .{ .object = merged };
}

fn turnIdOf(value: ?std.json.Value) LoadError!?[]const u8 {
    const id = value orelse return null;
    if (id != .string or id.string.len == 0 or id.string.len > max_turn_id_bytes) return error.InvalidJournal;
    return id.string;
}

fn integerField(object: std.json.ObjectMap, name: []const u8) LoadError!u64 {
    const value = object.get(name) orelse return error.InvalidJournal;
    if (value != .integer or value.integer < 0) return error.InvalidJournal;
    return @intCast(value.integer);
}

fn crashesOf(data: std.json.Value) LoadError!u8 {
    if (data != .object) return error.InvalidJournal;
    const count = try integerField(data.object, "crashes");
    return std.math.cast(u8, count) orelse error.InvalidJournal;
}

fn snapshotCrashesOf(object: std.json.ObjectMap) LoadError!u8 {
    const value = object.get("crashes") orelse return 0;
    if (value != .integer or value.integer < 0) return error.InvalidJournal;
    return std.math.cast(u8, value.integer) orelse error.InvalidJournal;
}

fn replacesHistory(turn: types.HistoryTurn) bool {
    return switch (turn) {
        .compacted_summary => |entry| compactor.replacesPriorContext(entry.summary),
        else => false,
    };
}

fn parseTurn(alloc: Allocator, value: std.json.Value, images: ?*session_codec.ImageResolver) LoadError!types.HistoryTurn {
    return session_codec.parseHistoryTurnWithImages(alloc, value, .{ .names = images }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJournal,
    };
}
