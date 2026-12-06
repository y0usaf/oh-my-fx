const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const text_utils = @import("../../shared/text_utils.zig");
const types = @import("../../shared/types.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const session_codec = @import("../../session/session_codec.zig");
const image_data = @import("../../images/image_data.zig");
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

test "a journal crash count reads or is refused on fuzzed bytes, and what reads writes back the same" {
    try std.testing.fuzz({}, fuzzCrashCount, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"crashes\":2}",
            "{\"crashes\":0}",
            "{\"crashes\":255}",
            "{\"crashes\":256}",
            "{\"crashes\":-1}",
            "{\"crashes\":2.5}",
            "{\"crashes\":true}",
            "{\"crashes\":2,\"crashes\":3}",
            "[2]",
            "2",
        }) ++ @import("fuzz_corpus").journal_crash_count.*),
    });
}

test "every saved input of the journal_crash_count fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").journal_crash_count);
}

fn fuzzCrashCount(_: void, smith: *std.testing.Smith) !void {
    var buffer: [512]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, buffer[0..len], .{}) catch return;
    if (crashesOf(value)) |crashes| {
        const written = try a.print("{{\"crashes\":{d}}}", .{crashes});
        const again = try std.json.parseFromSliceLeaky(std.json.Value, a, written, .{});
        try std.testing.expectEqual(crashes, try crashesOf(again));
        try std.testing.expectEqual(crashes, try snapshotCrashesOf(again.object));
    } else |_| {}
    if (value == .object) {
        if (snapshotCrashesOf(value.object)) |crashes| {
            const written = try a.print("{{\"crashes\":{d}}}", .{crashes});
            const again = try std.json.parseFromSliceLeaky(std.json.Value, a, written, .{});
            try std.testing.expectEqual(crashes, try snapshotCrashesOf(again.object));
        } else |_| {}
    }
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

fn testTurn(alloc: Allocator, prompt: []const u8, answer: []const u8) !types.HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = try alloc.dupe(u8, prompt) },
        .assistant = try alloc.dupe(u8, answer),
    } };
}

fn testProgress(alloc: Allocator, prompt: []const u8) !session_codec.RecoveryCheckpoint {
    return .{
        .turn_id = 7,
        .user = .{ .text = try alloc.dupe(u8, prompt) },
        .assistant_source = try alloc.dupe(u8, ""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = .gateway, .model = try alloc.dupe(u8, "fake/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
    };
}

fn testJournal(alloc: Allocator, events: []const Event) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var cursor: Cursor = .{};
    try out.writer.writeByte('[');
    for (events, 0..) |event, index| {
        if (index > 0) try out.writer.writeByte(',');
        cursor = try cursor.write(&out.writer, event);
    }
    try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

test "a journal folds back into the history it recorded" {
    const alloc = std.testing.allocator;
    const first = try testTurn(alloc, "list files", "two files");
    defer types.freeHistoryTurn(alloc, first);
    const second = try testTurn(alloc, "read one", "it says hi");
    defer types.freeHistoryTurn(alloc, second);
    var progress = try testProgress(alloc, "read one");
    defer progress.deinit(alloc);

    const bytes = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_committed = first },
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_committed = second },
    });
    defer alloc.free(bytes);

    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.history.len);
    try std.testing.expectEqualStrings("list files", folded.history[0].assistant.user.text);
    try std.testing.expectEqualStrings("it says hi", folded.history[1].assistant.assistant);
    try std.testing.expect(folded.open_turn == null);
    try std.testing.expectEqual(Cursor{ .next_seq = 5, .turn = 3 }, folded.cursor);
}

test "progress after the last commit is the turn a crash left open" {
    const alloc = std.testing.allocator;
    const first = try testTurn(alloc, "hello", "hi");
    defer types.freeHistoryTurn(alloc, first);
    var progress = try testProgress(alloc, "send the email");
    defer progress.deinit(alloc);

    const open_bytes = try testJournal(alloc, &.{ .{ .turn_committed = first }, .{ .turn_progress = .{ .checkpoint = progress } } });
    defer alloc.free(open_bytes);
    var open = try fold(alloc, open_bytes);
    defer open.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), open.history.len);
    try std.testing.expectEqualStrings("send the email", open.open_turn.?.user.text);
    try std.testing.expectEqual(Cursor{ .next_seq = 3, .turn = 2 }, open.cursor);

    const cleared_bytes = try testJournal(alloc, &.{ .{ .turn_committed = first }, .{ .turn_progress = .{ .checkpoint = progress } }, .turn_progress_cleared });
    defer alloc.free(cleared_bytes);
    var cleared = try fold(alloc, cleared_bytes);
    defer cleared.deinit(alloc);
    try std.testing.expect(cleared.open_turn == null);
    try std.testing.expectEqual(Cursor{ .next_seq = 4, .turn = 2 }, cleared.cursor);
}

test "compaction replaces the folded history" {
    const alloc = std.testing.allocator;
    const old = try testTurn(alloc, "old", "old answer");
    defer types.freeHistoryTurn(alloc, old);
    const kept = try testTurn(alloc, "kept", "kept answer");
    defer types.freeHistoryTurn(alloc, kept);

    const bytes = try testJournal(alloc, &.{
        .{ .turn_committed = old },
        .{ .turn_committed = kept },
        .{ .history_replaced = &.{kept} },
    });
    defer alloc.free(bytes);
    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), folded.history.len);
    try std.testing.expectEqualStrings("kept", folded.history[0].assistant.user.text);
    try std.testing.expectEqual(Cursor{ .next_seq = 4, .turn = 3 }, folded.cursor);
}

test "compaction during a turn leaves the turn open" {
    const alloc = std.testing.allocator;
    const kept = try testTurn(alloc, "kept", "kept answer");
    defer types.freeHistoryTurn(alloc, kept);
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);

    const open_bytes = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .history_replaced = &.{kept} } });
    defer alloc.free(open_bytes);
    var open = try fold(alloc, open_bytes);
    defer open.deinit(alloc);
    try std.testing.expectEqualStrings("long task", open.open_turn.?.user.text);

    const cleared_bytes = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .history_replaced = &.{kept} }, .turn_progress_cleared });
    defer alloc.free(cleared_bytes);
    var cleared = try fold(alloc, cleared_bytes);
    defer cleared.deinit(alloc);
    try std.testing.expect(cleared.open_turn == null);
}

