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

test "shell, delegating, and privilege commands hide the base command" {
    try std.testing.expect(command_hides_base_token("bash"));
    try std.testing.expect(command_hides_base_token("cmd"));
    try std.testing.expect(command_hides_base_token("env"));
    try std.testing.expect(command_hides_base_token("nice"));
    try std.testing.expect(command_hides_base_token("sudo"));
    try std.testing.expect(command_hides_base_token("doas"));
    try std.testing.expect(command_hides_base_token("su"));
    try std.testing.expect(!command_hides_base_token("grep"));
}

test "analysis command tail leaves bare command unchanged" {
    try std.testing.expectEqualStrings("grep foo bar.txt", analysis_command_tail("grep foo bar.txt"));
}

test "analysis command tail starts at first plain command token" {
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail("nice grep foo"));
}

test "known env prefix is transparent to command analysis" {
    try std.testing.expectEqualStrings("grep", base_command_token("NODE_ENV=prod grep foo").?);
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail("NODE_ENV=prod grep foo"));
}

test "unknown env prefix fails closed" {
    try std.testing.expect(base_command_token("MY_SECRET=x grep foo") == null);
    try std.testing.expectEqualStrings("MY_SECRET=x grep foo", analysis_command_tail("MY_SECRET=x grep foo"));
}

test "shell first word is not analyzed as base command" {
    try std.testing.expect(base_command_token("bash -c 'echo hi'") == null);
    try std.testing.expectEqualStrings("bash -c 'echo hi'", analysis_command_tail("bash -c 'echo hi'"));
}

test "priority adjustment prefix is transparent to policy analysis" {
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail("nice grep foo"));
}

test "timeout prefix advances past its duration argument" {
    try std.testing.expectEqualStrings("grep foo bar", analysis_command_tail("timeout 5 grep foo bar"));
}

test "env command is transparent only with a known assignment" {
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail("env NODE_ENV=prod grep foo"));
}

test "env command with flag fails closed" {
    try std.testing.expectEqualStrings("env -i grep foo", analysis_command_tail("env -i grep foo"));
}

test "env command with unknown assignment fails closed" {
    try std.testing.expectEqualStrings("env MY_SECRET=x grep foo", analysis_command_tail("env MY_SECRET=x grep foo"));
}

test "env command with bare command fails closed" {
    try std.testing.expectEqualStrings("env grep foo", analysis_command_tail("env grep foo"));
}

test "xargs remains the analysis command because stdin supplies arguments" {
    try std.testing.expectEqualStrings("xargs grep foo", analysis_command_tail("xargs grep foo"));
}

test "privilege prefixes remain anchored during generic analysis" {
    try std.testing.expectEqualStrings("sudo rm -rf /", analysis_command_tail("sudo rm -rf /"));
    try std.testing.expectEqualStrings("doas rm -rf /", analysis_command_tail("doas rm -rf /"));
    try std.testing.expectEqualStrings("su -c 'rm -rf /'", analysis_command_tail("su -c 'rm -rf /'"));
}

test "base command token returns normal command identifiers" {
    try std.testing.expectEqualStrings("python3", base_command_token("python3 file.py").?);
}

test "base command token rejects unknown env prefix" {
    try std.testing.expect(base_command_token("MY_SECRET=x grep foo") == null);
}

test "base command token rejects unsafe token shapes" {
    try std.testing.expect(base_command_token("-rf /tmp") == null);
    try std.testing.expect(base_command_token("./script") == null);
    try std.testing.expect(base_command_token("123") == null);
    try std.testing.expect(base_command_token("foo.bar") == null);
}

test "base command token accepts bracket alias only as symbolic token" {
    try std.testing.expectEqualStrings("[", base_command_token("[ -f foo ]").?);
    try std.testing.expect(base_command_token("] -f foo") == null);
}

test "empty input returns null or original slice" {
    try std.testing.expect(base_command_token(" \t ") == null);
    try std.testing.expectEqualStrings(" \t ", analysis_command_tail(" \t "));
}

test "multiline first word fails closed while analysis stays anchored" {
    try std.testing.expect(base_command_token("grep foo\nrm bar") == null);
    try std.testing.expectEqualStrings("grep foo\nrm bar", analysis_command_tail("grep foo\nrm bar"));
}

test "terminal segment returns command without operators" {
    try std.testing.expectEqualStrings("grep foo bar.txt", terminal_exit_segment("grep foo bar.txt").?);
}

test "terminal segment returns last pipe segment" {
    try std.testing.expectEqualStrings("grep changed", terminal_exit_segment("diff a b | grep changed").?);
}

test "terminal segment returns last sequence segment" {
    try std.testing.expectEqualStrings("grep foo bar.txt", terminal_exit_segment("ls -la; grep foo bar.txt").?);
}

test "terminal segment returns last newline segment" {
    try std.testing.expectEqualStrings("grep foo bar.txt", terminal_exit_segment("ls -la\ngrep foo bar.txt").?);
}

test "terminal segment handles mixed pipes and sequences" {
    try std.testing.expectEqualStrings("grep c", terminal_exit_segment("printf a | grep b; grep c").?);
}

test "terminal segment declines short circuit and background operators" {
    try std.testing.expect(terminal_exit_segment("grep foo bar && echo done") == null);
    try std.testing.expect(terminal_exit_segment("true & grep foo bar") == null);
}

test "terminal segment ignores quoted pipe and rejects unbalanced quote" {
    try std.testing.expectEqualStrings("grep 'foo|bar' baz", terminal_exit_segment("grep 'foo|bar' baz").?);
    try std.testing.expect(terminal_exit_segment("grep 'foo bar") == null);
}

test "terminal segment skips comments as the shell does" {
    try std.testing.expectEqualStrings("ls", terminal_exit_segment("ls # ; grep foo").?);
    try std.testing.expectEqualStrings("diff a b", terminal_exit_segment("diff a b # | grep x").?);
    try std.testing.expect(terminal_exit_segment("# grep foo") == null);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("ls # ; x\ngrep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo a#b; grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo \\#; grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo a\r#b; grep foo").?);
}

test "terminal segment reads substitutions and ANSI-C quotes as one word" {
    for ([_][]const u8{
        "grep $(echo a; echo b) file",
        "grep \"$(echo a; echo b)\" file",
        "grep `echo a; echo b` file",
        "grep ${X:-a;b} file",
        "grep $'it\\'s;x' file",
    }) |command| {
        try std.testing.expectEqualStrings(command, terminal_exit_segment(command).?);
    }
    try std.testing.expect(terminal_exit_segment("grep $(echo a; b") == null);
}

