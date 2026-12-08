const std = @import("std");

pub const whitespace = " \t\n";

pub const LexError = error{
    EmbeddedNul,
    InvalidUtf8,
    MalformedEscape,
    UnbalancedQuote,
};

pub const PipeSegment = struct {
    text: []const u8,
    start: usize,
    end: usize,
};

pub const ArgvToken = struct {
    raw: []const u8,
    value: []u8,
    start: usize,
    end: usize,
    quoted: bool = false,
};

pub const Argv = struct {
    tokens: []ArgvToken = &.{},

    pub fn deinit(self: *Argv, alloc: std.mem.Allocator) void {
        for (self.tokens) |token| alloc.free(token.value);
        alloc.free(self.tokens);
        self.* = .{};
    }
};

pub const RedirectionKind = enum {
    read_path,
    write_path,
    read_write_path,
    unsupported,
};

const ShellScan = struct {
    in_single: bool = false,
    in_double: bool = false,
    escaped: bool = false,

    fn unquoted(self: *ShellScan, input: []const u8, index: usize) LexError!?u8 {
        const ch = input[index];
        if (self.escaped) {
            self.escaped = false;
            return null;
        }
        if (ch == '\\' and !self.in_single) {
            if (index + 1 >= input.len) return error.MalformedEscape;
            self.escaped = true;
            return null;
        }
        if (ch == '\'' and !self.in_double) {
            self.in_single = !self.in_single;
            return null;
        }
        if (ch == '"' and !self.in_single) {
            self.in_double = !self.in_double;
            return null;
        }
        if (self.in_single or self.in_double) return null;
        return ch;
    }

    fn finish(self: ShellScan) LexError!void {
        if (self.escaped) return error.MalformedEscape;
        if (self.in_single or self.in_double) return error.UnbalancedQuote;
    }
};

pub fn skipLineContinuations(input: []const u8, i: usize) usize {
    var at = i;
    while (at + 1 < input.len and input[at] == '\\' and input[at + 1] == '\n') at += 2;
    return at;
}

pub fn byteAfterContinuations(input: []const u8, i: usize) u8 {
    const at = skipLineContinuations(input, i);
    return if (at < input.len) input[at] else 0;
}

fn indexBeforeContinuations(input: []const u8, i: usize) ?usize {
    var at = i;
    while (at >= 2 and input[at - 1] == '\n' and input[at - 2] == '\\') {
        if (escapedAt(input, at - 2)) break;
        at -= 2;
    }
    return if (at > 0) at - 1 else null;
}

pub fn endBeforeContinuations(input: []const u8, i: usize) usize {
    return if (indexBeforeContinuations(input, i)) |at| at + 1 else 0;
}

fn escapedAt(input: []const u8, i: usize) bool {
    var backslashes: usize = 0;
    while (backslashes < i and input[i - 1 - backslashes] == '\\') backslashes += 1;
    return backslashes % 2 == 1;
}

pub fn delimitsWordAt(input: []const u8, i: usize) bool {
    return std.mem.findScalar(u8, word_delimiters, input[i]) != null and !escapedAt(input, i);
}

pub fn followsPatternOperator(input: []const u8, i: usize) bool {
    return i > 0 and std.mem.findScalar(u8, ksh_pattern_operators, input[i - 1]) != null and !escapedAt(input, i - 1);
}

pub fn qualifiesWordAt(command: []const u8, before: usize, after: usize) bool {
    if (before == 0) return false;
    if (delimitsWordAt(command, before - 1)) return false;
    return patternAfterWord(command, before, after);
}

fn patternAfterWord(command: []const u8, before: usize, after: usize) bool {
    if (followsPatternOperator(command, before)) return true;
    var next = after;
    while (true) {
        var at = skipLineContinuations(command, next);
        while (at < command.len and (command[at] == ' ' or command[at] == '\t')) at += 1;
        if (at == next) break;
        next = at;
    }
    return next < command.len and command[next] != ')';
}

pub fn opensPatternAfterWordAt(command: []const u8, open: usize) bool {
    const before = endBeforeContinuations(command, open);
    return !opensArrayAt(command, before) and patternAfterWord(command, before, open + 1);
}

fn followsRedirect(input: []const u8, i: usize) bool {
    return followsAngle(input, i, ">");
}

