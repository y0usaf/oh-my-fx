const std = @import("std");
const lex = @import("command_lex.zig");

const whitespace = lex.whitespace;
const is_whitespace = lex.is_whitespace;

const control_operators = ";&|()";

const Redirection = enum {
    none,
    lt,
    lt_lt,
    gt,
    amp,
    amp_gt,
    operator,

    fn joins(self: Redirection, input: []const u8, i: usize) bool {
        return switch (input[i]) {
            '|' => self == .gt,
            '&' => self == .gt or self == .lt or (self == .none and lex.byteAfterContinuations(input, i + 1) == '>'),
            else => false,
        };
    }

    fn afterJoin(self: Redirection) Redirection {
        return if (self == .none) .amp else .operator;
    }

    fn takesGreaterThan(self: Redirection, ch: u8) bool {
        return ch == '>' and (self == .amp or self == .amp_gt or self == .lt);
    }

    fn after(self: Redirection, ch: u8) ?Redirection {
        return switch (ch) {
            '<' => switch (self) {
                .none => .lt,
                .lt => .lt_lt,
                .lt_lt => .operator,
                else => null,
            },
            '>' => switch (self) {
                .none => .gt,
                .amp => .amp_gt,
                .lt, .gt, .amp_gt => .operator,
                else => null,
            },
            '-' => if (self == .lt_lt) .operator else .none,
            ' ', '\t' => if (self == .none) .none else .operator,
            else => .none,
        };
    }
};

fn joinsLines(input: []const u8, i: usize) bool {
    return i + 1 < input.len and input[i] == '\\' and input[i + 1] == '\n';
}

pub const Token = struct {
    text: []const u8,
    start: usize,
    end: usize,
};

fn command_hides_base_token(token: []const u8) bool {
    return is_shell_command(token) or
        is_delegating_command(token) or
        is_privilege_prefix(token);
}

fn is_shell_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "sh") or
        std.mem.eql(u8, token, "bash") or
        std.mem.eql(u8, token, "zsh") or
        std.mem.eql(u8, token, "dash") or
        std.mem.eql(u8, token, "ksh") or
        std.mem.eql(u8, token, "csh") or
        std.mem.eql(u8, token, "tcsh") or
        std.mem.eql(u8, token, "fish") or
        std.mem.eql(u8, token, "cmd") or
        std.mem.eql(u8, token, "powershell") or
        std.mem.eql(u8, token, "pwsh");
}

fn is_delegating_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "env") or
        std.mem.eql(u8, token, "xargs") or
        std.mem.eql(u8, token, "nice") or
        std.mem.eql(u8, token, "stdbuf") or
        std.mem.eql(u8, token, "unbuffer") or
        std.mem.eql(u8, token, "nohup") or
        std.mem.eql(u8, token, "timeout") or
        std.mem.eql(u8, token, "time");
}

fn is_privilege_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "sudo") or
        std.mem.eql(u8, token, "doas") or
        std.mem.eql(u8, token, "su");
}

fn is_safe_env_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "env");
}

fn is_safe_priority_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "nice");
}

fn is_safe_stdio_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "stdbuf");
}

fn is_safe_passthrough_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "unbuffer") or
        std.mem.eql(u8, token, "nohup") or
        std.mem.eql(u8, token, "time");
}

fn is_safe_timeout_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "timeout");
}

pub fn base_command_token(command: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, command, '\n') != null) return null;

    var cursor: usize = 0;
    while (true) {
        const token = nextArgument(command, cursor, .word) orelse return null;
        if (token.text.len == 0) return null;
        if (is_env_assignment(token.text)) {
            if (!is_safe_env_assignment(token.text)) return null;
            cursor = token.end;
            continue;
        }

        if (command_hides_base_token(token.text)) return null;
        if (!is_accepted_command_identifier(token.text)) return null;
        return token.text;
    }
}

pub const RedirectDigits = enum { word, descriptor };

pub fn analysis_command_tail(command: []const u8) []const u8 {
    return analysisCommandTailAs(command, .word);
}

