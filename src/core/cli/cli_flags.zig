const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const text_utils = @import("../shared/text_utils.zig");

const PackedOptionList = command_specs.PackedOptionList;

pub fn flagName(flag: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, flag, ' ') orelse flag.len;
    return flag[0..end];
}

pub fn takesValue(flag: []const u8) bool {
    return std.mem.findScalar(u8, flag, ' ') != null;
}

pub fn idTable(comptime Id: type, comptime docs: PackedOptionList) [docs.items.len]?Id {
    comptime {
        @setEvalBranchQuota(100_000);
        var table: [docs.items.len]?Id = undefined;
        var used: [@typeInfo(Id).@"enum".field_names.len]bool = @splat(false);
        for (0..docs.items.len) |index| {
            const name = flagName(docs.flag(index));
            if (std.mem.eql(u8, name, "--") or name[0] != '-') {
                table[index] = null;
                continue;
            }
            const id = std.meta.stringToEnum(Id, fieldName(name)) orelse
                @compileError("no " ++ @typeName(Id) ++ " field for " ++ name);
            table[index] = id;
            used[@backingInt(id)] = true;
        }
        for (@typeInfo(Id).@"enum".field_names, used) |field_name, is_used| {
            if (!is_used) @compileError("no option documents " ++ @typeName(Id) ++ "." ++ field_name);
        }
        const result = table;
        return result;
    }
}

fn fieldName(comptime name: []const u8) []const u8 {
    comptime {
        const bare = std.mem.trimStart(u8, name, "-");
        var buffer: [bare.len]u8 = undefined;
        for (bare, 0..) |char, index| buffer[index] = if (char == '-') '_' else char;
        const result = buffer;
        return &result;
    }
}

pub const Match = struct {
    index: usize,
    value: ?[]const u8 = null,
};

pub const Item = union(enum) {
    option: Match,
    positional: []const u8,
};

pub const Failure = union(enum) {
    unknown: struct { flag: []const u8, suggestion: ?[]const u8 },
    missing_value: []const u8,
    unexpected_value: []const u8,
    removed: struct { flag: []const u8, replacement: []const u8 },

    pub fn write(self: Failure, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .unknown => |unknown| {
                try writer.print("unknown flag {f}", .{text_utils.terminalSafe(unknown.flag)});
                if (unknown.suggestion) |suggestion| try fmt_rt.print(writer, " (did you mean {s}?)", .{suggestion});
            },
            .missing_value => |flag| try fmt_rt.print(writer, "{s} needs a value", .{flag}),
            .unexpected_value => |flag| try fmt_rt.print(writer, "{s} doesn't take a value", .{flag}),
            .removed => |removed| try fmt_rt.print(writer, "{s} was removed; {s}", .{ removed.flag, removed.replacement }),
        }
    }
};

pub const Parser = struct {
    docs: PackedOptionList,
    args: []const [:0]const u8,
    index: usize = 0,
    options_ended: bool = false,
    prefix: bool = false,
    dash_operands: bool = false,
    failure: ?Failure = null,

    pub fn init(docs: PackedOptionList, args: []const [:0]const u8) Parser {
        return .{ .docs = docs, .args = args };
    }

    pub fn initDashOperands(docs: PackedOptionList, args: []const [:0]const u8) Parser {
        return .{ .docs = docs, .args = args, .dash_operands = true };
    }

    pub fn initPrefix(docs: PackedOptionList, args: []const [:0]const u8) Parser {
        return .{ .docs = docs, .args = args, .prefix = true };
    }

    pub fn next(self: *Parser) error{InvalidFlag}!?Item {
        while (self.index < self.args.len) {
            const arg = self.args[self.index];
            const is_flag = arg.len >= 2 and arg[0] == '-' and !std.mem.eql(u8, arg, "--");
            if (self.prefix and (!is_flag or self.find(optionName(arg)) == null)) return null;
            self.index += 1;
            if (self.options_ended) return .{ .positional = arg };
            if (std.mem.eql(u8, arg, "--")) {
                self.options_ended = true;
                continue;
            }
            if (!is_flag) return .{ .positional = arg };
            if (self.dash_operands and arg[1] != '-' and self.find(arg) == null) return .{ .positional = arg };
            return try self.option(arg);
        }
        return null;
    }

    fn optionName(arg: []const u8) []const u8 {
        if (!std.mem.startsWith(u8, arg, "--")) return arg;
        const at = std.mem.findScalar(u8, arg, '=') orelse return arg;
        return arg[0..at];
    }

    fn option(self: *Parser, arg: []const u8) error{InvalidFlag}!Item {
        const name = optionName(arg);
        const inline_value = if (name.len < arg.len) arg[name.len + 1 ..] else null;
        const index = self.find(name) orelse
            return self.fail(.{ .unknown = .{ .flag = name, .suggestion = self.closest(name) } });
        const flag = self.docs.flag(index);
        if (self.docs.replacement(index)) |replacement|
            return self.fail(.{ .removed = .{ .flag = name, .replacement = replacement } });
        if (!takesValue(flag)) {
            if (inline_value != null) return self.fail(.{ .unexpected_value = name });
            return .{ .option = .{ .index = index } };
        }
        if (inline_value) |value| return .{ .option = .{ .index = index, .value = value } };
        if (self.index >= self.args.len) return self.fail(.{ .missing_value = name });
        const value = self.args[self.index];
        self.index += 1;
        return .{ .option = .{ .index = index, .value = value } };
    }

    fn find(self: *const Parser, name: []const u8) ?usize {
        for (0..self.docs.len()) |index| {
            const candidate = flagName(self.docs.flag(index));
            if (!std.mem.eql(u8, candidate, "--") and std.mem.eql(u8, candidate, name)) return index;
        }
        return null;
    }

    fn closest(self: *const Parser, name: []const u8) ?[]const u8 {
        var nearest: Nearest = .{ .word = name };
        for (0..self.docs.len()) |index| {
            if (self.docs.replacement(index) != null or self.docs.hidden(index)) continue;
            const candidate = flagName(self.docs.flag(index));
            if (std.mem.eql(u8, candidate, "--") or candidate[0] != '-') continue;
            nearest.offer(candidate);
        }
        return nearest.best;
    }

    fn fail(self: *Parser, failure: Failure) error{InvalidFlag} {
        self.failure = failure;
        return error.InvalidFlag;
    }
};