test "a committed compaction summary replaces the turns before it" {
    const alloc = std.testing.allocator;
    const old = try testTurn(alloc, "old", "old answer");
    defer types.freeHistoryTurn(alloc, old);
    const summary: types.HistoryTurn = .{ .compacted_summary = .{
        .summary = try alloc.dupe(u8, "<context_handoff>\n## Conversation summary\n> earlier\n</context_handoff>"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } };
    defer types.freeHistoryTurn(alloc, summary);
    const next = try testTurn(alloc, "next", "next answer");
    defer types.freeHistoryTurn(alloc, next);

    const bytes = try testJournal(alloc, &.{
        .{ .turn_committed = old },
        .{ .turn_committed = summary },
        .{ .turn_committed = next },
    });
    defer alloc.free(bytes);
    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.history.len);
    try std.testing.expect(folded.history[0] == .compacted_summary);
    try std.testing.expectEqualStrings("next", folded.history[1].assistant.user.text);
}

test "announced calls without a result are what a crash left running" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "send two emails");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{
        .{ .id = "call-a", .name = "send_email", .arguments_json = "{}" },
        .{ .id = "call-b", .name = "send_email", .arguments_json = "{}" },
    };

    const bytes = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .tool_intent = &calls } });
    defer alloc.free(bytes);
    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.running_calls.len);
    try std.testing.expectEqualStrings("call-a", folded.running_calls[0].id);
    try std.testing.expectEqualStrings("send_email", folded.running_calls[1].name);
}

test "a call the open turn already answered is no longer running" {
    const alloc = std.testing.allocator;
    var before = try testProgress(alloc, "read then send");
    defer before.deinit(alloc);
    var after = try testProgress(alloc, "read then send");
    defer after.deinit(alloc);
    const read_calls = [_]types.ToolCall{.{ .id = "call-read", .name = "read_file", .arguments_json = "{}" }};
    const send_calls = [_]types.ToolCall{.{ .id = "call-send", .name = "send_email", .arguments_json = "{}" }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("contents"),
        .output_bytes = 8,
        .stored_output_bytes = 8,
    }};
    const steps = [_]types.ToolExecutionStep{.{
        .tool_calls = try types.dupeToolCallSlice(alloc, &read_calls),
        .tool_results = try types.dupePersistedToolResults(alloc, &results),
    }};
    after.execution.tool_steps = try alloc.dupe(types.ToolExecutionStep, &steps);

    const bytes = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = before } },
        .{ .tool_intent = &read_calls },
        .{ .tool_intent = &read_calls },
        .{ .turn_progress = .{ .checkpoint = after } },
        .{ .tool_intent = &send_calls },
    });
    defer alloc.free(bytes);
    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), folded.running_calls.len);
    try std.testing.expectEqualStrings("call-send", folded.running_calls[0].id);
}

fn foldedOpenTurn(alloc: Allocator, bytes: []const u8) ![]u8 {
    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try session_codec.writeRecoveryCheckpoint(&out.writer, folded.open_turn.?);
    return out.toOwnedSlice();
}

test "a progress that carries only what is new folds into the same turn as one that carries all of it" {
    const alloc = std.testing.allocator;
    var before = try testProgress(alloc, "read then send");
    defer before.deinit(alloc);
    var after = try testProgress(alloc, "read then send");
    defer after.deinit(alloc);
    const read_calls = [_]types.ToolCall{.{ .id = "call-read", .name = "read_file", .arguments_json = "{}" }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("contents"),
        .output_bytes = 8,
        .stored_output_bytes = 8,
    }};
    const steps = [_]types.ToolExecutionStep{.{
        .tool_calls = try types.dupeToolCallSlice(alloc, &read_calls),
        .tool_results = try types.dupePersistedToolResults(alloc, &results),
    }};
    after.execution.tool_steps = try alloc.dupe(types.ToolExecutionStep, &steps);

    const whole = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = before } },
        .{ .tool_intent = &read_calls },
        .{ .turn_progress = .{ .checkpoint = after } },
    });
    defer alloc.free(whole);
    const extended = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = before } },
        .{ .tool_intent = &read_calls },
        .{ .turn_progress = .{ .checkpoint = after, .delta = .{ .base_seq = 1, .from = .{} } } },
    });
    defer alloc.free(extended);
    const delta = extended[std.mem.findLast(u8, extended, "{\"v\":2").?..];
    try std.testing.expect(std.mem.find(u8, delta, "\"base\":1,\"steps\":1") != null);
    try std.testing.expect(std.mem.find(u8, delta, "\"user\"") == null);

    const expected = try foldedOpenTurn(alloc, whole);
    defer alloc.free(expected);
    const actual = try foldedOpenTurn(alloc, extended);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    var folded = try fold(alloc, extended);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), folded.running_calls.len);

    const as_v1 = try std.mem.replaceOwned(u8, alloc, extended, "{\"v\":2", "{\"v\":1");
    defer alloc.free(as_v1);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, as_v1));
    const wrong_base = try std.mem.replaceOwned(u8, alloc, extended, "\"base\":1", "\"base\":2");
    defer alloc.free(wrong_base);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, wrong_base));
    const first = extended[0..std.mem.find(u8, extended, ",{\"v\":1,\"seq\":2").?];
    const base_left_out = try std.mem.concat(alloc, u8, &.{
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_progress\",\"data\":null}",
        extended[first.len..],
    });
    defer alloc.free(base_left_out);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, base_left_out));
}

test "a call whose result was recorded as it finished is answered by it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "send two emails");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{
        .{ .id = "call-a", .name = "send_email", .arguments_json = "{}" },
        .{ .id = "call-b", .name = "send_email", .arguments_json = "{}" },
    };
    const bytes = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .tool_intent = &calls },
        .{ .tool_result = .{ .id = "call-a", .name = "send_email", .failed = false, .output = "sent" } },
        .{ .tool_result = .{ .id = "call-x", .name = "send_email", .failed = true, .output = "never announced" } },
    });
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "{\"v\":2,\"seq\":3,\"turn\":1,\"type\":\"tool_result\"") != null);
    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.running_calls.len);
    try std.testing.expectEqual(@as(usize, 1), folded.finished.len);
    try std.testing.expectEqualStrings("call-a", folded.finished[0].id);
    try std.testing.expectEqualStrings("sent", folded.finished[0].output);
    try std.testing.expect(!folded.finished[0].failed);

    const left_out = try std.mem.replaceOwned(u8, alloc, bytes, "\"data\":{\"id\":\"call-a\",\"name\":\"send_email\",\"status\":\"success\",\"output\":\"sent\"}", "\"data\":null");
    defer alloc.free(left_out);
    try std.testing.expect(!std.mem.eql(u8, left_out, bytes));
    var without = try fold(alloc, left_out);
    defer without.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), without.finished.len);
    try std.testing.expectEqual(@as(usize, 2), without.running_calls.len);
}

