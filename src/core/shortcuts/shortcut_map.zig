const std = @import("std");
const key_chord = @import("chord.zig");
const model_provider = @import("../config/model_provider.zig");
const durable_model = @import("../shared/durable_model.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

pub const Chord = key_chord.Chord;

pub const Reserved = key_chord.Reserved;

pub const max_model_bytes: usize = durable_model.max_bytes;

pub const max_key_bytes: usize = 64;

pub const max_entries: usize = 32;

pub const max_command_bytes: usize = durable_model.max_bytes;

pub const key_grammar_description = "A key chord: the modifiers ctrl, alt, shift, and super, each at most once and in any order, joined with +, then one key, such as ctrl+f, Alt+Shift+Left, or ctrl+. A plain key with no modifier is typing, not a chord.";

pub const ParseError = error{
    NotAnObject,
    TooManyShortcuts,
    UnknownChord,
    DuplicateChord,
    InvalidAction,
    UnknownAction,
    UnknownField,
    MissingField,
    InvalidProvider,
    InvalidModel,
    InvalidEffort,
    InvalidFastMode,
    InvalidCommand,
    RefusedCommand,
    ReservedChord,
};

const preset_fields = [_][]const u8{ "provider", "model", "effort", "fast_mode" };

pub const Preset = struct {
    provider: model_provider.ProviderId,
    model_bytes: [max_model_bytes]u8,
    model_len: u16,
    effort: types.ReasoningEffort,
    fast_mode: bool,

    pub fn model(self: *const Preset) []const u8 {
        return self.model_bytes[0..self.model_len];
    }
};

pub const Command = struct {
    len: u16 = 0,
    bytes: [max_command_bytes]u8 = undefined,

    pub fn text(self: *const Command) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Action = union(enum) {
    command: Command,
    select_model: Preset,
};

pub const Entry = struct {
    chord: Chord,
    action: Action,
};

pub const Map = struct {
    entries_len: usize = 0,
    entries: [max_entries]Entry = undefined,

    pub fn clear(self: *Map) void {
        self.entries_len = 0;
    }

    pub fn items(self: *const Map) []const Entry {
        return self.entries[0..self.entries_len];
    }

    pub fn find(self: *const Map, chord: Chord) ?*const Entry {
        for (self.items()) |*entry| {
            if (entry.chord.eql(chord)) return entry;
        }
        return null;
    }
};

pub const max_reason_bytes: usize = 256;

pub const CommandRule = *const fn (command: []const u8) bool;

pub const Problem = struct {
    chord: []const u8 = "",
    field: []const u8 = "",
    reserved: ?Reserved = null,
    command: ?[]const u8 = null,
};

pub fn problemReason(problem: Problem, buffer: []u8) ?[]const u8 {
    if (problem.reserved) |reserved| return reserved.chord.reservedMessage(buffer) orelse "that key is reserved for fx";
    if (problem.command) |command| {
        var writer: std.Io.Writer = .fixed(buffer);
        writer.print("{s} is not available from shortcuts", .{command}) catch return "this command is not available from shortcuts";
        return writer.buffered();
    }
    return null;
}

pub fn reservedEntry(text: []const u8) ?Reserved {
    var buffer: [max_key_bytes]u8 = undefined;
    for (key_chord.reserved) |entry| {
        const name = entry.chord.format(&buffer) orelse continue;
        if (std.ascii.eqlIgnoreCase(text, name)) return entry;
    }
    return null;
}

pub fn validateJsonObject(value: std.json.Value, rule: CommandRule) ParseError!void {
    var ignored: Problem = .{};
    return parseJsonObjectImpl(value, &ignored, rule, null);
}

pub fn validateJsonObjectChecked(value: std.json.Value, problem: *Problem, rule: CommandRule) ParseError!void {
    return parseJsonObjectImpl(value, problem, rule, null);
}

pub fn parseJsonObjectInto(value: std.json.Value, rule: CommandRule, out: *Map) ParseError!void {
    var ignored: Problem = .{};
    return parseJsonObjectCheckedInto(value, &ignored, rule, out);
}

pub fn parseJsonObjectCheckedInto(value: std.json.Value, problem: *Problem, rule: CommandRule, out: *Map) ParseError!void {
    return parseJsonObjectImpl(value, problem, rule, out);
}

fn parseJsonObjectImpl(value: std.json.Value, problem: *Problem, rule: CommandRule, out: ?*Map) ParseError!void {
    if (value != .object) return error.NotAnObject;
    if (value.object.count() > max_entries) return error.TooManyShortcuts;

    var chords: [max_entries]Chord = undefined;
    var count: usize = 0;
    var iterator = value.object.iterator();
    while (iterator.next()) |field| {
        problem.* = .{ .chord = field.key_ptr.* };
        if (field.key_ptr.*.len > max_key_bytes) return error.UnknownChord;
        const chord = Chord.parseChecked(field.key_ptr.*) catch |err| switch (err) {
            error.Malformed => return error.UnknownChord,
            error.Reserved => {
                problem.reserved = reservedEntry(field.key_ptr.*);
                return error.ReservedChord;
            },
        };
        for (chords[0..count]) |seen| {
            if (seen.eql(chord)) return error.DuplicateChord;
        }
        try fillActionChecked(field.value_ptr.*, problem, rule, null);
        chords[count] = chord;
        count += 1;
    }

    const dst = out orelse return;
    dst.entries_len = 0;
    var fill_iter = value.object.iterator();
    var idx: usize = 0;
    while (fill_iter.next()) |field| : (idx += 1) {
        dst.entries[idx].chord = chords[idx];
        var ignored: Problem = .{};
        fillActionChecked(field.value_ptr.*, &ignored, rule, &dst.entries[idx].action) catch unreachable;
    }
    dst.entries_len = count;
}

pub fn validateAction(value: std.json.Value, rule: CommandRule) ParseError!void {
    var ignored: Problem = .{};
    return fillActionChecked(value, &ignored, rule, null);
}

fn fillActionChecked(value: std.json.Value, problem: *Problem, rule: CommandRule, out: ?*Action) ParseError!void {
    switch (value) {
        .string => |text| {
            if (out) |dst| {
                dst.* = .{ .command = .{ .len = 0, .bytes = undefined } };
                fillCommand(text, &dst.command) catch |err| return fail(problem, "", err);
            } else {
                fillCommand(text, null) catch |err| return fail(problem, "", err);
            }
            if (!rule(text)) {
                problem.command = text;
                return error.RefusedCommand;
            }
        },
        .object => |object| {
            if (out) |dst| {
                dst.* = .{ .select_model = undefined };
                try fillPreset(object, problem, &dst.select_model);
            } else {
                try fillPreset(object, problem, null);
            }
        },
        else => return fail(problem, "", error.InvalidAction),
    }
}

fn fillCommand(text: []const u8, out: ?*Command) ParseError!void {
    if (text.len < 2 or text.len > max_command_bytes) return error.InvalidCommand;
    if (text[0] != '/' or text[text.len - 1] == ' ' or !text_utils.isTerminalSafe(text)) return error.InvalidCommand;
    const name_end = std.mem.findScalar(u8, text, ' ') orelse text.len;
    const name = text[1..name_end];
    if (name.len == 0 or !std.ascii.isLower(name[0])) return error.InvalidCommand;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-') return error.InvalidCommand;
    }
    if (out) |dst| {
        dst.len = @intCast(text.len);
        @memcpy(dst.bytes[0..text.len], text);
    }
}

fn fail(problem: *Problem, field: []const u8, err: ParseError) ParseError {
    problem.field = field;
    return err;
}

fn fillPreset(object: std.json.ObjectMap, problem: *Problem, out: ?*Preset) ParseError!void {
    for (object.keys()) |key| {
        if (!containsField(key)) return fail(problem, key, error.UnknownField);
    }

    const provider_value = object.get("provider") orelse return fail(problem, "provider", error.MissingField);
    if (provider_value != .string) return fail(problem, "provider", error.InvalidProvider);
    const provider = model_provider.parse(provider_value.string) orelse return fail(problem, "provider", error.InvalidProvider);
    if (provider == .configured) return fail(problem, "provider", error.InvalidProvider);

    const model_value = object.get("model") orelse return fail(problem, "model", error.MissingField);
    if (model_value != .string) return fail(problem, "model", error.InvalidModel);

    const effort_value = object.get("effort") orelse return fail(problem, "effort", error.MissingField);
    if (effort_value != .string) return fail(problem, "effort", error.InvalidEffort);
    const effort = types.ReasoningEffort.parse(effort_value.string) orelse return fail(problem, "effort", error.InvalidEffort);

    const fast_value = object.get("fast_mode") orelse return fail(problem, "fast_mode", error.MissingField);
    if (fast_value != .bool) return fail(problem, "fast_mode", error.InvalidFastMode);

    writePreset(provider, model_value.string, effort, fast_value.bool, out) catch |err| return fail(problem, "model", err);
}

fn writePreset(
    provider: model_provider.ProviderId,
    model_text: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    out: ?*Preset,
) ParseError!void {
    if (provider == .configured) return error.InvalidProvider;
    durable_model.validate(model_text) catch return error.InvalidModel;
    if (!text_utils.isTerminalSafe(model_text)) return error.InvalidModel;

    if (out) |dst| {
        dst.provider = provider;
        dst.model_len = @intCast(model_text.len);
        @memcpy(dst.model_bytes[0..model_text.len], model_text);
        dst.effort = effort;
        dst.fast_mode = fast_mode;
    }
}

fn containsField(key: []const u8) bool {
    for (preset_fields) |field| {
        if (std.mem.eql(u8, field, key)) return true;
    }
    return false;
}