test "a pattern's or glob qualifier's ( reads to its ), so a # in it or right after it starts no comment" {
    for ([_][]const u8{
        "echo @(a|b)#2; grep foo",
        "echo @(#a|b); grep foo",
        "echo test(N)#2; grep foo",
        "echo @( )#2; grep foo",
        "echo @(a|*(b))#2; grep foo",
        "echo @\\\n(a|b)#2; grep foo",
        "echo $(printf %s @(a|b)#2 | wc -c)\ngrep foo",
        "echo $(printf %s @(#a|b) | wc -c)\ngrep foo",
    }) |command| {
        std.testing.expectEqualStrings("grep foo", terminal_exit_segment(command) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("a=(1 2)", terminal_exit_segment("a=(1 2) #; grep foo").?);
    try std.testing.expectEqualStrings("f()", terminal_exit_segment("f()# ; grep foo").?);
    try std.testing.expect(terminal_exit_segment("echo @(a|b; grep foo") == null);
    const command = "CI=$(printf %s @(a|b)#2 | wc -c) rm";
    try std.testing.expectEqual(@as(?usize, std.mem.find(u8, command, " rm")), word_end(command, 0));
    try std.testing.expect(opensHereDocument("echo @(a|b)#2 <<EOF\nrm -rf /tmp/x\nEOF"));
    try std.testing.expect(opensHereDocument("echo test(N)#2 <<EOF\nhi\nEOF"));
}

test "a ( on the line after a comment that ends in \\ opens a subshell or an array, as before" {
    try std.testing.expectEqualStrings("(echo hi)", terminal_exit_segment("# note\\\n(echo hi)# ; grep foo").?);
    try std.testing.expect(opensHereDocument("# note\\\n(cat <<EOF\nhello\nEOF\n)"));
    try std.testing.expect(!opensHereDocument("# note\\\n(echo hi)# <<EOF\nhello\nEOF"));
    for ([_][]const u8{ "CI=$(\n# note\\\n(echo # )\n)) rm", "CI=$(\n# note!\\\na=(1 # )\n)) rm" }) |command| {
        std.testing.expectEqual(@as(?usize, std.mem.find(u8, command, " rm")), word_end(command, 0)) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a glob qualifier after a quoted blank, a $( ), or another qualifier reads to its )" {
    for ([_][]const u8{
        "echo /tmp\\ (N)#2; grep foo",
        "echo $(echo /tmp)(N)#2; grep foo",
        "echo /tmp(N)(.)#2; grep foo",
        "echo $(printf %s /tmp(N)(.)#2 | wc -c)\ngrep foo",
        "echo $(printf %s $(echo /tmp)(N)#2 | wc -c)\ngrep foo",
        "echo $(printf %s /tmp\\ (N)#2 | wc -c)\ngrep foo",
    }) |command| {
        std.testing.expectEqualStrings("grep foo", terminal_exit_segment(command) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expect(opensHereDocument("echo /tmp(N)(.)#2 <<EOF\nhi\nEOF"));
    try std.testing.expect(opensHereDocument("echo $(echo /tmp)(N)#2 <<EOF\nhi\nEOF"));
    try std.testing.expect(opensHereDocument("echo /tmp\\ (N)#2 <<EOF\nhi\nEOF"));
}

test "a pattern's ( in a word reads to its ), so the word and the program after it stay whole" {
    for ([_][]const u8{
        "CI=@(a|b) rm -rf /tmp/x",
        "CI=@(a|b)#2 rm -rf /tmp/x",
        "CI=test(N) rm -rf /tmp/x",
        "env CI=@(a|b) rm -rf /tmp/x",
        "CI=1 >out_@(a|b) rm -rf /tmp/x",
        "CI=@(a;b) rm -rf /tmp/x",
        "CI=@(a|b>out) rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    try std.testing.expectEqualStrings("grep", base_command_token("CI=@(a|b) grep foo").?);
    try std.testing.expectEqual(@as(?usize, "echo test(N)#2".len), commandWordEnd("echo test(N)#2", "echo ".len));
    try std.testing.expectEqual(@as(?usize, 1), word_end("f() { :; }", 0));
    try std.testing.expectEqual(@as(?usize, 2), word_end("a=(1 2)", 0));
    try std.testing.expectEqual(@as(?usize, 0), word_end("(cd x)", 0));
}

test "a redirection's target name=( ) is a pattern, also after a blank, so the program after it stays whole" {
    for ([_][]const u8{
        "CI=1 > a=(a|b) rm -rf /tmp/x",
        "CI=a> b=(a|b) rm -rf /tmp/x",
        "CI=1 >> a=(a|b) rm -rf /tmp/x",
        "CI=1 >| a=(a|b) rm -rf /tmp/x",
        "CI=1 >|a=(a|b) rm -rf /tmp/x",
        "CI=1 >&a=(a|b) rm -rf /tmp/x",
        "CI=1 >\\\n a=(a|b) rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    try std.testing.expectEqualStrings("grep", base_command_token("CI=1 > a=(a|b) grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo hi > a=(x)#2; grep foo").?);
    try std.testing.expect(opensHereDocument("echo hi > a=(x)# <<EOF\nbody\nEOF"));
    try std.testing.expectEqual(@as(?usize, "true; a=".len), word_end("true; a=(1 2)", "true; ".len));
}

test "an array after a here-string's - keeps its comment, so the command after it is read" {
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("<<<- a=(1 # '\n); grep foo") orelse "null");
    try std.testing.expect(opensHereDocument("<<<- a=(1 # '\n) <<EOF\nbody\nEOF"));
}

test "a comment's last \\ leaves the subshell on the next line whole" {
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("# x\\\n(echo 1 # don't\n); grep foo").?);
    try std.testing.expect(opensHereDocument("# x\\\n(cat <<EOF\nhello\nEOF\n)"));
}

test "terminal segment keeps the last command before trailing comments and blank lines" {
    for ([_][]const u8{ "diff a b\n# note", "diff a b # note\n", "diff a b;", "diff a b\n\n", "diff a b; # note" }) |command| {
        try std.testing.expectEqualStrings("diff a b", terminal_exit_segment(command).?);
    }
    try std.testing.expect(terminal_exit_segment("diff a b |") == null);
    try std.testing.expect(terminal_exit_segment("diff a b |\n# note") == null);
}

test "terminal segment refuses a command that ends in a backslash" {
    try std.testing.expect(terminal_exit_segment("grep foo bar\\") == null);
}

test "terminal segment keeps an escaped blank at its end in its last word" {
    for ([_][2][]const u8{
        .{ "printf x\\ ", "printf x\\ " },
        .{ "printf x\\ ; ", "printf x\\ " },
        .{ "printf x\\\t", "printf x\\\t" },
        .{ "printf x\\   ", "printf x\\ " },
        .{ "ls; printf x\\\\\\ ", "printf x\\\\\\ " },
        .{ "printf x\\\\ ", "printf x\\\\" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], terminal_exit_segment(case[0]).?);
    }
}

test "terminal segment reads a line of only a line continuation as blank" {
    for ([_][]const u8{
        "diff a b\n\\\n# note",
        "diff a b\n\\\n",
        "diff a b;\\\n# note",
        "diff a b \\\n",
        "diff a b \\\n# note",
    }) |command| {
        try std.testing.expectEqualStrings("diff a b", terminal_exit_segment(command).?);
    }
    for ([_][]const u8{ "diff a b | \\\n", "diff a b | \\\n# note", "\\\n", " \\\n\\\n " }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
    try std.testing.expectEqualStrings("diff a \\\n b", terminal_exit_segment("diff a \\\n b").?);
    try std.testing.expectEqualStrings("echo a\\\\", terminal_exit_segment("echo a\\\\\n").?);
}

test "terminal segment reads a short circuit split by a line continuation" {
    try std.testing.expect(terminal_exit_segment("false |\\\n| grep foo") == null);
    try std.testing.expect(terminal_exit_segment("false |\\\n\\\n| grep foo") == null);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("false |\\\n grep foo").?);
}

test "terminal segment reads the & or | of a redirection as part of the command" {
    for ([_][]const u8{
        "ls >| grep",
        "ls >\\\n| grep",
        "grep foo bar 2>&1",
        "grep foo bar &>out",
        "diff a b <&0",
    }) |command| {
        try std.testing.expectEqualStrings(command, terminal_exit_segment(command).?);
    }
    try std.testing.expectEqualStrings("grep", terminal_exit_segment("ls \\>| grep").?);
    try std.testing.expectEqualStrings("wc -l", terminal_exit_segment("grep foo 2>&1 | wc -l").?);
    try std.testing.expect(terminal_exit_segment("grep foo 2>&1 && echo done") == null);
}

test "a # right after a process substitution in a $( ) is part of the word" {
    for ([_][]const u8{
        "echo $(printf %s <(echo 1)#2 | wc -c)\nls -la",
        "echo $(printf %s >(cat >/dev/null)#2 | wc -c)\nls -la",
        "echo $(cat <(echo 'a)')#2)\nls -la",
        "echo $(cat <(echo $(echo 1)#2)#3)\nls -la",
        "echo $(printf %s <(echo 1)\\\n#2 | wc -c)\nls -la",
        "echo $(printf %s <\\\n(echo 1)#2 | wc -c)\nls -la",
        "echo $(printf %s >\\\n(cat >/dev/null)#2 | wc -c)\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("ls -la", terminal_exit_segment(command) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=$(cat <(echo 1)#2) rm -rf /tmp/x"));
    try std.testing.expect(terminal_exit_segment("echo $(cat <(echo 1) #2)\nls -la") == null);
    try std.testing.expect(terminal_exit_segment("echo $( (echo 1)#2)\nls -la") == null);
    try std.testing.expect(terminal_exit_segment("cat <(echo 1\nls -la") == null);
    try std.testing.expect(terminal_exit_segment("echo $(cat >(cat\nls -la)") == null);
}

test "a here-document after a process substitution opens, and a # right after one starts no comment" {
    try std.testing.expect(opensHereDocument("cat <(echo 1)#2 <<EOF\nx\nEOF"));
    try std.testing.expect(opensHereDocument("cat >(cat)#2 <<EOF\nx\nEOF"));
    try std.testing.expect(opensHereDocument("diff <(sort a) <(sort b) <<EOF\nx\nEOF"));
    try std.testing.expect(!opensHereDocument("cat <(echo 1) #2 <<EOF"));
    try std.testing.expect(opensHereDocument("cat <(echo \"'\")#2 <<EOF\nx\nEOF"));
    try std.testing.expect(opensHereDocument("cat <\\\n(echo 1)#2 <<EOF\nx\nEOF"));
    try std.testing.expect(opensHereDocument("cat >\\\n(cat)#2 <<EOF\nx\nEOF"));
    try std.testing.expect(!opensHereDocument("cat <(echo 1 <<EOF\nx\nEOF"));
    try std.testing.expect(!opensHereDocument("cat >(cat <<EOF\nx\nEOF"));
}

test "a backslash before a newline joins the start of a substitution" {
    const command = "ls $\\\n(echo a; grep foo)";
    try std.testing.expectEqualStrings(command, terminal_exit_segment(command).?);
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=$\\\n(echo a b) rm -rf /tmp/x"));
}

test "assignment values with quotes or escapes stay one word" {
    for ([_][]const u8{
        "CI='x ls' rm -rf .",
        "CI=\"x ls\" rm -rf .",
        "CI=x\\ ls rm -rf .",
        "CI=$(echo x ls) rm -rf .",
        "CI=${X:-x ls} rm -rf .",
        "CI=`echo x ls` rm -rf .",
    }) |command| {
        try std.testing.expectEqualStrings("rm", base_command_token(command).?);
        try std.testing.expectEqualStrings("rm -rf .", analysis_command_tail(command));
    }
    try std.testing.expectEqualStrings("rm -rf .", analysis_command_tail("env CI=x\\ ls rm -rf ."));
    try std.testing.expect(base_command_token("CI=\\ [") == null);
    try std.testing.expect(base_command_token("CI='x ls rm") == null);
    try std.testing.expectEqualStrings("CI='x ls rm", analysis_command_tail("CI='x ls rm"));
}

test "word end reads quotes and escapes as the shell does" {
    try std.testing.expectEqual(@as(?usize, 8), word_end("CI='x y' z", 0));
    try std.testing.expectEqual(@as(?usize, 8), word_end("CI=\"x y\" z", 0));
    try std.testing.expectEqual(@as(?usize, 7), word_end("CI=x\\ y z", 0));
    try std.testing.expectEqual(@as(?usize, 4), word_end("CI=1", 0));
    try std.testing.expect(word_end("CI='x", 0) == null);
    try std.testing.expect(word_end("CI=x\\", 0) == null);
}

test "word end reads substitutions as the shell does" {
    try std.testing.expectEqual(@as(?usize, 13), word_end("X=$(date +%s) rm", 0));
    try std.testing.expectEqual(@as(?usize, 11), word_end("X=${A:-a b} rm", 0));
    try std.testing.expectEqual(@as(?usize, 12), word_end("X=`date +%s` rm", 0));
    try std.testing.expectEqual(@as(?usize, 17), word_end("X=\"$(echo \"a b\")\" rm", 0));
    try std.testing.expectEqual(@as(?usize, 12), word_end("X=$((1 + 2)) rm", 0));
    try std.testing.expectEqual(@as(?usize, 13), word_end("X=$(echo ')') rm", 0));
    try std.testing.expectEqual(@as(?usize, 15), word_end("X=$(echo `a b`) rm", 0));
    try std.testing.expectEqual(@as(?usize, 10), word_end("X=$'a\\' b' rm", 0));
    try std.testing.expectEqual(@as(?usize, 6), word_end("X=\"'a\" b'", 0));
    for ([_][]const u8{ "X=$(echo a", "X=`a b", "X=${a b", "X=\"$(\"", "X=$'a\\' b" }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
    }
}

test "word end skips comments inside $(...) as the shell does" {
    const multiline = "CI=$(echo a\n# 1) step\necho b) grep foo";
    try std.testing.expectEqual(@as(?usize, std.mem.find(u8, multiline, " grep").?), word_end(multiline, 0));
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail(multiline));
    try std.testing.expect(base_command_token(multiline) == null);
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(a;# 1) x\nb) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a#b) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo '#)') ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a \\\n# 1)\nb) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a\\\n#b) ls"));
    try std.testing.expect(word_end("CI=$(echo # x) ls", 0) == null);
    try std.testing.expectEqualStrings("CI=$(echo # x) ls", analysis_command_tail("CI=$(echo # x) ls"));
}

test "word end reads a carriage return inside $(...) as part of a word" {
    const single = "CI=$(echo a\r# ) rm -rf /tmp/x";
    try std.testing.expectEqual(@as(?usize, std.mem.find(u8, single, " rm").?), word_end(single, 0));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail(single));
    try std.testing.expectEqualStrings("rm -rf /tmp/x\n) ls", analysis_command_tail("CI=$(echo a\r# ) rm -rf /tmp/x\n) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a\r\n# 1)\nb) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a \\\r\n# 1)\nb) ls"));
}

test "a carriage return stays inside a top-level shell word" {
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=a\r#b rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=$(echo a)\r#b rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("\r#x; rm -rf /tmp/x", analysis_command_tail("\r#x; rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("-rf /tmp/x", analysis_command_tail("CI=x\rrm -rf /tmp/x"));
    try std.testing.expect(base_command_token("CI=1\rls") == null);
}

test "a command's word holds a process substitution anywhere and a backslash at the very end" {
    try std.testing.expectEqual(@as(?usize, 12), commandWordEnd("a<(echo 1)#2 b", 0));
    try std.testing.expectEqual(@as(?usize, 15), commandWordEnd("--prompt=<(pwd) x", 0));
    try std.testing.expectEqual(@as(?usize, 8), commandWordEnd("> >(cat) x", 0));
    try std.testing.expectEqual(@as(?usize, 11), commandWordEnd("< <(echo 1) x", 0));
    try std.testing.expectEqual(@as(?usize, 3), commandWordEnd("x \\", 2));
    try std.testing.expectEqual(@as(?usize, 11), commandWordEnd("&>/dev/null x", 0));
    try std.testing.expectEqual(@as(?usize, 3), commandWordEnd("> \\", 0));
    try std.testing.expectEqual(@as(?usize, 2), commandWordEnd(">\\", 0));
    try std.testing.expectEqual(@as(?usize, 4), commandWordEnd("&> \\", 0));
    try std.testing.expectEqual(@as(?usize, 4), commandWordEnd("2>>\\", 0));
    try std.testing.expectEqual(@as(?usize, 11), commandWordEnd("&><(echo 1) x", 0));
    try std.testing.expectEqual(@as(?usize, 12), commandWordEnd("&>><(echo 1) x", 0));
    try std.testing.expectEqual(@as(?usize, 8), commandWordEnd(">>>(cat) x", 0));
    try std.testing.expectEqual(@as(?usize, 9), commandWordEnd("&> >(cat) x", 0));
    try std.testing.expectEqual(@as(?usize, 7), commandWordEnd(">>(cat) x", 0));
    try std.testing.expectEqual(@as(?usize, null), commandWordEnd("<(echo", 0));
    try std.testing.expectEqual(@as(?usize, null), commandWordEnd(">\nx", 0));
    for ([_][]const u8{ "&>(cat) x", "&>>(cat) x", "<>(cat) x", "&>(echo 1\n) x", "&\\\n>(cat) x", "<\\\n>(cat) x" }) |word| {
        std.testing.expectEqual(@as(?usize, null), commandWordEnd(word, 0)) catch |err| {
            std.debug.print("word: {s}\n", .{word});
            return err;
        };
    }
    try std.testing.expectEqual(@as(?usize, null), word_end("CI=a<(echo x); rm -rf /tmp/x", 0));
    try std.testing.expectEqual(@as(?usize, null), word_end("x \\", 2));
}

test "a skipped word ends at an unquoted control operator" {
    for ([_][2][]const u8{
        .{ "CI=a;rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "CI=a\r;rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "CI=a\r&&rm -rf /tmp/x", "&&rm -rf /tmp/x" },
        .{ "CI=a\r|rm -rf /tmp/x", "|rm -rf /tmp/x" },
        .{ "env CI=a\r;rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "nice -n 5\r;rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "stdbuf -oL\r;rm -rf /tmp/x", ";rm -rf /tmp/x" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], analysis_command_tail(case[0]));
    }
    try std.testing.expectEqual(@as(?usize, 4), word_end("CI=a;rm", 0));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI='a;b' rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=a\\;b rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=a>out rm -rf /tmp/x"));
}

test "the & or | of a redirection stays in a skipped word" {
    for ([_][]const u8{
        "CI=a>&2 rm -rf /tmp/x",
        "CI=a<&0 rm -rf /tmp/x",
        "CI=a>&- rm -rf /tmp/x",
        "CI=a>|out rm -rf /tmp/x",
        "CI=a&>out rm -rf /tmp/x",
        "CI=a&>>out rm -rf /tmp/x",
        "env CI=a>&2 rm -rf /tmp/x",
        "nice -5>&2 rm -rf /tmp/x",
        "stdbuf -oL>&2 rm -rf /tmp/x",
        "stdbuf -oL>|out rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail(command));
    }
    try std.testing.expectEqualStrings("grep", base_command_token("CI=a>&2 grep foo").?);
    try std.testing.expectEqualStrings("grep", base_command_token("CI=a>|out grep foo").?);
    try std.testing.expectEqualStrings("&rm -rf /tmp/x", analysis_command_tail("CI=a\\>&rm -rf /tmp/x"));
}

test "a control operator next to a redirection still ends a skipped word" {
    for ([_][]const u8{ "CI=a;>out grep foo", "CI=a)>out rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqual(@as(?usize, 4), word_end(command, 0));
    }
    for ([_][]const u8{
        "CI=a(>out rm -rf /tmp/x",
        "CI=a>; rm -rf /tmp/x",
        "CI=a<; rm -rf /tmp/x",
        "CI=a>\\\n; rm -rf /tmp/x",
        "CI=a>( grep foo",
        "CI=a<(echo x); rm -rf /tmp/x",
        "CI=a>) grep foo",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    try std.testing.expectEqual(@as(?usize, 6), word_end("CI=a\\>;rm", 0));
}

test "a two-byte redirection with no target has no clean word end" {
    for ([_][]const u8{
        "CI=a>&; rm -rf /tmp/x",
        "CI=a<&; rm -rf /tmp/x",
        "CI=a>|; rm -rf /tmp/x",
        "CI=a>&& rm -rf /tmp/x",
        "CI=a>|| rm -rf /tmp/x",
        "CI=a>&| rm -rf /tmp/x",
        "CI=a<&| rm -rf /tmp/x",
        "CI=a>|& rm -rf /tmp/x",
        "CI=a>&\\\n; rm -rf /tmp/x",
        "CI=a>\\\n&; rm -rf /tmp/x",
        "CI=a>&&>out rm -rf /tmp/x",
        "CI=a&>; rm -rf /tmp/x",
        "CI=a>>; rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    try std.testing.expectEqual(@as(?usize, 7), word_end("CI=a>&2;rm", 0));
    try std.testing.expectEqual(@as(?usize, 9), word_end("CI=a&>out;rm", 0));
}

test "terminal segment gives up at a redirection that waits for its target" {
    for ([_][]const u8{
        "diff a b >; grep foo",
        "diff a b >&; grep foo",
        "diff a b <&; grep foo",
        "diff a b >|; grep foo",
        "diff a b >&| grep foo",
        "diff a b >\n grep foo",
    }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("diff a b >&2; grep foo").?);
}

test "terminal segment reads a pipe at the end of a line" {
    for ([_][]const u8{ "diff a b |\ngrep foo", "diff a b |\n  grep foo", "diff a b |\\\n\ngrep foo" }) |command| {
        try std.testing.expectEqualStrings("grep foo", terminal_exit_segment(command).?);
    }
}

test "a redirection that waits for its target at a newline has no clean word end" {
    for ([_][]const u8{ "CI=a>&\nrm -rf /tmp/x", "CI=a>\nrm -rf /tmp/x", "CI=a>\n grep foo" }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
}

test "terminal segment gives up at a redirection with no target before the end, a comment, or a parenthesis" {
    for ([_][]const u8{
        "grep foo >",
        "grep foo >&",
        "diff a b ># comment\ngrep foo",
        "diff a b >&# comment\ngrep foo",
        "diff a b >); grep foo",
        "diff a b >&); grep foo",
        "diff a b <&); grep foo",
        "diff a b >&(; grep foo",
    }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
}

test "a redirection operator joins only the bytes the shell joins" {
    for ([_][]const u8{
        "CI=a>&>out rm -rf /tmp/x",
        "CI=a>>>out rm -rf /tmp/x",
        "CI=a><out rm -rf /tmp/x",
        "CI=a<&>out rm -rf /tmp/x",
        "CI=a>|>out rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
    }
    try std.testing.expect(terminal_exit_segment("diff a b >&>out; grep foo") == null);
    for ([_][]const u8{ "CI=a<<EOF rm", "CI=a<<<w rm", "CI=a<>f rm", "CI=a>>f rm", "CI=a&>>f rm" }) |command| {
        try std.testing.expectEqual(std.mem.findScalar(u8, command, ' '), word_end(command, 0));
    }
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("cat <<<word; grep foo").?);
    try std.testing.expectEqualStrings("grep foo <>f", terminal_exit_segment("grep foo <>f").?);
}

test "a skipped word with a redirection that a comment or the end leaves without a target has no clean word end" {
    for ([_][]const u8{
        "CI=a>#note\nrm -rf /tmp/x",
        "CI=a>&#note\nrm -rf /tmp/x",
        "CI=a>#note rm -rf /tmp/x",
        "CI=a>\\\n#note\nrm -rf /tmp/x",
        "CI=a>",
        "CI=a>&",
        "CI=a<<",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    for ([_][]const u8{ "CI=a>\\#note rm", "CI=a>\"#note\" rm", "CI=a#b>out rm" }) |command| {
        try std.testing.expectEqual(std.mem.findScalar(u8, command, ' '), word_end(command, 0));
    }
}

test "<<- is one redirection operator that waits for its here-document word" {
    for ([_][]const u8{ "CI=a<<-; rm -rf /tmp/x", "CI=a<<-\nrm -rf /tmp/x", "CI=a<<->out rm -rf /tmp/x", "CI=a<<-" }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
    }
    for ([_][]const u8{
        "diff a b <<-; grep foo",
        "grep foo <<-",
        "diff a b <<-# note\ngrep foo",
        "diff a b <<-); grep foo",
    }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
    for ([_][]const u8{ "CI=a<<-EOF rm", "CI=a<-x rm", "CI=a<<<- rm" }) |command| {
        try std.testing.expectEqual(std.mem.findScalar(u8, command, ' '), word_end(command, 0));
    }
}

test "nice and stdbuf read the arguments they get, and a redirection is none of them" {
    for ([_][2][]const u8{
        .{ "nice -n > out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n < /dev/null rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n 2> out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n 5> out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n 2>& 1 rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n &> out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n> out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "stdbuf -o> out rm -rf /tmp/x", "/tmp/x" },
        .{ "stdbuf -o > out rm -rf /tmp/x", "/tmp/x" },
    }) |case| {
        std.testing.expectEqualStrings(case[1], analysis_command_tail(case[0])) catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    for ([_][]const u8{
        "nice -n > out 5 rm -rf /tmp/x",
        "nice -5> out rm -rf /tmp/x",
        "nice -n 5 rm -rf /tmp/x",
        "nice -n '5' rm -rf /tmp/x",
        "stdbuf -o L rm -rf /tmp/x",
        "stdbuf -oL > out rm -rf /tmp/x",
        "stdbuf -o > out L rm -rf /tmp/x",
        "stdbuf --output=L -e 0 rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail(command)) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n '>' rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n \\> rm -rf /tmp/x"));
}

test "two or more digits before a redirection are an argument, as dash reads them" {
    for ([_][]const u8{
        "nice -n 10>/dev/null rm -rf /tmp/x",
        "nice -n 10</dev/null rm -rf /tmp/x",
        "nice -n 01>/dev/null rm -rf /tmp/x",
        "stdbuf -o 10>/dev/null rm -rf /tmp/x",
        "timeout 10>/dev/null rm -rf /tmp/x",
        "nice -n 1\\\n0>/dev/null rm -rf /tmp/x",
        "stdbuf -o 1\\\n0>/dev/null rm -rf /tmp/x",
        "timeout 1\\\n0>/dev/null rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail(command)) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("-rf /tmp/x", analysis_command_tail("nice -n 2>/dev/null rm -rf /tmp/x"));
}

test "bash reads two or more digits before a redirection as a file descriptor" {
    for ([_][]const u8{
        "nice -n 5 10>/dev/null rm -rf /tmp/x",
        "nice 10>/dev/null rm -rf /tmp/x",
        "nice 10>/dev/null -n 5 rm -rf /tmp/x",
        "nice -n 10>/dev/null 5 rm -rf /tmp/x",
        "stdbuf -oL 10>/dev/null rm -rf /tmp/x",
        "stdbuf -o 10>/dev/null L rm -rf /tmp/x",
        "timeout 10>/dev/null 5 rm -rf /tmp/x",
        "env 10>/dev/null CI=1 rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("rm -rf /tmp/x", std.mem.trimStart(u8, bashAnalysisCommandTail(command), " ")) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("-rf /tmp/x", bashAnalysisCommandTail("nice -n 2>/dev/null rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", bashAnalysisCommandTail("nice -n 2>/dev/null 5 rm -rf /tmp/x"));
}

test "env's assignment and timeout's duration take the redirections after them, and env's name joins its lines" {
    for ([_][]const u8{
        "env CI=1 >/dev/null rm -rf /tmp/x",
        "env CI=1 2>&1 rm -rf /tmp/x",
        "env CI=1 >/dev/null 2>&1 rm -rf /tmp/x",
        "env CI=1 > out NODE_ENV=test rm -rf /tmp/x",
        "timeout 5 >/dev/null rm -rf /tmp/x",
        "timeout 5 2>/dev/null rm -rf /tmp/x",
        "timeout 5 < /dev/null rm -rf /tmp/x",
        "env C\\\nI=1 rm -rf /tmp/x",
        "env NODE\\\n_ENV=test > out rm -rf /tmp/x",
        "CI=$(echo 1) env C\\\nI=1 rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    for ([_][]const u8{
        "env CI=1 10>/dev/null rm -rf /tmp/x",
        "timeout 5 10>/dev/null rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("rm -rf /tmp/x", bashAnalysisCommandTail(command));
        try std.testing.expectEqualStrings("10>/dev/null rm -rf /tmp/x", analysis_command_tail(command));
    }
    for ([_][]const u8{
        "env MY_\\\nSECRET=1 rm -rf /tmp/x",
        "env C\\=1 rm -rf /tmp/x",
        "env \\\n=1 rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("env CI=1 >/dev/null\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings(";rm -rf /tmp/x", analysis_command_tail("timeout 5 >/dev/null;rm -rf /tmp/x"));
}

test "an assignment and nohup, time, or unbuffer take the redirections after them, and an assignment's name joins its lines" {
    for ([_][]const u8{
        "nohup >/dev/null rm -rf /tmp/x",
        "time >/dev/null rm -rf /tmp/x",
        "unbuffer 2>&1 rm -rf /tmp/x",
        "nohup > out 2>&1 rm -rf /tmp/x",
        "CI=1 >/dev/null rm -rf /tmp/x",
        "CI=1 2>&1 rm -rf /tmp/x",
        "CI=1 > out NODE_ENV=test rm -rf /tmp/x",
        "env CI=1 NODE_ENV=test >/dev/null rm -rf /tmp/x",
        "NODE\\\n_ENV=test > out rm -rf /tmp/x",
        "CI=$(echo 1) NODE\\\n_ENV=test rm -rf /tmp/x",
        "CI=1 nohup >/dev/null rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    for ([_][]const u8{
        "nohup 10>/dev/null rm -rf /tmp/x",
        "CI=1 10>/dev/null rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("rm -rf /tmp/x", bashAnalysisCommandTail(command));
        try std.testing.expectEqualStrings("10>/dev/null rm -rf /tmp/x", analysis_command_tail(command));
    }
    for ([_][]const u8{
        "MY_\\\nSECRET=1 > out rm -rf /tmp/x",
        "C\\=1 rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    try std.testing.expectEqualStrings(";rm -rf /tmp/x", analysis_command_tail("nohup >/dev/null;rm -rf /tmp/x"));
    try std.testing.expectEqualStrings(";rm -rf /tmp/x", analysis_command_tail("CI=1 >/dev/null;rm -rf /tmp/x"));
}

test "a prefix's word is read past the redirections before and in it, and its name joins its lines" {
    for ([_][]const u8{
        "nohup>/dev/null rm -rf /tmp/x",
        "time>/dev/null rm -rf /tmp/x",
        ">/dev/null nohup rm -rf /tmp/x",
        "2>&1 nice -n 5 rm -rf /tmp/x",
        "env>/dev/null CI=1 rm -rf /tmp/x",
        "timeout>/dev/null 5 rm -rf /tmp/x",
        "CI=$(echo 1) no\\\nhup >/dev/null rm -rf /tmp/x",
        "ni\\\nce -n 5 rm -rf /tmp/x",
        ">/dev/null rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    const heredoc = "<<EOF nohup rm -rf /tmp/x\nhi\nEOF";
    try std.testing.expectEqualStrings(heredoc, analysis_command_tail(heredoc));
    try std.testing.expectEqualStrings("grep", base_command_token("CI=1 >/dev/null grep foo").?);
    try std.testing.expectEqualStrings("grep", base_command_token("CI=1 2>&1 grep foo").?);
}

test "the tail reads the prefixes of the next line from its start" {
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=1\nnice rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n > out\nstdbuf -oL rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n > out\nnice -n > out2\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings("MY_SECRET=1 rm -rf /tmp/x", analysis_command_tail("CI=1\nMY_SECRET=1 rm -rf /tmp/x"));
    const heredoc = "CI=1<<EOF\nrm -rf /tmp/x\nEOF";
    try std.testing.expectEqualStrings(heredoc, analysis_command_tail(heredoc));
}

test "a line with no program, as one of redirections or one that a comment ends, leaves the tail to the next line" {
    for ([_][]const u8{
        ">/dev/null\nnohup rm -rf /tmp/x",
        "2>&1 </dev/null\nnice -n 5 rm -rf /tmp/x",
        ">/dev/null\nCI=1 nohup rm -rf /tmp/x",
        ">/dev/null # quiet\nnohup rm -rf /tmp/x",
        "CI=1 # quiet\nnohup rm -rf /tmp/x",
        "# clean up\nnice rm -rf /tmp/x",
        "# <<EOF\nnohup rm -rf /tmp/x",
        ">/dev/null\n\n# a\n\nnohup rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    try std.testing.expectEqualStrings("MY_SECRET=1 rm -rf /tmp/x", analysis_command_tail(">/dev/null\nMY_SECRET=1 rm -rf /tmp/x"));
    const heredoc = ">/dev/null <<EOF\nnohup rm -rf /tmp/x\nEOF";
    try std.testing.expectEqualStrings(heredoc, analysis_command_tail(heredoc));
    try std.testing.expectEqualStrings("# rm -rf /tmp/x", analysis_command_tail(">/dev/null # rm -rf /tmp/x"));
}

test "the base command is read past the redirections before it and in its word" {
    for ([_][]const u8{
        ">/dev/null grep foo",
        "2>&1 </dev/null grep foo",
        "CI=1 grep>/dev/null foo",
        "CI=1>/dev/null grep foo",
    }) |command| {
        std.testing.expectEqualStrings("grep", base_command_token(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expect(base_command_token(">/dev/null") == null);
    try std.testing.expectEqualStrings("foo", base_command_token("> grep foo").?);
    try std.testing.expect(base_command_token("<<EOF grep foo") == null);
}

test "a command's next argument goes past redirections and keeps a process substitution in its word" {
    const Case = struct { command: []const u8, text: ?[]const u8 };
    for ([_]Case{
        .{ .command = "  rm -rf", .text = "rm" },
        .{ .command = "&>/dev/null rm", .text = "rm" },
        .{ .command = "> out 2>&1 <in rm", .text = "rm" },
        .{ .command = "\\\n>/dev/null\\\n rm", .text = "rm" },
        .{ .command = "-o>out x", .text = "-o" },
        .{ .command = "--prompt=<(echo hi) rm", .text = "--prompt=<(echo hi)" },
        .{ .command = "<(echo 1) rm", .text = "<(echo 1)" },
        .{ .command = "CI=a<(echo 1) rm", .text = "CI=a<(echo 1)" },
        .{ .command = "'a b' c", .text = "'a b'" },
        .{ .command = "> >(cat) rm", .text = "rm" },
        .{ .command = "&><(echo 1) rm", .text = "rm" },
        .{ .command = "10>out rm", .text = "10" },
        .{ .command = "&>/dev/null", .text = null },
        .{ .command = "# rm -rf /tmp/x", .text = null },
        .{ .command = ">/dev/null # rm", .text = null },
        .{ .command = "a#b", .text = "a#b" },
        .{ .command = "  ", .text = null },
        .{ .command = "; rm", .text = null },
        .{ .command = "\nrm", .text = null },
        .{ .command = "'rm", .text = null },
    }) |case| {
        const got: ?[]const u8 = if (nextCommandArgument(case.command, 0, .word)) |argument| argument.text else null;
        std.testing.expectEqualDeep(case.text, got) catch |err| {
            std.debug.print("command: {s}\n", .{case.command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("rm", nextCommandArgument("10>out rm", 0, .descriptor).?.text);
    const argument = nextCommandArgument("> out -o>x y", 0, .word).?;
    try std.testing.expectEqual(@as(usize, 6), argument.start);
    try std.testing.expectEqual(@as(usize, 10), argument.end);
}

test "an argument keeps the <, >, and &> in its pattern" {
    const Case = struct { command: []const u8, text: []const u8 };
    for ([_]Case{
        .{ .command = "@(a|b>out) foo", .text = "@(a|b>out)" },
        .{ .command = "@(a|b<in) foo", .text = "@(a|b<in)" },
        .{ .command = "@(a|b&>out) foo", .text = "@(a|b&>out)" },
        .{ .command = "@(a|b>out)>file foo", .text = "@(a|b>out)" },
        .{ .command = "-@(a>n) foo", .text = "-@(a>n)" },
        .{ .command = "x\\\n@(a|b>out) foo", .text = "x\\\n@(a|b>out)" },
    }) |case| {
        for ([_]RedirectDigits{ .word, .descriptor }) |digits| {
            for ([_][]const u8{ nextCommandArgument(case.command, 0, digits).?.text, nextArgument(case.command, 0, digits).?.text }) |text| {
                std.testing.expectEqualStrings(case.text, text) catch |err| {
                    std.debug.print("command: {s}\n", .{case.command});
                    return err;
                };
            }
        }
    }
}

test "a here-document opens outside comments, quotes, and substitutions" {
    try std.testing.expect(opensHereDocument("cat <<EOF\nhi\nEOF"));
    try std.testing.expect(opensHereDocument("# don't\ncat <<grep\nhello\ngrep"));
    try std.testing.expect(opensHereDocument("a#b <<EOF\nx\nEOF"));
    try std.testing.expect(!opensHereDocument("grep foo # <<bar"));
    try std.testing.expect(!opensHereDocument("echo '<<x' \"<<y\" $(( 1 << 2 ))"));
    try std.testing.expect(!opensHereDocument("cat <<< word"));
}

test "a command that opens a here-document has no terminal segment" {
    for ([_][]const u8{
        "cat <<grep\nhello\ngrep",
        "cat <<-grep\nhello\n\tgrep",
        "CI=1<<grep\nhello\ngrep",
        "ls; cat <<grep\nhello\ngrep",
    }) |command| {
        std.testing.expect(terminal_exit_segment(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("cat <<<word; grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo '<<x'; grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo a # <<x\ngrep foo").?);
}

test "timeout's and env's arguments end at a newline, so the tail is the command as written" {
    for ([_][]const u8{
        "timeout\n5 rm -rf /tmp/x",
        "env\nCI=1 rm -rf /tmp/x",
        "timeout # 5\n5 rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings(command, analysis_command_tail(command)) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("timeout \\\n5 rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("env \\\nCI=1 rm -rf /tmp/x"));
    const fd_redirect = "timeout 5>out rm -rf /tmp/x";
    try std.testing.expectEqualStrings(fd_redirect, analysis_command_tail(fd_redirect));
}

test "the tail starts on the next line when a wrapper's arguments end at a newline" {
    try std.testing.expectEqualStrings("MY_SECRET=1 rm -rf /tmp/x", analysis_command_tail("nice -n > out\nMY_SECRET=1 rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("env -u FOO; rm -rf /tmp/x", analysis_command_tail("stdbuf -o > out\nenv -u FOO; rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n 5 > out\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings("; rm -rf /tmp/x", analysis_command_tail("nice -n 5 > out; rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice > out rm -rf /tmp/x"));
}

test "nice's and stdbuf's arguments end where the command does" {
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n > out\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("stdbuf -o # -o\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n # c\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings("; rm -rf /tmp/x", analysis_command_tail("nice -n > out; rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("; rm -rf /tmp/x", analysis_command_tail("stdbuf -oL > out; rm -rf /tmp/x"));
    const heredoc = "stdbuf -oL << EOF\nrm -rf /tmp/x\nEOF";
    try std.testing.expectEqualStrings(heredoc, analysis_command_tail(heredoc));
    try std.testing.expectEqualStrings("-rf /tmp/x", analysis_command_tail("nice -n 2\\\n> out rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -\\\nn 5 rm -rf /tmp/x"));
}

test "a redirection still waits for its target after blanks" {
    for ([_][]const u8{
        "CI=a> ",
        "CI=a>& ",
        "CI=a<<- ",
        "CI=a>\t",
        "CI=a> #note\nrm -rf /tmp/x",
        "CI=a>& #note\nrm -rf /tmp/x",
        "CI=a<<- #note\nrm -rf /tmp/x",
        "CI=a<<- ; rm -rf /tmp/x",
        "CI=a<<- \nrm -rf /tmp/x",
        "CI=a> ; rm -rf /tmp/x",
        "CI=a> \nrm -rf /tmp/x",
        "CI=a> >out rm -rf /tmp/x",
        "CI=a> | rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
    }
    for ([_][]const u8{
        "diff a b <<- ; grep foo",
        "diff a b <<- # note\ngrep foo",
        "diff a b <<- ); grep foo",
        "grep foo <<- ",
        "diff a b > # note\ngrep foo",
        "diff a b > ; grep foo",
        "grep foo > ",
        "grep foo >\t",
        "diff a b > >out; grep foo",
    }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=a> out rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("-rf /tmp/x", analysis_command_tail("CI=a> rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("foo", base_command_token("CI=a> grep foo").?);
    try std.testing.expectEqualStrings("grep foo > out", terminal_exit_segment("diff a b; grep foo > out").?);
}

test "the tail after a skipped word with a substitution starts at its operator" {
    for ([_][2][]const u8{
        .{ "CI=$(echo a);rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "CI=$(echo a); rm -rf /tmp/x", "; rm -rf /tmp/x" },
        .{ "CI=${X:-a}&&rm -rf /tmp/x", "&&rm -rf /tmp/x" },
        .{ "CI=`echo a`|rm -rf /tmp/x", "|rm -rf /tmp/x" },
        .{ "CI=a>out; rm -rf /tmp/x", "; rm -rf /tmp/x" },
        .{ "env CI=$(echo a); rm -rf /tmp/x", "; rm -rf /tmp/x" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], analysis_command_tail(case[0]));
    }
}

test "nice and stdbuf arguments are read as shell words" {
    for ([_][]const u8{ "nice -n '5 6';rm -rf /tmp/x", "nice -5' ';rm -rf /tmp/x", "stdbuf -o'L ';rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqualStrings(";rm -rf /tmp/x", analysis_command_tail(command));
    }
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n 5 rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("stdbuf -oL -eL rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("nice -n '5 rm -rf /tmp/x", analysis_command_tail("nice -n '5 rm -rf /tmp/x"));
}

const fuzz_fragments = [_][]const u8{
    " ",    "\t",   "\n",   "ls",    "rm",   "grep",   "git",  "find",
    "-rf",  "x",    "[",    "CI=",   "CI=1", "TERM=",  "FOO=", "env",
    "nice", "-n",   "5",    "-5",    "time", "stdbuf", "-oL",  "timeout",
    "10s",  "sudo", "bash", "nohup", "'",    "\"",     "\\",   "\\ ",
    "|",    "&&",   "&",    ";",     ">",    "=",      "-",    "\u{e9}",
    "$(",   ")",    "${",   "}",     "`",    "$'",     "#",    "\r",
    "\\\n", ">|",   ">&",   "<",     "<<-",  "&>",     "2>",   "<<",
    "<<<",  "<(",   ">(",   "10>",   "(",    "@(",
};

fn writeFuzzCommand(smith: *std.testing.Smith, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (0..smith.valueRangeAtMost(u8, 0, 16)) |_| {
        if (smith.boolWeighted(7, 1)) {
            try out.writeAll(fuzz_fragments[smith.index(fuzz_fragments.len)]);
            continue;
        }
        var raw: [4]u8 = undefined;
        try out.writeAll(raw[0..smith.slice(&raw)]);
    }
}

fn isWithin(outer: []const u8, inner: []const u8) bool {
    const start = @intFromPtr(inner.ptr);
    return start >= @intFromPtr(outer.ptr) and start + inner.len <= @intFromPtr(outer.ptr) + outer.len;
}

fn fuzzClassification(_: void, smith: *std.testing.Smith) !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeFuzzCommand(smith, &writer) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    const command = writer.buffered();

    if (opensHereDocument(command)) try std.testing.expect(std.mem.count(u8, command, "<") >= 2);

    for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
        try std.testing.expect(isWithin(command, tail));
        try std.testing.expectEqual(@intFromPtr(command.ptr) + command.len, @intFromPtr(tail.ptr) + tail.len);
    }
    if (word_end(command, 0)) |end| try std.testing.expectEqual(@as(?usize, end), commandWordEnd(command, 0));
    for ([_]RedirectDigits{ .word, .descriptor }) |digits| {
        var cursor: usize = 0;
        while (nextCommandArgument(command, cursor, digits)) |argument| {
            try std.testing.expect(argument.start >= cursor and argument.end > argument.start and argument.end <= command.len);
            try std.testing.expect(argument.text.len > 0 and isWithin(command[argument.start..argument.end], argument.text));
            try std.testing.expectEqual(@as(?usize, argument.text.len), commandWordEnd(argument.text, 0));
            cursor = argument.end;
        }
    }
    if (terminal_exit_segment(command)) |segment| {
        try std.testing.expect(isWithin(command, segment) and segment.len > 0);
        try std.testing.expectEqualStrings(lex.trimCommand(segment), segment);
        try std.testing.expect(!opensHereDocument(command));
    }

    const base = base_command_token(command) orelse return;
    try std.testing.expect(isWithin(command, base));
    try std.testing.expect(std.mem.findAny(u8, base, whitespace) == null);
    if (std.mem.findAny(u8, command, "$`") != null) return;
    var argv = lex.tokenize_argv(std.testing.allocator, command) catch return;
    defer argv.deinit(std.testing.allocator);
    for (argv.tokens) |token| {
        if (!token.quoted and std.mem.findNone(u8, token.raw, "&|;<>(){}") == null) return;
    }
    for (argv.tokens) |token| {
        if (is_env_assignment(token.value)) continue;
        try std.testing.expectEqualStrings(token.value, base);
        return;
    }
    return error.TestBaseCommandMissing;
}

test "classifying generated commands stays inside the command and agrees with the lexer" {
    try std.testing.fuzz({}, fuzzClassification, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").command_classification.*),
    });
}