test "a commit ends the turn's intents, and an intent needs an open turn" {
    const alloc = std.testing.allocator;
    const turn = try testTurn(alloc, "hello", "hi");
    defer types.freeHistoryTurn(alloc, turn);
    var progress = try testProgress(alloc, "hello");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{.{ .id = "call-a", .name = "lookup", .arguments_json = "{}" }};

    const committed = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .tool_intent = &calls }, .{ .turn_committed = turn } });
    defer alloc.free(committed);
    var folded = try fold(alloc, committed);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), folded.running_calls.len);
    try std.testing.expect(folded.open_turn == null);

    const orphan = try testJournal(alloc, &.{.{ .tool_intent = &calls }});
    defer alloc.free(orphan);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, orphan));
}

test "a yield stands until the open turn does anything more, and needs an open turn" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);

    const yielded = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_yielded,
    });
    defer alloc.free(yielded);
    var open = try fold(alloc, yielded);
    defer open.deinit(alloc);
    try std.testing.expect(open.open_turn != null);
    try std.testing.expect(open.yielded);

    const resumed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_yielded,
        .{ .turn_progress = .{ .checkpoint = progress } },
    });
    defer alloc.free(resumed);
    var continued = try fold(alloc, resumed);
    defer continued.deinit(alloc);
    try std.testing.expect(continued.open_turn != null);
    try std.testing.expect(!continued.yielded);

    const ended = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .turn_yielded,
        .{ .turn_committed = turn },
    });
    defer alloc.free(ended);
    var committed = try fold(alloc, ended);
    defer committed.deinit(alloc);
    try std.testing.expect(committed.open_turn == null);
    try std.testing.expect(!committed.yielded);

    const orphan = try testJournal(alloc, &.{.turn_yielded});
    defer alloc.free(orphan);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, orphan));
}

test "a journal with a turn_resumed event is version 5 and folds back its count" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);

    const resumed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 2 },
    });
    defer alloc.free(resumed);
    try std.testing.expect(std.mem.find(u8, resumed, "{\"v\":5,\"seq\":2,\"turn\":1,\"type\":\"turn_resumed\",\"data\":{\"crashes\":2}}") != null);
    var folded = try fold(alloc, resumed);
    defer folded.deinit(alloc);
    try std.testing.expect(folded.open_turn != null);
    try std.testing.expectEqual(@as(u8, 2), folded.open_crashes);
}

test "a journal keeps the newest turn_resumed count of the open turn" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);

    const counted = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 1 },
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 3 },
    });
    defer alloc.free(counted);
    var folded = try fold(alloc, counted);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 3), folded.open_crashes);
}

test "a journal turn that ends after a turn_resumed leaves the next turn at zero" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);

    const committed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 2 },
        .{ .turn_committed = turn },
        .{ .turn_progress = .{ .checkpoint = progress } },
    });
    defer alloc.free(committed);
    var next = try fold(alloc, committed);
    defer next.deinit(alloc);
    try std.testing.expect(next.open_turn != null);
    try std.testing.expectEqual(@as(u8, 0), next.open_crashes);

    const cleared = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 2 },
        .turn_progress_cleared,
        .{ .turn_progress = .{ .checkpoint = progress } },
    });
    defer alloc.free(cleared);
    var after_clear = try fold(alloc, cleared);
    defer after_clear.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 0), after_clear.open_crashes);
}

test "a journal without a turn_resumed event reads zero crashes" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const bytes = try testJournal(alloc, &.{.{ .turn_progress = .{ .checkpoint = progress } }});
    defer alloc.free(bytes);
    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 0), folded.open_crashes);
}

test "a journal refuses a turn_resumed event with no open turn or a count past one byte" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "long task");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "long task", "done");
    defer types.freeHistoryTurn(alloc, turn);

    const orphan = try testJournal(alloc, &.{.{ .turn_resumed = 1 }});
    defer alloc.free(orphan);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, orphan));

    const after_commit = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_committed = turn },
        .{ .turn_resumed = 1 },
    });
    defer alloc.free(after_commit);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, after_commit));

    const progress_only = try testJournal(alloc, &.{.{ .turn_progress = .{ .checkpoint = progress } }});
    defer alloc.free(progress_only);
    const too_big = try alloc.print("{s},{{\"v\":5,\"seq\":2,\"turn\":1,\"type\":\"turn_resumed\",\"data\":{{\"crashes\":256}}}}]", .{progress_only[0 .. progress_only.len - 1]});
    defer alloc.free(too_big);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, too_big));
}

test "an empty journal is a new session" {
    var folded = try fold(std.testing.allocator, "[]");
    defer folded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), folded.history.len);
    try std.testing.expectEqual(Cursor{}, folded.cursor);
}

test "a journal with a gap, a repeat, or a wrong turn is rejected" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        \\[{"v":1,"seq":2,"turn":1,"type":"turn_progress_cleared"}]
        ,
        \\[{"v":1,"seq":1,"turn":1,"type":"turn_progress_cleared"},{"v":1,"seq":1,"turn":1,"type":"turn_progress_cleared"}]
        ,
        \\[{"v":1,"seq":1,"turn":2,"type":"turn_progress_cleared"}]
        ,
    };
    for (cases) |bytes| try std.testing.expectError(error.OutOfOrderJournalEvent, fold(alloc, bytes));
}

test "a journal from a newer fx or with a malformed event is rejected" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(
        error.UnsupportedJournalVersion,
        fold(alloc, "[{\"v\":6,\"seq\":1,\"turn\":1,\"type\":\"turn_progress_cleared\"}]"),
    );
    const malformed = [_][]const u8{
        "{}",
        "[1]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"unknown\"}]",
        "[{\"v\":1,\"seq\":-1,\"turn\":1,\"type\":\"turn_progress_cleared\"}]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_committed\"}]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_committed\",\"data\":{\"kind\":\"nope\"}}]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_progress\",\"data\":{}}]",
        "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_progress_cleared\",\"data\":1}]",
        "[{\"v\":0,\"seq\":1,\"turn\":1,\"type\":\"turn_progress_cleared\"}]",
        "not json",
    };
    for (malformed) |bytes| try std.testing.expectError(error.InvalidJournal, fold(alloc, bytes));
}