pub fn pipe_segments(alloc: std.mem.Allocator, command: []const u8) ![]PipeSegment {
    try check_input(command);

    var segments: std.ArrayList(PipeSegment) = .empty;
    errdefer segments.deinit(alloc);

    var scan: ShellScan = .{};
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = try scan.unquoted(command, i) orelse continue;

        if (ch == '|') {
            if (followsRedirect(command, i)) continue;
            const next = skipLineContinuations(command, i + 1);
            if (next < command.len and command[next] == '|') {
                i = next;
                continue;
            }
            try segments.append(alloc, trim_segment(command, segment_start, i));
            segment_start = i + 1;
        }
    }

    try scan.finish();
    try segments.append(alloc, trim_segment(command, segment_start, command.len));
    return segments.toOwnedSlice(alloc);
}

pub fn trimCommand(text: []const u8) []const u8 {
    return trim_segment(text, 0, text.len).text;
}

fn trim_segment(command: []const u8, raw_start: usize, raw_end: usize) PipeSegment {
    const segment = command[0..raw_end];
    var start = raw_start;
    while (start < raw_end) {
        const next = skipLineContinuations(segment, start);
        if (next != start) {
            start = next;
        } else if (is_whitespace(command[start])) {
            start += 1;
        } else break;
    }
    var end = raw_end;
    while (end > start) {
        const last = end - 1;
        if (!escapedAt(command, last)) {
            if (!is_whitespace(command[last])) break;
            end = last;
        } else if (command[last] == '\n' and last > start) {
            end = last - 1;
        } else break;
    }
    return .{ .text = command[start..end], .start = start, .end = end };
}

pub fn unsafe_compound_indicator(command: []const u8) bool {
    if (check_input(command)) |_| {} else |_| return true;

    var scan: ShellScan = .{};
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const maybe_ch = scan.unquoted(command, i) catch return true;
        const ch = maybe_ch orelse continue;

        if (ch == '$' and byteAfterContinuations(command, i + 1) == '(') return true;
        if (ch == '`') return true;
        if (ch == '(' or ch == ')' or ch == '{' or ch == '}') return true;
        if (ch == ';' or ch == '\n') return true;
        if (ch == '&') {
            if (byteAfterContinuations(command, i + 1) == '>') continue;
            if (followsRedirect(command, i)) continue;
            return true;
        }
        if (ch == '|' and byteAfterContinuations(command, i + 1) == '|') return true;
    }
    scan.finish() catch return true;
    return false;
}

pub fn tokenize_argv(alloc: std.mem.Allocator, command: []const u8) !Argv {
    try check_input(command);

    var tokens: std.ArrayList(ArgvToken) = .empty;
    errdefer {
        for (tokens.items) |token| alloc.free(token.value);
        tokens.deinit(alloc);
    }
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(alloc);

    var token_start: usize = 0;
    var token_active = false;
    var token_quoted = false;
    var in_single = false;
    var in_double = false;

    var i: usize = 0;
    while (i < command.len) {
        const ch = command[i];

        if (!in_single and !in_double) {
            if (is_whitespace(ch)) {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                token_active = false;
                token_quoted = false;
                i += 1;
                continue;
            }

            if (redirection_operator(command, i)) |op| {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                try append_operator_token(alloc, &tokens, command, i, i + op.len, op.value);
                token_active = false;
                token_quoted = false;
                i += op.len;
                continue;
            }

            if (control_operator_len(command, i)) |op_len| {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                try append_operator_token(alloc, &tokens, command, i, i + op_len, control_operator_value(command, i, op_len));
                token_active = false;
                token_quoted = false;
                i += op_len;
                continue;
            }
        }

        if (ch == '\\' and !in_single and i + 1 < command.len and command[i + 1] == '\n') {
            i += 2;
            continue;
        }

        if (!token_active) {
            token_start = i;
            token_active = true;
        }

        if (ch == '\'' and !in_double) {
            in_single = !in_single;
            token_quoted = true;
            i += 1;
            continue;
        }
        if (ch == '"' and !in_single) {
            in_double = !in_double;
            token_quoted = true;
            i += 1;
            continue;
        }
        if (ch == '\\' and !in_single) {
            if (i + 1 >= command.len) return error.MalformedEscape;
            const next = command[i + 1];
            const keeps_backslash = in_double and switch (next) {
                '$', '`', '"', '\\' => false,
                else => true,
            };
            if (keeps_backslash) try value.append(alloc, ch);
            try value.append(alloc, next);
            i += 2;
            continue;
        }

        try value.append(alloc, ch);
        i += 1;
    }

    if (in_single or in_double) return error.UnbalancedQuote;
    if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, command.len, token_quoted);
    return .{ .tokens = try tokens.toOwnedSlice(alloc) };
}