pub fn firstFailure(docs: PackedOptionList, args: []const [:0]const u8) ?Failure {
    return failureOf(.init(docs, args));
}

pub fn failureOf(start: Parser) ?Failure {
    var parser = start;
    while (parser.next() catch return parser.failure) |_| {}
    return null;
}

pub fn hasJsonFlag(start: Parser) bool {
    var parser = start;
    while (true) {
        const item = (parser.next() catch continue) orelse break;
        const match = switch (item) {
            .positional => continue,
            .option => |option| option,
        };
        if (std.mem.eql(u8, flagName(parser.docs.flag(match.index)), "--json")) return true;
    }
    return false;
}

pub fn valueRange(flag: []const u8) ?struct { min: u64, max: u64 } {
    const space = std.mem.findScalarLast(u8, flag, ' ') orelse return null;
    const placeholder = flag[space + 1 ..];
    if (placeholder.len < 5 or placeholder[0] != '<' or placeholder[placeholder.len - 1] != '>') return null;
    const range = placeholder[1 .. placeholder.len - 1];
    const dash = std.mem.findScalar(u8, range, '-') orelse return null;
    return .{
        .min = std.fmt.parseUnsigned(u64, range[0..dash], 10) catch return null,
        .max = std.fmt.parseUnsigned(u64, range[dash + 1 ..], 10) catch return null,
    };
}

pub fn writeRangeFailure(w: *std.Io.Writer, start: Parser) std.Io.Writer.Error!bool {
    var parser = start;
    while (parser.next() catch return false) |item| switch (item) {
        .positional => {},
        .option => |match| {
            const flag = parser.docs.flag(match.index);
            const range = valueRange(flag) orelse continue;
            const value = match.value orelse continue;
            const number = std.fmt.parseUnsigned(u64, value, 10) catch null;
            if (number) |n| if (n >= range.min and n <= range.max) continue;
            try w.print("{s} takes a whole number from {d} to {d}, not {f}", .{ flagName(flag), range.min, range.max, text_utils.terminalSafe(value) });
            return true;
        },
    };
    return false;
}

fn editDistance(a: []const u8, b: []const u8) ?usize {
    const max = 64;
    if (a.len > max or b.len > max) return null;
    var previous: [max + 1]usize = undefined;
    var current: [max + 1]usize = undefined;
    for (0..b.len + 1) |column| previous[column] = column;
    for (a, 0..) |a_char, row| {
        current[0] = row + 1;
        for (b, 0..) |b_char, column| {
            const substitution = previous[column] + @intFromBool(a_char != b_char);
            current[column + 1] = @min(@min(previous[column + 1] + 1, current[column] + 1), substitution);
        }
        @memcpy(previous[0 .. b.len + 1], current[0 .. b.len + 1]);
    }
    return previous[b.len];
}

pub const Nearest = struct {
    word: []const u8,
    max_edits: usize = 2,
    best: ?[]const u8 = null,
    best_distance: usize = 0,

    pub fn offer(self: *Nearest, candidate: []const u8) void {
        const distance = editDistance(self.word, candidate) orelse return;
        if (distance > self.max_edits) return;
        if (self.best != null and distance >= self.best_distance) return;
        self.best = candidate;
        self.best_distance = distance;
    }
};