test "a fold that runs out of memory frees what it built" {
    const alloc = std.testing.allocator;
    const first = try testTurn(alloc, "hello", "hi");
    defer types.freeHistoryTurn(alloc, first);
    var progress = try testProgress(alloc, "next");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{.{ .id = "call-a", .name = "lookup", .arguments_json = "{}" }};
    const bytes = try testJournal(alloc, &.{
        .{ .turn_committed = first },
        .{ .history_replaced = &.{first} },
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .tool_intent = &calls },
    });
    defer alloc.free(bytes);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, foldAndFree, .{bytes});
}

fn foldAndFree(alloc: Allocator, bytes: []const u8) !void {
    var folded = try fold(alloc, bytes);
    folded.deinit(alloc);
}

test "an accepted steer stays pending until a progress places it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const one = Input{ .id = "in_1", .text = "use tabs" };
    const two = Input{ .id = "in_2", .text = "skip tests" };
    const three = Input{ .id = "in_3", .text = "be brief" };

    const accepted = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .input_accepted = one },
        .{ .input_accepted = two },
        .{ .input_accepted = three },
        .{ .input_withdrawn = "in_2" },
    });
    defer alloc.free(accepted);
    var folded = try fold(alloc, accepted);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), folded.pending_inputs.len);
    try std.testing.expectEqualStrings("in_1", folded.pending_inputs[0].id);
    try std.testing.expectEqualStrings("use tabs", folded.pending_inputs[0].text);
    try std.testing.expectEqualStrings("in_3", folded.pending_inputs[1].id);

    const placed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .input_accepted = one },
        .{ .input_accepted = two },
        .{ .input_withdrawn = "in_2" },
        .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } },
        .{ .input_accepted = three },
    });
    defer alloc.free(placed);
    try std.testing.expect(std.mem.find(u8, placed, "\"inputs\":[\"in_1\"]") != null);
    var after = try fold(alloc, placed);
    defer after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), after.pending_inputs.len);
    try std.testing.expectEqualStrings("in_3", after.pending_inputs[0].id);
}

test "a turn that ends drops the inputs it never placed" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "write it", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const steer = Input{ .id = "in_1", .text = "use tabs" };
    for ([_]Event{ .{ .turn_committed = turn }, .turn_progress_cleared }) |end| {
        const bytes = try testJournal(alloc, &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .input_accepted = steer }, end });
        defer alloc.free(bytes);
        var folded = try fold(alloc, bytes);
        defer folded.deinit(alloc);
        try std.testing.expect(folded.open_turn == null);
        try std.testing.expectEqual(@as(usize, 0), folded.pending_inputs.len);
    }
}

test "a journal that places or withdraws an input it never accepted is refused" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const steer = Input{ .id = "in_1", .text = "use tabs" };
    const cases = [_][]const Event{
        &.{.{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_9"} } }},
        &.{ .{ .turn_progress = .{ .checkpoint = progress } }, .{ .input_withdrawn = "in_9" } },
        &.{ .{ .input_accepted = steer }, .{ .input_accepted = steer } },
        &.{ .{ .input_accepted = steer }, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } }, .{ .input_withdrawn = "in_1" } },
        &.{ .{ .input_accepted = steer }, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } }, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } } },
        &.{ .{ .input_accepted = steer }, .{ .input_withdrawn = "in_1" }, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } } },
    };
    for (cases) |events| {
        const bytes = try testJournal(alloc, events);
        defer alloc.free(bytes);
        try std.testing.expectError(error.InvalidJournal, fold(alloc, bytes));
    }
}

test "a follow-up waits across turns until the turn that runs it places it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "write it", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const later = Input{ .id = "in_1", .text = "then add tests", .kind = .follow_up };
    const steer = Input{ .id = "in_2", .text = "be brief" };

    const queued = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .input_accepted = later },
        .{ .input_accepted = steer },
        .{ .turn_committed = turn },
    });
    defer alloc.free(queued);
    try std.testing.expect(std.mem.find(u8, queued, "\"kind\":\"follow_up\"") != null);
    var waiting = try fold(alloc, queued);
    defer waiting.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), waiting.pending_inputs.len);
    try std.testing.expectEqual(@as(usize, 1), waiting.pending_follow_ups.len);
    try std.testing.expectEqualStrings("then add tests", waiting.pending_follow_ups[0].text);

    const ran = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .input_accepted = later },
        .{ .turn_committed = turn },
        .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"in_1"} } },
    });
    defer alloc.free(ran);
    var running = try fold(alloc, ran);
    defer running.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), running.pending_follow_ups.len);
}

test "a snapshot and the events after it fold into the same session as every event" {
    const alloc = std.testing.allocator;
    const first = try testTurn(alloc, "list files", "two files");
    defer types.freeHistoryTurn(alloc, first);
    const second = try testTurn(alloc, "read one", "it says hi");
    defer types.freeHistoryTurn(alloc, second);
    var progress = try testProgress(alloc, "read the other");
    defer progress.deinit(alloc);
    const events = [_]Event{
        .{ .turn_committed = first },
        .{ .turn_committed = second },
        .{ .turn_progress = .{ .checkpoint = progress } },
    };

    const full = try testJournal(alloc, &events);
    defer alloc.free(full);
    var replayed = try fold(alloc, full);
    defer replayed.deinit(alloc);

    const snapshot = try encodeSnapshot(alloc, 1, 2, null, null, "checkpoint-bytes");
    defer alloc.free(snapshot);
    const parsed = try parseSnapshot(snapshot);
    try std.testing.expectEqual(@as(u64, 1), parsed.seq);
    try std.testing.expectEqual(@as(u64, 2), parsed.turn);
    try std.testing.expect(parsed.last_turn_id == null);
    try std.testing.expectEqualStrings("checkpoint-bytes", parsed.checkpoint);
    var tail_out: std.Io.Writer.Allocating = .init(alloc);
    defer tail_out.deinit();
    var cursor: Cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn };
    try tail_out.writer.writeByte('[');
    for (events[1..], 0..) |event, index| {
        if (index > 0) try tail_out.writer.writeByte(',');
        cursor = try cursor.write(&tail_out.writer, event);
    }
    try tail_out.writer.writeByte(']');
    var resumed = try foldFrom(alloc, tail_out.written(), .{
        .history = &.{first},
        .cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn },
    });
    defer resumed.deinit(alloc);

    try std.testing.expectEqual(replayed.history.len, resumed.history.len);
    try std.testing.expectEqualStrings(replayed.history[1].assistant.assistant, resumed.history[1].assistant.assistant);
    try std.testing.expectEqual(replayed.cursor, resumed.cursor);
    try std.testing.expect(resumed.open_turn != null);
    try std.testing.expectEqualStrings("read the other", resumed.open_turn.?.user.text);

    try std.testing.expectError(error.OutOfOrderJournalEvent, foldFrom(alloc, full, .{
        .history = &.{first},
        .cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn },
    }));
}