pub fn bashAnalysisCommandTail(command: []const u8) []const u8 {
    return analysisCommandTailAs(command, .descriptor);
}

fn analysisCommandTailAs(command: []const u8, digits: RedirectDigits) []const u8 {
    var original = command;
    var cursor = skip_whitespace(command, 0);
    var peeled = false;

    while (true) {
        const token = nextArgument(command, cursor, digits) orelse return original;
        if (token.text.len == 0) {
            if (token.start >= command.len) break;
            if (nextLineStart(command, token.start)) |line| {
                original = command[line..];
                cursor = skip_whitespace(command, line);
                peeled = false;
                continue;
            }
            return command[token.start..];
        }
        var name_buffer: [16]u8 = undefined;
        const name = joinedWord(token.text, &name_buffer);
        if (startsAssignment(command[token.start..])) {
            const assignment = command[token.start..token.end];
            if (!isSafeEnvArgument(assignment)) return original;
            cursor = programStart(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        if (is_safe_env_command(name)) {
            const env_arg = nextArgument(command, token.end, digits) orelse return original;
            if (!isSafeEnvArgument(env_arg.text)) return original;
            cursor = programStart(command, env_arg.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        if (is_safe_priority_prefix(name)) {
            cursor = skip_nice_args(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        if (is_safe_stdio_prefix(name)) {
            cursor = skip_stdbuf_args(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        if (is_safe_passthrough_prefix(name)) {
            cursor = programStart(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        if (is_safe_timeout_prefix(name)) {
            const duration = nextArgument(command, token.end, digits) orelse return original;
            if (!is_timeout_duration(duration.text)) return original;
            cursor = programStart(command, duration.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        return command[token.start..];
    }

    return if (peeled) command[cursor..] else original;
}

fn nextLineStart(command: []const u8, at: usize) ?usize {
    const newline = switch (command[at]) {
        '\n' => at,
        '#' => std.mem.findScalarPos(u8, command, at, '\n') orelse return null,
        else => return null,
    };
    return newline + 1;
}

pub fn terminal_exit_segment(command: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, command, whitespace);
    if (trimmed.len == 0) return null;
    if (opensHereDocument(command)) return null;

    var segment_start: usize = 0;
    var comment_start: ?usize = null;
    var last_segment: ?[]const u8 = null;
    var word_start = true;
    var line_start: usize = 0;
    var redirection: Redirection = .none;
    var i: usize = 0;
    while (i < command.len) {
        const ch = command[i];
        if (ch == '#' and (word_start or redirection != .none)) {
            if (redirection != .none) return null;
            comment_start = i;
            i = std.mem.findScalarPos(u8, command, i, '\n') orelse break;
            line_start = i;
            continue;
        }
        if (ch == '(' and !word_start and lex.opensPatternAfterWordAt(command[line_start..], i - line_start)) {
            if (redirection != .none) return null;
            i = shellTextEnd(command, i + 1, .pattern, 0) orelse return null;
            word_start = false;
            continue;
        }
        if (!joinsLines(command, i)) word_start = std.mem.findScalar(u8, lex.word_delimiters, ch) != null;
        const joined = (ch == '&' or ch == '|') and redirection.joins(command, i);
        if (!joined) switch (ch) {
            '&' => return null,
            '|' => {
                if (lex.byteAfterContinuations(command, i + 1) == '|') return null;
                if (redirection != .none) return null;
                last_segment = null;
                segment_start = i + 1;
            },
            ';', '\n' => {
                if (redirection != .none) return null;
                const ended = lex.trimCommand(command[segment_start .. comment_start orelse i]);
                if (ended.len > 0) last_segment = ended;
                comment_start = null;
                segment_start = i + 1;
            },
            '(', ')' => if (redirection != .none) return null,
            else => {},
        };
        if (ch == '\\') {
            if (i + 1 >= command.len) return null;
            if (!joinsLines(command, i)) redirection = .none;
            i += 2;
            continue;
        }
        const end = pieceEnd(command, i, .word, 0) orelse return null;
        redirection = if (end != i + 1)
            .none
        else if (joined)
            redirection.afterJoin()
        else
            (redirection.after(ch) orelse return null);
        i = end;
    }
    if (redirection != .none) return null;

    const segment = lex.trimCommand(command[segment_start .. comment_start orelse command.len]);
    return if (segment.len > 0) segment else last_segment;
}

fn skip_whitespace(input: []const u8, start: usize) usize {
    var cursor = start;
    while (cursor < input.len and is_whitespace(input[cursor])) : (cursor += 1) {}
    return cursor;
}

fn word_end(input: []const u8, start: usize) ?usize {
    return shellTextEnd(input, start, .word, 0);
}

pub fn commandWordEnd(input: []const u8, start: usize) ?usize {
    return shellTextEnd(input, start, .command_word, 0);
}

const ShellText = enum { word, command_word, double_quote, command, parameter, backquote, pattern };

const max_shell_nesting = 32;

fn shellTextEnd(input: []const u8, start: usize, text: ShellText, depth: usize) ?usize {
    if (depth > max_shell_nesting) return null;
    var parens: usize = 0;
    var word_start = true;
    var line_start: usize = 0;
    var redirection: Redirection = .none;
    var i = start;
    while (i < input.len) {
        const ch = input[i];
        var follows_word = false;
        if (text == .command) {
            if (ch == '#' and word_start) {
                i = std.mem.findScalarPos(u8, input, i, '\n') orelse return null;
                line_start = i;
                continue;
            }
            follows_word = !word_start;
            if (!joinsLines(input, i)) word_start = std.mem.findScalar(u8, lex.word_delimiters, ch) != null;
        }
        var joined = false;
        switch (text) {
            .word, .command_word => {
                if (text == .command_word and !redirection.takesGreaterThan(ch)) {
                    if (processSubstitutionOpen(input, i)) |open| {
                        i = shellTextEnd(input, open + 1, .command, depth + 1) orelse return null;
                        redirection = .none;
                        continue;
                    }
                }
                if (ch == '\n') return if (redirection == .none) i else null;
                if (ch == '#' and redirection != .none) return null;
                if (is_whitespace(ch) and redirection == .none) return i;
                if (ch == '(' and redirection == .none and lex.endBeforeContinuations(input, i) > start and
                    lex.opensPatternAfterWordAt(input[start..], i - start))
                {
                    i = shellTextEnd(input, i + 1, .pattern, depth + 1) orelse return null;
                    continue;
                }
                if (std.mem.findScalar(u8, control_operators, ch) != null) {
                    joined = redirection.joins(input, i);
                    if (!joined) return if (redirection == .none) i else null;
                }
            },
            .double_quote => if (ch == '"') return i + 1,
            .parameter => if (ch == '}') return i + 1,
            .backquote => if (ch == '`') return i + 1,
            .pattern => if (ch == ')') {
                if (parens == 0) return i + 1;
                parens -= 1;
            } else if (ch == '(') {
                parens += 1;
            },
            .command => if (ch == ')') {
                if (parens == 0) return i + 1;
                parens -= 1;
            } else if (ch == '(') {
                if (follows_word and lex.opensPatternAfterWordAt(input[line_start..], i - line_start)) {
                    i = shellTextEnd(input, i + 1, .pattern, depth + 1) orelse return null;
                    word_start = false;
                    continue;
                }
                parens += 1;
            } else if (processSubstitutionOpen(input, i)) |open| {
                i = shellTextEnd(input, open + 1, .command, depth + 1) orelse return null;
                word_start = false;
                continue;
            },
        }
        if (ch == '\\') {
            if (i + 1 >= input.len) return if (text == .command_word) i + 1 else null;
            if (!joinsLines(input, i)) redirection = .none;
            i += 2;
            continue;
        }
        if (text == .backquote) {
            i += 1;
            continue;
        }
        const end = pieceEnd(input, i, text, depth) orelse return null;
        if (text == .word or text == .command_word) redirection = if (end != i + 1)
            .none
        else if (joined)
            redirection.afterJoin()
        else
            (redirection.after(ch) orelse return null);
        i = end;
    }
    return if ((text == .word or text == .command_word) and redirection == .none) i else null;
}

fn processSubstitutionOpen(input: []const u8, i: usize) ?usize {
    if (i >= input.len or (input[i] != '<' and input[i] != '>')) return null;
    const open = lex.skipLineContinuations(input, i + 1);
    return if (open < input.len and input[open] == '(') open else null;
}

fn pieceEnd(input: []const u8, i: usize, text: ShellText, depth: usize) ?usize {
    const ch = input[i];
    if (ch == '\'' and text != .double_quote) {
        return (std.mem.findScalarPos(u8, input, i + 1, '\'') orelse return null) + 1;
    } else if (ch == '$') {
        const opener = lex.skipLineContinuations(input, i + 1);
        const next: u8 = if (opener < input.len) input[opener] else 0;
        if (next == '\'' and text != .double_quote) return ansiCQuoteEnd(input, opener + 1);
        if (next == '(') return shellTextEnd(input, opener + 1, .command, depth + 1);
        if (next == '{') return shellTextEnd(input, opener + 1, .parameter, depth + 1);
        return i + 1;
    } else if (ch == '`') {
        return shellTextEnd(input, i + 1, .backquote, depth + 1);
    } else if (ch == '"') {
        return shellTextEnd(input, i + 1, .double_quote, depth + 1);
    }
    return i + 1;
}

fn ansiCQuoteEnd(input: []const u8, start: usize) ?usize {
    var i = start;
    while (i < input.len) : (i += 1) {
        if (input[i] == '\\') {
            i += 1;
        } else if (input[i] == '\'') {
            return i + 1;
        }
    }
    return null;
}

fn is_env_assignment(token: []const u8) bool {
    const eq = std.mem.findScalar(u8, token, '=') orelse return false;
    if (eq == 0) return false;
    return is_env_name(token[0..eq]);
}

fn is_env_name(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!is_ascii_upper(name[0]) and name[0] != '_') return false;
    for (name[1..]) |ch| {
        if (!is_ascii_upper(ch) and !is_ascii_digit(ch) and ch != '_') return false;
    }
    return true;
}

fn is_safe_env_assignment(token: []const u8) bool {
    return lex.is_safe_env_assignment(token);
}

fn is_accepted_command_identifier(token: []const u8) bool {
    if (std.mem.eql(u8, token, "[")) return true;
    if (token.len == 0) return false;

    var saw_letter = false;
    var prev_hyphen = false;
    for (token, 0..) |ch, i| {
        if (is_ascii_lower(ch)) {
            saw_letter = true;
            prev_hyphen = false;
            continue;
        }
        if (is_ascii_digit(ch)) {
            prev_hyphen = false;
            continue;
        }
        if (ch == '-') {
            if (i == 0 or i + 1 == token.len or prev_hyphen) return false;
            prev_hyphen = true;
            continue;
        }
        return false;
    }
    return saw_letter and !prev_hyphen;
}

fn nextArgument(command: []const u8, start: usize, digits: RedirectDigits) ?struct { text: []const u8, start: usize, end: usize } {
    var cursor = start;
    while (true) {
        const at = skipArgumentBlanks(command, cursor);
        if (at >= command.len or command[at] == '\n' or command[at] == '#') return .{ .text = "", .start = at, .end = at };
        const end = word_end(command, at) orelse return null;
        if (end == at) return .{ .text = "", .start = at, .end = at };
        const word = command[at..end];
        if (opensHereDocument(word)) return null;
        const text = argumentPart(word, digits, .word);
        if (text.len > 0) return .{ .text = text, .start = at, .end = end };
        cursor = end;
    }
}

pub fn nextCommandArgument(command: []const u8, start: usize, digits: RedirectDigits) ?Token {
    var cursor = start;
    while (true) {
        const at = skipArgumentBlanks(command, cursor);
        if (at >= command.len or command[at] == '\n' or command[at] == '#') return null;
        const end = commandWordEnd(command, at) orelse return null;
        if (end == at) return null;
        const text = argumentPart(command[at..end], digits, .command_word);
        if (text.len > 0) return .{ .text = text, .start = at, .end = end };
        cursor = end;
    }
}

fn skipArgumentBlanks(command: []const u8, start: usize) usize {
    var at = start;
    while (at < command.len) {
        if (command[at] == ' ' or command[at] == '\t') {
            at += 1;
            continue;
        }
        const next = lex.skipLineContinuations(command, at);
        if (next == at) break;
        at = next;
    }
    return at;
}

fn argumentPart(word: []const u8, digits: RedirectDigits, text: ShellText) []const u8 {
    var i: usize = 0;
    while (i < word.len) {
        switch (word[i]) {
            '\\' => {
                i += 2;
                continue;
            },
            '(' => if (lex.endBeforeContinuations(word, i) > 0 and lex.opensPatternAfterWordAt(word, i)) {
                i = shellTextEnd(word, i + 1, .pattern, 1) orelse return word;
                continue;
            },
            '<', '>' => {
                if (text == .command_word) {
                    if (processSubstitutionOpen(word, i)) |open| {
                        i = shellTextEnd(word, open + 1, .command, 1) orelse return word;
                        continue;
                    }
                }
                return if (isRedirectionPrefix(word[0..i], digits)) "" else word[0..i];
            },
            '&' => if (lex.byteAfterContinuations(word, i + 1) == '>') return word[0..i],
            else => {},
        }
        i = pieceEnd(word, i, .word, 0) orelse return word;
    }
    return word;
}

pub fn opensHereDocument(command: []const u8) bool {
    var word_start = true;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) {
        const ch = command[i];
        if (ch == '\\') {
            if (!joinsLines(command, i)) word_start = false;
            i += 2;
            continue;
        }
        if (ch == '#' and word_start) {
            i = std.mem.findScalarPos(u8, command, i, '\n') orelse return false;
            line_start = i;
            continue;
        }
        if (ch == '<') {
            const second = lex.skipLineContinuations(command, i + 1);
            if (second < command.len and command[second] == '<') {
                const third = lex.skipLineContinuations(command, second + 1);
                if (third >= command.len or command[third] != '<') return true;
                i = third + 1;
                word_start = true;
                continue;
            }
        }
        if (processSubstitutionOpen(command, i)) |open| {
            i = shellTextEnd(command, open + 1, .command, 0) orelse return false;
            word_start = false;
            continue;
        }
        if (ch == '(' and !word_start and lex.opensPatternAfterWordAt(command[line_start..], i - line_start)) {
            i = shellTextEnd(command, i + 1, .pattern, 0) orelse return false;
            word_start = false;
            continue;
        }
        const end = pieceEnd(command, i, .word, 0) orelse return false;
        word_start = end == i + 1 and std.mem.findScalar(u8, lex.word_delimiters, ch) != null;
        i = end;
    }
    return false;
}

fn isRedirectionPrefix(text: []const u8, digits: RedirectDigits) bool {
    var bytes: JoinedBytes = .{ .text = text };
    const first = bytes.next() orelse return true;
    if (!is_ascii_digit(first)) return false;
    return switch (digits) {
        .word => bytes.next() == null,
        .descriptor => while (bytes.next()) |byte| {
            if (!is_ascii_digit(byte)) break false;
        } else true,
    };
}

const JoinedBytes = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *JoinedBytes) ?u8 {
        self.at = lex.skipLineContinuations(self.text, self.at);
        if (self.at >= self.text.len) return null;
        self.at += 1;
        return self.text[self.at - 1];
    }

    fn atEnd(self: *const JoinedBytes) bool {
        return lex.skipLineContinuations(self.text, self.at) >= self.text.len;
    }
};

pub fn joinedWord(text: []const u8, buffer: []u8) []const u8 {
    if (std.mem.findScalar(u8, text, '\\') == null) return text;
    var bytes: JoinedBytes = .{ .text = text };
    var len: usize = 0;
    while (bytes.next()) |byte| {
        if (len == buffer.len) return text;
        buffer[len] = byte;
        len += 1;
    }
    return buffer[0..len];
}

fn joinedEql(text: []const u8, want: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = text };
    for (want) |byte| {
        if ((bytes.next() orelse return false) != byte) return false;
    }
    return bytes.next() == null;
}

fn skip_nice_args(command: []const u8, start: usize, digits: RedirectDigits) ?usize {
    var cursor = start;
    const first = nextArgument(command, start, digits) orelse return null;
    if (joinedEql(first.text, "-n")) {
        const value = nextArgument(command, first.end, digits) orelse return null;
        if (value.text.len == 0) return if (value.end >= command.len) start else value.end;
        cursor = value.end;
    } else {
        var bytes: JoinedBytes = .{ .text = first.text };
        if (bytes.next() == '-') {
            if (bytes.next()) |second| {
                if (is_ascii_digit(second)) cursor = first.end;
            }
        }
    }
    return programStart(command, cursor, digits);
}

fn programStart(command: []const u8, cursor: usize, digits: RedirectDigits) ?usize {
    const program = nextArgument(command, cursor, digits) orelse return null;
    return if (program.text.len == 0 and program.start >= command.len) cursor else program.start;
}

fn isSafeEnvArgument(text: []const u8) bool {
    var assignment: [64]u8 = undefined;
    var len: usize = 0;
    var bytes: JoinedBytes = .{ .text = text };
    while (bytes.next()) |byte| {
        if (len == assignment.len) return false;
        assignment[len] = byte;
        len += 1;
        if (byte == '=') return is_env_assignment(assignment[0..len]) and is_safe_env_assignment(assignment[0..len]);
    }
    return false;
}

pub fn startsAssignment(text: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = text };
    const first = bytes.next() orelse return false;
    if (!is_ascii_upper(first) and first != '_') return false;
    while (bytes.next()) |byte| {
        if (byte == '=') return true;
        if (!is_ascii_upper(byte) and !is_ascii_digit(byte) and byte != '_') return false;
    }
    return false;
}

fn skip_stdbuf_args(command: []const u8, start: usize, digits: RedirectDigits) ?usize {
    var cursor = start;
    while (true) {
        const option = nextArgument(command, cursor, digits) orelse return null;
        if (option.text.len == 0) return if (option.start >= command.len) cursor else option.start;
        var bytes: JoinedBytes = .{ .text = option.text };
        if (bytes.next() != '-') return option.start;
        cursor = option.end;
        if (stdbufOptionTakesMode(option.text)) cursor = (nextArgument(command, cursor, digits) orelse return null).end;
    }
}

fn stdbufOptionTakesMode(option: []const u8) bool {
    for ([_][]const u8{ "-i", "-o", "-e", "--input", "--output", "--error" }) |name| {
        if (joinedEql(option, name)) return true;
    }
    return false;
}

fn is_timeout_duration(token: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = token };
    const first = bytes.next() orelse return false;
    if (!is_ascii_digit(first)) return false;
    var saw_dot = false;
    while (bytes.next()) |ch| {
        if (is_ascii_digit(ch)) continue;
        const last = bytes.atEnd();
        if (ch == '.' and !saw_dot and !last) {
            saw_dot = true;
            continue;
        }
        return last and (ch == 's' or ch == 'm' or ch == 'h' or ch == 'd');
    }
    return true;
}

fn is_ascii_lower(ch: u8) bool {
    return ch >= 'a' and ch <= 'z';
}

fn is_ascii_upper(ch: u8) bool {
    return ch >= 'A' and ch <= 'Z';
}

fn is_ascii_digit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}