fn finish_token(
    alloc: std.mem.Allocator,
    tokens: *std.ArrayList(ArgvToken),
    value: *std.ArrayList(u8),
    command: []const u8,
    start: usize,
    end: usize,
    quoted: bool,
) !void {
    const owned = try alloc.dupe(u8, value.items);
    value.clearRetainingCapacity();
    errdefer alloc.free(owned);
    try tokens.append(alloc, .{
        .raw = command[start..end],
        .value = owned,
        .start = start,
        .end = end,
        .quoted = quoted,
    });
}

fn append_operator_token(
    alloc: std.mem.Allocator,
    tokens: *std.ArrayList(ArgvToken),
    command: []const u8,
    start: usize,
    end: usize,
    value: []const u8,
) !void {
    const owned = try alloc.dupe(u8, value);
    errdefer alloc.free(owned);
    try tokens.append(alloc, .{
        .raw = command[start..end],
        .value = owned,
        .start = start,
        .end = end,
    });
}

const RedirectionOperator = struct { len: usize, value: []const u8 };

pub const redirection_operators = [_][]const u8{ "&>>", "<<<", "&>", "<<", "<&", "<>", ">>", ">|", ">&", "<", ">" };

fn redirection_operator(input: []const u8, start: usize) ?RedirectionOperator {
    for (redirection_operators) |operator| {
        var at = start;
        for (operator, 0..) |byte, n| {
            if (n > 0) at = skipLineContinuations(input, at);
            if (at >= input.len or input[at] != byte) break;
            at += 1;
        } else return .{ .len = at - start, .value = operator };
    }
    return null;
}

pub fn redirection_kind(value: []const u8) ?RedirectionKind {
    if (std.mem.eql(u8, value, "<")) return .read_path;
    if (std.mem.eql(u8, value, "<>")) return .read_write_path;
    if (std.mem.eql(u8, value, "<<") or std.mem.eql(u8, value, "<<<") or std.mem.eql(u8, value, "<&")) return .unsupported;

    if (std.mem.eql(u8, value, ">") or
        std.mem.eql(u8, value, ">>") or
        std.mem.eql(u8, value, ">|") or
        std.mem.eql(u8, value, "&>") or
        std.mem.eql(u8, value, "&>>") or
        std.mem.eql(u8, value, ">&"))
    {
        return .write_path;
    }
    return null;
}

const list_operators = [_][]const u8{ ";", "|", "||", "&", "&&" };

pub const control_operators = list_operators ++ [_][]const u8{ "(", ")", "{", "}" };

pub fn isListOperator(value: []const u8) bool {
    return isOneOf(&list_operators, value);
}

pub fn isControlOperator(value: []const u8) bool {
    return isOneOf(&control_operators, value);
}

fn isOneOf(operators: []const []const u8, value: []const u8) bool {
    for (operators) |operator| {
        if (std.mem.eql(u8, operator, value)) return true;
    }
    return false;
}

const ksh_pattern_operators = "@?*+!";

pub const word_delimiters = whitespace ++ ";&|()<>";

pub fn opensArrayAt(command: []const u8, before_end: usize) bool {
    var start = endBeforeContinuations(command, before_end);
    if (start == 0 or command[start - 1] != '=') return false;
    start = endBeforeContinuations(command, start - 1);
    if (start > 0 and command[start - 1] == '+') start = endBeforeContinuations(command, start - 1);
    const name_end = start;
    var first = start;
    while (start > 0 and (std.ascii.isAlphanumeric(command[start - 1]) or command[start - 1] == '_')) {
        first = start - 1;
        start = endBeforeContinuations(command, start - 1);
    }
    if (start == name_end or std.ascii.isDigit(command[first])) return false;
    if (start == 0) return true;
    const delimiter = start - 1;
    if (std.mem.findScalar(u8, whitespace ++ ";&|(", command[delimiter]) == null or escapedAt(command, delimiter)) return false;
    return !startsRedirectionTarget(command, delimiter);
}