test "a superseded progress may leave out its state, the open turn's last may not" {
    const alloc = std.testing.allocator;
    var first = try testProgress(alloc, "first state");
    defer first.deinit(alloc);
    var last = try testProgress(alloc, "last state");
    defer last.deinit(alloc);
    const events = [_]Event{ .{ .turn_progress = .{ .checkpoint = first } }, .{ .turn_progress = .{ .checkpoint = last } } };
    const full = try testJournal(alloc, &events);
    defer alloc.free(full);
    const marker = "\"data\":{";
    const first_data = std.mem.find(u8, full, marker).?;
    const second_event = std.mem.find(u8, full[first_data..], "},{\"v\"").? + first_data;
    const stripped = try std.mem.concat(alloc, u8, &.{ full[0..first_data], "\"data\":null}", full[second_event + 1 ..] });
    defer alloc.free(stripped);
    var folded = try fold(alloc, stripped);
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("last state", folded.open_turn.?.user.text);

    const only_null = "[{\"v\":1,\"seq\":1,\"turn\":1,\"type\":\"turn_progress\",\"data\":null}]";
    try std.testing.expectError(error.InvalidJournal, fold(alloc, only_null));
}

test "a progress event names the model its request goes to" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "look at this");
    defer progress.deinit(alloc);
    const events = [_]Event{.{ .turn_progress = .{ .checkpoint = progress, .model = "provider/model-a" } }};
    const written = try testJournal(alloc, &events);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "\"model\":\"provider/model-a\"") != null);
    var folded = try fold(alloc, written);
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("look at this", folded.open_turn.?.user.text);
}

test "a snapshot carries the last turn's id to the turns after it" {
    const alloc = std.testing.allocator;
    const snapshot = try encodeSnapshot(alloc, 4, 3, "turn-a", null, "checkpoint-bytes");
    defer alloc.free(snapshot);
    const parsed = try parseSnapshot(snapshot);
    try std.testing.expectEqualStrings("turn-a", parsed.last_turn_id.?);
    try std.testing.expectEqualStrings("checkpoint-bytes", parsed.checkpoint);

    var progress = try testProgress(alloc, "keep going");
    defer progress.deinit(alloc);
    var tail_out: std.Io.Writer.Allocating = .init(alloc);
    defer tail_out.deinit();
    const cursor: Cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn };
    try tail_out.writer.writeByte('[');
    _ = try cursor.write(&tail_out.writer, .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "turn-b" } });
    try tail_out.writer.writeByte(']');
    var folded = try foldFrom(alloc, tail_out.written(), .{ .cursor = cursor, .last_turn_id = parsed.last_turn_id });
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("turn-a", folded.last_turn_id.?);
    try std.testing.expectEqualStrings("turn-b", folded.open_turn_id.?);

    const cut = try alloc.dupe(u8, snapshot[0 .. snapshot_header_bytes + 2]);
    defer alloc.free(cut);
    cut[snapshot_header_bytes - 1] = 3;
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(cut));
}

test "a snapshot where a turn yielded restores the turn, and the events after it continue it" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "keep going");
    defer progress.deinit(alloc);
    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try writeOpenTurn(&open_out.writer, "turn-y", progress, 0);
    const snapshot = try encodeSnapshot(alloc, 5, 2, "turn-a", open_out.written(), "checkpoint-bytes");
    defer alloc.free(snapshot);
    const parsed = try parseSnapshot(snapshot);
    try std.testing.expectEqualStrings("checkpoint-bytes", parsed.checkpoint);
    try std.testing.expectEqualStrings(open_out.written(), parsed.open_turn.?);
    const base: Base = .{
        .cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn },
        .last_turn_id = parsed.last_turn_id,
        .open_turn = parsed.open_turn,
    };

    var alone = try foldFrom(alloc, "[]", base);
    defer alone.deinit(alloc);
    try std.testing.expect(alone.yielded);
    try std.testing.expectEqualStrings("keep going", alone.open_turn.?.user.text);
    try std.testing.expectEqualStrings("turn-y", alone.open_turn_id.?);
    try std.testing.expectEqualStrings("turn-a", alone.last_turn_id.?);

    const turn = try testTurn(alloc, "keep going", "done");
    defer types.freeHistoryTurn(alloc, turn);
    var tail_out: std.Io.Writer.Allocating = .init(alloc);
    defer tail_out.deinit();
    var cursor = base.cursor;
    try tail_out.writer.writeByte('[');
    cursor = try cursor.write(&tail_out.writer, .{ .input_accepted = .{ .id = "s1", .text = "also this" } });
    try tail_out.writer.writeByte(',');
    cursor = try cursor.write(&tail_out.writer, .{ .turn_progress = .{ .checkpoint = progress, .placed = &.{"s1"} } });
    const steered_end = tail_out.written().len;
    try tail_out.writer.writeByte(',');
    _ = try cursor.write(&tail_out.writer, .{ .turn_committed = turn });
    try tail_out.writer.writeByte(']');

    const steered_json = try std.mem.concat(alloc, u8, &.{ tail_out.written()[0..steered_end], "]" });
    defer alloc.free(steered_json);
    var steered = try foldFrom(alloc, steered_json, base);
    defer steered.deinit(alloc);
    try std.testing.expect(!steered.yielded);
    try std.testing.expectEqualStrings("turn-y", steered.open_turn_id.?);
    try std.testing.expectEqual(@as(usize, 0), steered.pending_inputs.len);

    var ended = try foldFrom(alloc, tail_out.written(), base);
    defer ended.deinit(alloc);
    try std.testing.expect(ended.open_turn == null);
    try std.testing.expectEqual(@as(usize, 1), ended.history.len);
    try std.testing.expectEqualStrings("turn-y", ended.last_turn_id.?);
    try std.testing.expectEqual(parsed.turn + 1, ended.cursor.turn);
}

test "a journal snapshot of a yielded turn keeps its open turn's crash count" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "keep going");
    defer progress.deinit(alloc);
    const yielded = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress } },
        .{ .turn_resumed = 2 },
        .turn_yielded,
    });
    defer alloc.free(yielded);
    var folded = try fold(alloc, yielded);
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 2), folded.open_crashes);

    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try writeOpenTurn(&open_out.writer, "turn-y", progress, folded.open_crashes);
    const snapshot = try encodeSnapshot(alloc, 3, 1, "turn-a", open_out.written(), "checkpoint-bytes");
    defer alloc.free(snapshot);
    const parsed = try parseSnapshot(snapshot);
    const base: Base = .{
        .cursor = .{ .next_seq = parsed.seq + 1, .turn = parsed.turn },
        .last_turn_id = parsed.last_turn_id,
        .open_turn = parsed.open_turn,
    };
    var restored = try foldFrom(alloc, "[]", base);
    defer restored.deinit(alloc);
    try std.testing.expect(restored.yielded);
    try std.testing.expectEqual(@as(u8, 2), restored.open_crashes);
}

test "a snapshot's open turn that is cut short, empty, or not a turn is refused" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "keep going");
    defer progress.deinit(alloc);
    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try writeOpenTurn(&open_out.writer, null, progress, 0);
    const snapshot = try encodeSnapshot(alloc, 5, 2, null, open_out.written(), "");
    defer alloc.free(snapshot);
    try std.testing.expectEqual(snapshot_version, snapshot[snapshot_magic.len]);
    const quiet = try encodeSnapshot(alloc, 5, 2, null, null, "");
    defer alloc.free(quiet);
    try std.testing.expectEqual(snapshot_version_quiet, quiet[snapshot_magic.len]);
    try std.testing.expect((try parseSnapshot(quiet)).open_turn == null);

    try std.testing.expectError(error.InvalidJournal, parseSnapshot(snapshot[0 .. snapshot.len - 1]));
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(snapshot[0 .. snapshot_header_bytes + 2]));
    const empty = try alloc.dupe(u8, snapshot);
    defer alloc.free(empty);
    std.mem.writeInt(u32, empty[snapshot_header_bytes..][0..4], 0, .little);
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(empty));
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, "[]", .{ .cursor = .{ .next_seq = 6, .turn = 2 }, .open_turn = "{}" }));
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, "[]", .{ .cursor = .{ .next_seq = 6, .turn = 2 }, .open_turn = "{\"turnId\":7,\"progress\":{}}" }));
    try std.testing.expectError(error.InvalidJournal, foldFrom(alloc, "[]", .{ .cursor = .{ .next_seq = 6, .turn = 2 }, .open_turn = "not json" }));
}

test "a snapshot past the positions a JavaScript host can hold is refused" {
    const alloc = std.testing.allocator;
    const far = try encodeSnapshot(alloc, max_safe_position + 1, 2, null, null, "");
    defer alloc.free(far);
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(far));
    const late = try encodeSnapshot(alloc, 3, max_safe_position + 1, null, null, "");
    defer alloc.free(late);
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(late));
    const edge = try encodeSnapshot(alloc, max_safe_position, max_safe_position, null, null, "");
    defer alloc.free(edge);
    _ = try parseSnapshot(edge);
}

test "a snapshot that is not one, or comes from a newer fx, is refused" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidJournal, parseSnapshot("FXCP"));
    try std.testing.expectError(error.InvalidJournal, parseSnapshot("FXSN"));
    const zero = try encodeSnapshot(alloc, 0, 1, null, null, "");
    defer alloc.free(zero);
    try std.testing.expectError(error.InvalidJournal, parseSnapshot(zero));
    const newer = try encodeSnapshot(alloc, 3, 2, null, null, "");
    defer alloc.free(newer);
    newer[snapshot_magic.len] = snapshot_notes_version + 1;
    try std.testing.expectError(error.UnsupportedJournalVersion, parseSnapshot(newer));
}

test "a turn's first progress names it, and the turn keeps that name until it ends" {
    const alloc = std.testing.allocator;
    var progress = try testProgress(alloc, "write it");
    defer progress.deinit(alloc);
    const turn = try testTurn(alloc, "list", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const bytes = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "t1" } },
        .{ .turn_committed = turn },
        .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "t2" } },
        .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "other" } },
    });
    defer alloc.free(bytes);
    var folded = try fold(alloc, bytes);
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings("t1", folded.last_turn_id.?);
    try std.testing.expectEqualStrings("t2", folded.open_turn_id.?);

    const unnamed = try testJournal(alloc, &.{
        .{ .turn_progress = .{ .checkpoint = progress, .turn_id = "t1" } },
        .turn_progress_cleared,
        .{ .turn_progress = .{ .checkpoint = progress } },
    });
    defer alloc.free(unnamed);
    var later = try fold(alloc, unnamed);
    defer later.deinit(alloc);
    try std.testing.expectEqualStrings("t1", later.last_turn_id.?);
    try std.testing.expect(later.open_turn_id == null);

    const named = try testJournal(alloc, &.{.{ .turn_progress = .{ .checkpoint = progress, .turn_id = "x" } }});
    defer alloc.free(named);
    const at = std.mem.find(u8, named, "\"turnId\":\"x\"").?;
    const wrong = try std.mem.concat(alloc, u8, &.{ named[0..at], "\"turnId\":7", named[at + "\"turnId\":\"x\"".len ..] });
    defer alloc.free(wrong);
    try std.testing.expectError(error.InvalidJournal, fold(alloc, wrong));
}

fn testImageUser(alloc: Allocator, png: []const u8) !types.UserTurn {
    const name = session_codec.imageNameOf(png);
    const images = try alloc.alloc(types.ImageAttachment, 1);
    images[0] = .{
        .id = 1,
        .path = try alloc.dupe(u8, "inline://image-1"),
        .media_type = try alloc.dupe(u8, "image/png"),
        .snapshot_sha256 = try alloc.dupe(u8, &name),
        .inline_data = try alloc.dupe(u8, png),
    };
    return .{ .text = try alloc.dupe(u8, "[Image #1]"), .images = images };
}

fn testImageTurn(alloc: Allocator, png: []const u8) !types.HistoryTurn {
    return .{ .assistant = .{ .user = try testImageUser(alloc, png), .assistant = try alloc.dupe(u8, "seen") } };
}