fn startsRedirectionTarget(command: []const u8, i: usize) bool {
    var last = i;
    while (command[last] == ' ' or command[last] == '\t') {
        last = indexBeforeContinuations(command, last) orelse return false;
        if (escapedAt(command, last)) return false;
    }
    return switch (command[last]) {
        '<', '>' => true,
        '&' => followsAngle(command, last, "<>"),
        '|' => followsAngle(command, last, ">"),
        '-' => lessThansBefore(command, last) == 2,
        else => false,
    };
}

fn lessThansBefore(command: []const u8, i: usize) usize {
    var count: usize = 0;
    var at = i;
    while (indexBeforeContinuations(command, at)) |before| {
        if (command[before] != '<' or escapedAt(command, before)) break;
        count += 1;
        at = before;
    }
    return count;
}

fn followsAngle(input: []const u8, i: usize, angles: []const u8) bool {
    const at = indexBeforeContinuations(input, i) orelse return false;
    return std.mem.findScalar(u8, angles, input[at]) != null and !escapedAt(input, at);
}

fn control_operator_len(input: []const u8, start: usize) ?usize {
    return switch (input[start]) {
        ';', '(', ')', '{', '}' => 1,
        '|', '&' => blk: {
            const next = skipLineContinuations(input, start + 1);
            break :blk if (next < input.len and input[next] == input[start]) next + 1 - start else 1;
        },
        else => null,
    };
}

fn control_operator_value(input: []const u8, start: usize, len: usize) []const u8 {
    if (len == 1) return input[start .. start + 1];
    return if (input[start] == '|') "||" else "&&";
}

pub fn is_safe_env_assignment(token: []const u8) bool {
    const eq = std.mem.findScalar(u8, token, '=') orelse return false;
    if (eq == 0) return false;
    return is_safe_env_name(token[0..eq]);
}

fn is_safe_env_name(name: []const u8) bool {
    return std.mem.eql(u8, name, "CI") or
        std.mem.eql(u8, name, "NODE_ENV") or
        std.mem.eql(u8, name, "BUN_ENV") or
        std.mem.eql(u8, name, "DENO_ENV") or
        std.mem.eql(u8, name, "PYTHONUNBUFFERED") or
        std.mem.eql(u8, name, "PYTHONWARNINGS") or
        std.mem.eql(u8, name, "RUST_LOG") or
        std.mem.eql(u8, name, "RUST_BACKTRACE") or
        std.mem.eql(u8, name, "TERM") or
        std.mem.eql(u8, name, "COLORTERM") or
        std.mem.eql(u8, name, "NO_COLOR") or
        std.mem.eql(u8, name, "FORCE_COLOR") or
        std.mem.eql(u8, name, "CLICOLOR") or
        std.mem.eql(u8, name, "CLICOLOR_FORCE") or
        std.mem.eql(u8, name, "LANG") or
        std.mem.eql(u8, name, "LC_ALL") or
        std.mem.eql(u8, name, "LC_CTYPE") or
        std.mem.eql(u8, name, "LC_MESSAGES") or
        std.mem.eql(u8, name, "TZ") or
        std.mem.eql(u8, name, "CC") or
        std.mem.eql(u8, name, "CXX") or
        std.mem.eql(u8, name, "AR") or
        std.mem.eql(u8, name, "AS") or
        std.mem.eql(u8, name, "LD") or
        std.mem.eql(u8, name, "CFLAGS") or
        std.mem.eql(u8, name, "CXXFLAGS") or
        std.mem.eql(u8, name, "CPPFLAGS") or
        std.mem.eql(u8, name, "LDFLAGS") or
        std.mem.eql(u8, name, "MAKEFLAGS") or
        std.mem.eql(u8, name, "CMAKE_BUILD_TYPE");
}

pub fn quoteWord(alloc: std.mem.Allocator, word: []const u8) std.mem.Allocator.Error![]u8 {
    const bare = word.len > 0 and for (word) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "._/-", byte) == null) break false;
    } else true;
    if (bare) return alloc.dupe(u8, word);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (word) |byte| {
        if (byte == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, byte);
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}

fn check_input(input: []const u8) LexError!void {
    if (std.mem.findScalar(u8, input, 0) != null) return error.EmbeddedNul;
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
}

pub fn is_whitespace(ch: u8) bool {
    return std.mem.findScalar(u8, whitespace, ch) != null;
}