test "a journal names the images the host stored and folds them back from its copies" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\njournal-named";
    const name = session_codec.imageNameOf(png);
    const turn = try testImageTurn(alloc, png);
    defer types.freeHistoryTurn(alloc, turn);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, name);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    _ = try (Cursor{}).writeNamingImages(&out.writer, .{ .turn_committed = turn }, &stored);
    try out.writer.writeByte(']');
    const events = out.written();
    try std.testing.expect(std.mem.startsWith(u8, events, "[{\"v\":3,"));
    try std.testing.expect(std.mem.find(u8, events, "\"inline_ref\":\"" ++ name ++ "\"") != null);
    try std.testing.expect(std.mem.find(u8, events, "journal-named") == null);
    try std.testing.expect(std.mem.find(u8, events, "\"inline_data\"") == null);

    try std.testing.expectError(error.InvalidJournal, fold(alloc, events));

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    try staged.add(alloc, name, try alloc.dupe(u8, png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var folded = try foldFrom(alloc, events, .{ .images = &resolver });
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings(png, folded.history[0].assistant.user.images[0].inline_data.?);
    try std.testing.expectEqual(@as(usize, 0), resolver.missing.count());
    try std.testing.expect(resolver.resolved.contains(name));
}

test "an event that names no image is version 1, byte for byte" {
    const alloc = std.testing.allocator;
    const turn = try testImageTurn(alloc, "\x89PNG\r\n\x1a\nnot-stored");
    defer types.freeHistoryTurn(alloc, turn);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, session_codec.imageNameOf("another image"));

    var plain: std.Io.Writer.Allocating = .init(alloc);
    defer plain.deinit();
    _ = try (Cursor{}).write(&plain.writer, .{ .turn_committed = turn });
    var named: std.Io.Writer.Allocating = .init(alloc);
    defer named.deinit();
    _ = try (Cursor{}).writeNamingImages(&named.writer, .{ .turn_committed = turn }, &stored);
    try std.testing.expectEqualStrings(plain.written(), named.written());
    try std.testing.expect(std.mem.startsWith(u8, named.written(), "{\"v\":1,"));
}

test "a turn with context notes or a saved runtime context is a version 4 event an older fx reports as newer (D93, D94)" {
    const alloc = std.testing.allocator;
    const plain_turn = try testTurn(alloc, "prompt", "answer");
    defer types.freeHistoryTurn(alloc, plain_turn);
    var with_context = try testTurn(alloc, "prompt", "answer");
    defer types.freeHistoryTurn(alloc, with_context);
    const runtime_context = try alloc.alloc([]u8, 1);
    runtime_context[0] = try alloc.dupe(u8, "Runtime context: permission mode is auto.");
    with_context.assistant.execution.runtime_context = runtime_context;
    var with_note = try testTurn(alloc, "prompt", "answer");
    defer types.freeHistoryTurn(alloc, with_note);
    const notes = try alloc.alloc(types.PersistedContextNote, 1);
    notes[0] = .{ .text = try alloc.dupe(u8, "<scoped-rules from=\"sub/AGENTS.md\" scope=\"sub\">\nR\n</scoped-rules>"), .after_tool_step_count = 0 };
    with_note.assistant.execution.context_notes = notes;

    var plain: std.Io.Writer.Allocating = .init(alloc);
    defer plain.deinit();
    _ = try (Cursor{}).write(&plain.writer, .{ .turn_committed = plain_turn });
    try std.testing.expect(std.mem.startsWith(u8, plain.written(), "{\"v\":1,"));
    for ([_]types.HistoryTurn{ with_context, with_note }) |turn| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeByte('[');
        _ = try (Cursor{}).write(&out.writer, .{ .turn_committed = turn });
        try out.writer.writeByte(']');
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "[{\"v\":4,"));
        var folded = try fold(alloc, out.written());
        defer folded.deinit(alloc);
        try std.testing.expect(session_codec.turnUsesNotesSchema(folded.history[0]));
    }
    var replaced: std.Io.Writer.Allocating = .init(alloc);
    defer replaced.deinit();
    _ = try (Cursor{}).write(&replaced.writer, .{ .history_replaced = &.{ plain_turn, with_note } });
    try std.testing.expect(std.mem.startsWith(u8, replaced.written(), "{\"v\":4,"));

    const plain_checkpoint = try checkpoint_codec.encode(alloc, &.{plain_turn}, .{}, .{});
    defer alloc.free(plain_checkpoint);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, plain_checkpoint[4..6], .little));
    const noted_checkpoint = try checkpoint_codec.encode(alloc, &.{ plain_turn, with_context }, .{}, .{});
    defer alloc.free(noted_checkpoint);
    try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, noted_checkpoint[4..6], .little));
    var decoded = try checkpoint_codec.decode(alloc, noted_checkpoint);
    defer decoded.deinit(alloc);
    try std.testing.expect(decoded.history[1].assistant.execution.runtime_context != null);
    const snapshot = try encodeSnapshotWithNotes(alloc, 2, 2, null, "{}", noted_checkpoint);
    defer alloc.free(snapshot);
    try std.testing.expectEqual(snapshot_notes_version, snapshot[snapshot_magic.len]);
    try std.testing.expectEqualStrings("{}", (try parseSnapshot(snapshot)).open_turn.?);
}

test "a turn with a saved effort and a tool result folds back from a version 4 event and checkpoint (D106)" {
    const alloc = std.testing.allocator;
    var turn = try testTurn(alloc, "read", "done");
    defer types.freeHistoryTurn(alloc, turn);
    const calls = [_]types.ToolCall{.{ .id = "call-read", .name = "read_file", .arguments_json = "{}" }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call-read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("contents"),
        .output_bytes = 8,
        .stored_output_bytes = 8,
    }};
    const steps = [_]types.ToolExecutionStep{.{
        .tool_calls = try types.dupeToolCallSlice(alloc, &calls),
        .tool_results = try types.dupePersistedToolResults(alloc, &results),
    }};
    turn.assistant.execution.tool_steps = try alloc.dupe(types.ToolExecutionStep, &steps);
    turn.assistant.execution.turn_effort = types.ReasoningEffort.literal("low");
    turn.assistant.execution.effort_update = types.ReasoningEffort.literal("low");

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    _ = try (Cursor{}).write(&out.writer, .{ .turn_committed = turn });
    try out.writer.writeByte(']');
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "[{\"v\":4,"));
    var folded = try fold(alloc, out.written());
    defer folded.deinit(alloc);

    const checkpoint = try checkpoint_codec.encode(alloc, &.{turn}, .{}, .{});
    defer alloc.free(checkpoint);
    try std.testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, checkpoint[4..6], .little));
    var decoded = try checkpoint_codec.decode(alloc, checkpoint);
    defer decoded.deinit(alloc);

    for ([_]types.HistoryTurn{ folded.history[0], decoded.history[0] }) |read| {
        const execution = read.assistant.execution;
        try std.testing.expectEqualStrings("low", execution.turn_effort.?.label());
        try std.testing.expectEqualStrings("low", execution.effort_update.?.label());
        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
        try std.testing.expectEqualStrings("contents", execution.tool_steps[0].tool_results[0].output);
    }
}

test "one fold names every image the host did not stage" {
    const alloc = std.testing.allocator;
    const first_png = "\x89PNG\r\n\x1a\nfirst-missing";
    const second_png = "\x89PNG\r\n\x1a\nsecond-missing";
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, session_codec.imageNameOf(first_png));
    try stored.add(alloc, session_codec.imageNameOf(second_png));

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    var cursor: Cursor = .{};
    const first = try testImageTurn(alloc, first_png);
    defer types.freeHistoryTurn(alloc, first);
    cursor = try cursor.writeNamingImages(&out.writer, .{ .turn_committed = first }, &stored);
    try out.writer.writeByte(',');
    var progress = try testProgress(alloc, "");
    defer progress.deinit(alloc);
    types.freeUserTurn(alloc, progress.user);
    progress.user = try testImageUser(alloc, second_png);
    _ = try cursor.writeNamingImages(&out.writer, .{ .turn_progress = .{ .checkpoint = progress } }, &stored);
    try out.writer.writeByte(']');

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var folded = try foldFrom(alloc, out.written(), .{ .images = &resolver });
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), resolver.missing.count());
    try std.testing.expect(resolver.missing.contains(session_codec.imageNameOf(first_png)));
    try std.testing.expect(resolver.missing.contains(session_codec.imageNameOf(second_png)));
}

test "a recorded tool result keeps its images, naming the stored one" {
    const alloc = std.testing.allocator;
    const stored_png = image_data.testPngHeader(1, 1);
    const inline_png = image_data.testPngHeader(2, 1);
    const name = session_codec.imageNameOf(&stored_png);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, name);
    var stored_data: [std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(stored_png.len)]u8 = undefined;
    var inline_data: [std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(inline_png.len)]u8 = undefined;
    const images = [_]types.ToolImage{
        .{ .data = @constCast(std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(&stored_data, &stored_png)), .mime_type = @constCast("image/png"), .name = name },
        .{ .data = @constCast(std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(&inline_data, &inline_png)), .mime_type = @constCast("image/png") },
    };
    var progress = try testProgress(alloc, "take two shots");
    defer progress.deinit(alloc);
    const calls = [_]types.ToolCall{.{ .id = "call-a", .name = "screenshot", .arguments_json = "{}" }};

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('[');
    var cursor: Cursor = .{};
    cursor = try cursor.writeNamingImages(&out.writer, .{ .turn_progress = .{ .checkpoint = progress } }, &stored);
    try out.writer.writeByte(',');
    cursor = try cursor.writeNamingImages(&out.writer, .{ .tool_intent = &calls }, &stored);
    try out.writer.writeByte(',');
    _ = try cursor.writeNamingImages(&out.writer, .{ .tool_result = .{ .id = "call-a", .name = "screenshot", .failed = false, .output = "two shots", .images = &images } }, &stored);
    try out.writer.writeByte(']');
    const bytes = out.written();
    try std.testing.expect(std.mem.find(u8, bytes, "{\"v\":3,\"seq\":3,\"turn\":1,\"type\":\"tool_result\"") != null);
    try std.testing.expect(std.mem.find(u8, bytes, images[0].data) == null);
    try std.testing.expect(std.mem.find(u8, bytes, images[1].data) != null);

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    var discover: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer discover.deinit();
    var unstaged = try foldFrom(alloc, bytes, .{ .images = &discover });
    defer unstaged.deinit(alloc);
    try std.testing.expect(discover.missing.contains(name));

    try staged.add(alloc, name, try alloc.dupe(u8, &stored_png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var folded = try foldFrom(alloc, bytes, .{ .images = &resolver });
    defer folded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), resolver.missing.count());
    try std.testing.expectEqual(@as(usize, 1), folded.finished.len);
    try std.testing.expectEqualStrings("two shots", folded.finished[0].output);
    try std.testing.expectEqual(@as(usize, 2), folded.finished[0].images.len);
    try std.testing.expectEqualStrings(images[0].data, folded.finished[0].images[0].data);
    try std.testing.expectEqualStrings(images[1].data, folded.finished[0].images[1].data);
}

test "a yielded snapshot names its open turn's stored images" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nyielded-turn";
    const name = session_codec.imageNameOf(png);
    var stored: session_codec.StoredImages = .{};
    defer stored.deinit(alloc);
    try stored.add(alloc, name);
    var progress = try testProgress(alloc, "");
    defer progress.deinit(alloc);
    types.freeUserTurn(alloc, progress.user);
    progress.user = try testImageUser(alloc, png);

    var open_out: std.Io.Writer.Allocating = .init(alloc);
    defer open_out.deinit();
    try std.testing.expect(try writeOpenTurnNamingImages(&open_out.writer, "turn-y", progress, &stored, 0));
    try std.testing.expect(std.mem.find(u8, open_out.written(), "yielded-turn") == null);
    const snapshot = try encodeSnapshotNamingImages(alloc, 5, 2, null, open_out.written(), "");
    defer alloc.free(snapshot);
    try std.testing.expectEqual(snapshot_naming_version, snapshot[snapshot_magic.len]);
    const parsed = try parseSnapshot(snapshot);

    var staged: session_codec.StagedImages = .{};
    defer staged.deinit(alloc);
    try staged.add(alloc, name, try alloc.dupe(u8, png));
    var resolver: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &staged };
    defer resolver.deinit();
    var folded = try foldFrom(alloc, "[]", .{ .cursor = .{ .next_seq = 6, .turn = 2 }, .open_turn = parsed.open_turn, .images = &resolver });
    defer folded.deinit(alloc);
    try std.testing.expectEqualStrings(png, folded.open_turn.?.user.images[0].inline_data.?);
    try std.testing.expect(folded.yielded);
}
