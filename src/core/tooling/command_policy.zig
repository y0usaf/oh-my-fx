const std = @import("std");
const command_classification = @import("../shell_command/command_classification.zig");
const command_lex = @import("../shell_command/command_lex.zig");

const DestructiveEffect = enum {
    discard_version_control_state,
    remove_files,
};

fn destructive_effect_for(command: []const u8) ?DestructiveEffect {
    var buffer: [max_joined_command_bytes]u8 = undefined;
    for (analysisTails(joinLineContinuations(command, &buffer))) |analysis| {
        if (destructive_effect_in_analysis(analysis)) |effect| return effect;
    }
    return null;
}

fn analysisTails(command: []const u8) [2][]const u8 {
    return .{ command_classification.analysis_command_tail(command), command_classification.bashAnalysisCommandTail(command) };
}

pub fn command_risk_note_for(command: []const u8) ?[]const u8 {
    const risk = destructive_effect_for(command) orelse return null;
    return risk_note_for(risk);
}

pub fn command_safer_alternative_for(written: []const u8) ?[]const u8 {
    var buffer: [max_joined_command_bytes]u8 = undefined;
    const command = joinLineContinuations(written, &buffer);
    const tails = analysisTails(command);
    for (tails) |tail| {
        if (destructive_effect_in_analysis(tail)) |risk| return safer_alternative_for_risk(risk);
    }

    if (has_shell_boundary(command)) return null;
    const analysis = tails[0];
    const base = command_classification.base_command_token(analysis) orelse return null;
    if (std.mem.eql(u8, base, "cat") or std.mem.eql(u8, base, "less") or std.mem.eql(u8, base, "more")) {
        return "safer: use read_file for file inspection";
    }
    if (std.mem.eql(u8, base, "ls")) {
        return "safer: use glob_files for discovery";
    }
    if (is_pattern_matcher(base)) {
        return "safer: use grep_files for exact local search";
    }
    if (std.mem.eql(u8, base, "find")) {
        return "safer: use glob_files for discovery";
    }
    return null;
}

fn risk_note_for(risk: DestructiveEffect) []const u8 {
    return switch (risk) {
        .discard_version_control_state => "note: command may discard version-control state",
        .remove_files => "note: command may remove files forcefully",
    };
}

fn safer_alternative_for_risk(risk: DestructiveEffect) []const u8 {
    return switch (risk) {
        .discard_version_control_state => "safer: inspect git status first and revert only the intended files",
        .remove_files => "safer: inspect targets first",
    };
}

const max_joined_command_bytes = 64 * 1024;

fn joinLineContinuations(command: []const u8, buffer: []u8) []const u8 {
    if (std.mem.find(u8, command, "\\\n") == null or command.len > buffer.len) return command;

    var len: usize = 0;
    var quote: enum { none, single, double } = .none;
    var in_comment = false;
    var word_start = true;
    var parens: u64 = 0;
    var depth: usize = 0;
    var pattern_depth: usize = 0;
    var after_angle = false;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = command[i];
        const follows_angle = after_angle;
        after_angle = false;
        if (in_comment) {
            in_comment = ch != '\n';
            word_start = !in_comment;
            if (!in_comment) line_start = i;
        } else if (quote == .single) {
            if (ch == '\'') quote = .none;
        } else if (ch == '\\' and i + 1 < command.len) {
            i += 1;
            if (command[i] == '\n') {
                after_angle = follows_angle;
                continue;
            }
            buffer[len] = ch;
            buffer[len + 1] = command[i];
            len += 2;
            word_start = false;
            continue;
        } else if (ch == '$' or ch == '`') {
            return command;
        } else if (quote == .double) {
            if (ch == '"') quote = .none;
        } else if (pattern_depth > 0) {
            switch (ch) {
                '(' => pattern_depth += 1,
                ')' => pattern_depth -= 1,
                '\'' => quote = .single,
                '"' => quote = .double,
                else => {},
            }
            word_start = false;
        } else if (ch == '(' and !word_start and command_lex.opensPatternAfterWordAt(command[line_start..], i - line_start)) {
            pattern_depth = 1;
            word_start = false;
        } else {
            if (ch == '<' and command_lex.byteAfterContinuations(command, i + 1) == '<') return command;
            in_comment = ch == '#' and word_start;
            if (ch == '\'') quote = .single;
            if (ch == '"') quote = .double;
            word_start = std.mem.findScalar(u8, command_lex.word_delimiters, ch) != null;
            switch (ch) {
                '(' => {
                    if (depth == @bitSizeOf(u64)) return command;
                    parens = parens << 1 | @intFromBool(follows_angle);
                    depth += 1;
                },
                ')' => if (depth > 0) {
                    if (parens & 1 == 1) word_start = false;
                    parens >>= 1;
                    depth -= 1;
                },
                '<', '>' => after_angle = true,
                else => {},
            }
        }
        buffer[len] = ch;
        len += 1;
    }
    return buffer[0..len];
}

fn destructive_effect_in_analysis(command: []const u8) ?DestructiveEffect {
    var effect: ?DestructiveEffect = null;
    var in_single = false;
    var in_double = false;
    var escaped = false;
    var in_comment = false;
    var word_active = false;
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = command[i];
        if (in_comment) {
            if (ch != '\n') continue;
            in_comment = false;
            word_active = false;
            segment_start = i + 1;
            continue;
        }
        if (escaped) {
            escaped = false;
            if (ch != '\n') word_active = true;
            continue;
        }
        if (ch == '\\' and !in_single) {
            escaped = true;
            continue;
        }
        if (ch == '\'' and !in_double) {
            in_single = !in_single;
            word_active = true;
            continue;
        }
        if (ch == '"' and !in_single) {
            in_double = !in_double;
            word_active = true;
            continue;
        }
        if (!in_single and (ch == '$' or ch == '`')) return null;
        if (in_single or in_double) continue;
        if (ch == '#' and !word_active) {
            if (effect == null) {
                effect = warning_at_command_position(command[segment_start..i]);
            }
            in_comment = true;
            continue;
        }
        if (ch == ' ' or ch == '\t') {
            word_active = false;
            continue;
        }
        if (ch == '<' or ch == '>' or ch == '(' or ch == ')' or
            ch == '{' or ch == '}') return null;

        const boundary_start = i;
        const boundary_end = switch (ch) {
            ';', '\n', '&' => blk: {
                if (ch == '&' and i + 1 < command.len and command[i + 1] == '&') {
                    i += 1;
                    break :blk i + 1;
                }
                break :blk i + 1;
            },
            '|' => blk: {
                if (i + 1 < command.len and command[i + 1] == '|') {
                    i += 1;
                    break :blk i + 1;
                }
                break :blk i + 1;
            },
            else => {
                word_active = true;
                continue;
            },
        };
        if (effect == null) {
            effect = warning_at_command_position(command[segment_start..boundary_start]);
        }
        word_active = false;
        segment_start = boundary_end;
    }
    if (in_single or in_double or escaped) return null;
    if (!in_comment and effect == null) {
        effect = warning_at_command_position(command[segment_start..]);
    }
    return effect;
}

fn warning_at_command_position(command: []const u8) ?DestructiveEffect {
    return switch (readCommandPosition(command, .word)) {
        .effect => |effect| effect,
        .su_script => |script| warning_in_su_script(script),
    };
}

const CommandPosition = union(enum) { effect: ?DestructiveEffect, su_script: SuScript };

fn readCommandPosition(command: []const u8, digits: command_classification.RedirectDigits) CommandPosition {
    var current = command;
    while (true) {
        var first = command_classification.nextCommandArgument(current, 0, digits) orelse return .{ .effect = null };
        while (command_classification.startsAssignment(first.text)) {
            first = command_classification.nextCommandArgument(current, first.end, digits) orelse return .{ .effect = null };
        }
        var name_buffer: [max_joined_word_bytes]u8 = undefined;
        const name = command_classification.joinedWord(first.text, &name_buffer);

        if (std.mem.eql(u8, name, "su")) {
            return if (su_command_tail(current, first.end, digits)) |script| .{ .su_script = script } else .{ .effect = null };
        }
        if (privileged_command_tail(current, name, first.end, digits)) |tail| {
            current = tail;
            continue;
        }

        const rest = current[first.end..];
        return .{ .effect = git_destructive_effect(name, rest, digits) orelse file_removal_effect(name, rest, digits) };
    }
}

const max_joined_word_bytes = 256;

fn privileged_command_tail(command: []const u8, name: []const u8, end: usize, digits: command_classification.RedirectDigits) ?[]const u8 {
    if (std.mem.eql(u8, name, "sudo") or std.mem.eql(u8, name, "doas")) {
        return sudo_like_command_tail(command, end, digits);
    }
    return null;
}

fn warning_in_su_script(outer: SuScript) ?DestructiveEffect {
    return warningInSuScriptAs(outer, .word) orelse warningInSuScriptAs(outer, .descriptor);
}

noinline fn warningInSuScriptAs(outer: SuScript, digits: command_classification.RedirectDigits) ?DestructiveEffect {
    var buffers: [2][max_joined_command_bytes]u8 = undefined;
    var script = outer;
    var free: usize = 0;
    while (true) {
        const text = if (suScriptText(script, &buffers[free])) |copy| blk: {
            const joined = joinLineContinuations(copy, &buffers[1 - free]);
            if (joined.ptr == copy.ptr) free = 1 - free;
            break :blk joined;
        } else script.text;
        var lines = text;
        const first = while (true) {
            const command = firstCommand(lines) orelse return null;
            if (command_classification.opensHereDocument(command)) return null;
            if (hasProgram(command, digits)) break command;
            lines = lines[lineAfter(lines, command) orelse return null ..];
        };
        switch (readCommandPosition(first, digits)) {
            .effect => |effect| return effect,
            .su_script => |next| script = next,
        }
    }
}

fn firstCommand(script: []const u8) ?[]const u8 {
    const start = firstCommandStart(script);
    var at = start;
    while (at < script.len) {
        const joined = command_lex.skipLineContinuations(script, at);
        if (joined != at) {
            at = joined;
            continue;
        }
        switch (script[at]) {
            ' ', '\t' => {
                at += 1;
                continue;
            },
            '\n', '#' => return script[start..at],
            else => {},
        }
        const end = command_classification.commandWordEnd(script, at) orelse return null;
        if (end == at) return script[start..at];
        at = end;
    }
    return script[start..];
}

fn hasProgram(command: []const u8, digits: command_classification.RedirectDigits) bool {
    var at: usize = 0;
    while (command_classification.nextCommandArgument(command, at, digits)) |word| {
        if (!command_classification.startsAssignment(word.text)) return true;
        at = word.end;
    }
    return false;
}

fn lineAfter(script: []const u8, command: []const u8) ?usize {
    const end = @intFromPtr(command.ptr) - @intFromPtr(script.ptr) + command.len;
    if (end >= script.len) return null;
    const newline = switch (script[end]) {
        '\n' => end,
        '#' => std.mem.findScalarPos(u8, script, end, '\n') orelse return null,
        else => return null,
    };
    return newline + 1;
}

fn firstCommandStart(script: []const u8) usize {
    var at: usize = 0;
    while (at < script.len) {
        const joined = command_lex.skipLineContinuations(script, at);
        if (joined != at) {
            at = joined;
            continue;
        }
        switch (script[at]) {
            ' ', '\t', '\n' => at += 1,
            '#' => at = std.mem.findScalarPos(u8, script, at, '\n') orelse script.len,
            else => return at,
        }
    }
    return at;
}

fn suScriptText(script: SuScript, buffer: []u8) ?[]const u8 {
    const text = script.text;
    if (text.len > buffer.len) return null;
    if (!script.double_quoted) {
        @memcpy(buffer[0..text.len], text);
        return buffer[0..text.len];
    }
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            const next = text[i + 1];
            if (next == '\n') {
                i += 1;
                continue;
            }
            if (std.mem.findScalar(u8, "$`\"\\", next) != null) {
                buffer[len] = next;
                len += 1;
                i += 1;
                continue;
            }
        }
        buffer[len] = text[i];
        len += 1;
    }
    return buffer[0..len];
}

const SuScript = struct { text: []const u8, double_quoted: bool = false };

fn sudo_like_command_tail(command: []const u8, start: usize, digits: command_classification.RedirectDigits) ?[]const u8 {
    var cursor = start;
    while (command_classification.nextCommandArgument(command, cursor, digits)) |token| {
        var buffer: [max_joined_word_bytes]u8 = undefined;
        const text = command_classification.joinedWord(token.text, &buffer);
        if (std.mem.eql(u8, text, "--")) {
            const next = command_classification.nextCommandArgument(command, token.end, digits) orelse return null;
            return command[next.start..];
        }
        if (command_classification.startsAssignment(token.text)) {
            cursor = token.end;
            continue;
        }
        if (std.mem.startsWith(u8, text, "-")) {
            if (privilege_option_takes_value(text)) {
                const value = command_classification.nextCommandArgument(command, token.end, digits) orelse return null;
                cursor = value.end;
            } else {
                cursor = token.end;
            }
            continue;
        }
        return command[token.start..];
    }
    return null;
}

fn privilege_option_takes_value(option: []const u8) bool {
    return std.mem.eql(u8, option, "-u") or
        std.mem.eql(u8, option, "-g") or
        std.mem.eql(u8, option, "-h") or
        std.mem.eql(u8, option, "-p") or
        std.mem.eql(u8, option, "-C") or
        std.mem.eql(u8, option, "-T") or
        std.mem.eql(u8, option, "-U") or
        std.mem.eql(u8, option, "--user") or
        std.mem.eql(u8, option, "--group") or
        std.mem.eql(u8, option, "--host") or
        std.mem.eql(u8, option, "--prompt") or
        std.mem.eql(u8, option, "--close-from") or
        std.mem.eql(u8, option, "--command-timeout") or
        std.mem.eql(u8, option, "--other-user");
}

fn su_command_tail(command: []const u8, start: usize, digits: command_classification.RedirectDigits) ?SuScript {
    var cursor = start;
    while (command_classification.nextCommandArgument(command, cursor, digits)) |token| {
        var buffer: [max_joined_word_bytes]u8 = undefined;
        if (std.mem.eql(u8, command_classification.joinedWord(token.text, &buffer), "-c")) {
            return parse_su_command_argument(command, token.end, digits);
        }
        cursor = token.end;
    }
    return null;
}

fn parse_su_command_argument(command: []const u8, start: usize, digits: command_classification.RedirectDigits) ?SuScript {
    const word = (command_classification.nextCommandArgument(command, start, digits) orelse return null).text;

    const quote = word[0];
    if (quote == '\'' or quote == '"') {
        const payload_start = 1;
        var escaped = false;
        var i: usize = payload_start;
        while (i < word.len) : (i += 1) {
            const ch = word[i];
            if (escaped) {
                escaped = false;
                continue;
            }
            if (quote == '"' and ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == quote) return .{ .text = word[payload_start..i], .double_quoted = quote == '"' };
        }
        return null;
    }
    return .{ .text = word };
}

fn git_destructive_effect(command_name: []const u8, rest: []const u8, digits: command_classification.RedirectDigits) ?DestructiveEffect {
    if (!std.mem.eql(u8, std.Io.Dir.path.basename(command_name), "git")) return null;

    const sub = git_subcommand(rest, digits) orelse return null;
    var sub_buffer: [max_joined_word_bytes]u8 = undefined;
    const sub_name = command_classification.joinedWord(sub.text, &sub_buffer);
    const args = git_effect_args(sub_name, rest[sub.end..], digits);

    if (!args.supported or args.help_or_version) return null;
    if (std.mem.eql(u8, sub_name, "reset") and args.hard_reset) {
        return .discard_version_control_state;
    }
    if (std.mem.eql(u8, sub_name, "clean") and !args.dry_run) {
        return .remove_files;
    }
    if (std.mem.eql(u8, sub_name, "rm") and
        !args.dry_run and
        args.has_operand)
    {
        return .remove_files;
    }
    return null;
}

const GitEffectArgs = struct {
    supported: bool = true,
    dry_run: bool = false,
    help_or_version: bool = false,
    hard_reset: bool = false,
    has_operand: bool = false,
};

fn git_effect_args(subcommand: []const u8, rest: []const u8, digits: command_classification.RedirectDigits) GitEffectArgs {
    var args: GitEffectArgs = .{};
    var options = true;
    var offset: usize = 0;
    while (command_classification.nextCommandArgument(rest, offset, digits)) |token| {
        offset = token.end;
        var buffer: [max_joined_word_bytes]u8 = undefined;
        const text = command_classification.joinedWord(token.text, &buffer);
        if (options and std.mem.eql(u8, text, "--")) {
            options = false;
            continue;
        }
        if (!options) {
            args.has_operand = true;
            continue;
        }
        if (std.mem.eql(u8, subcommand, "clean")) {
            if (clean_exclude_short_index(text)) |exclude_index| {
                if (std.mem.findScalar(u8, text[1..exclude_index], 'n') != null) {
                    args.dry_run = true;
                }
                if (std.mem.findScalar(u8, text[1..exclude_index], 'h') != null) {
                    args.help_or_version = true;
                }
                if (exclude_index + 1 == text.len) {
                    const pattern = command_classification.nextCommandArgument(rest, offset, digits) orelse {
                        args.supported = false;
                        break;
                    };
                    offset = pattern.end;
                }
                continue;
            }
            if (std.mem.eql(u8, text, "--exclude")) {
                const pattern = command_classification.nextCommandArgument(rest, offset, digits) orelse {
                    args.supported = false;
                    break;
                };
                offset = pattern.end;
                continue;
            }
            if (std.mem.startsWith(u8, text, "--exclude=")) {
                if (text.len == "--exclude=".len) args.supported = false;
                continue;
            }
        }
        if (std.mem.eql(u8, text, "--help") or
            std.mem.eql(u8, text, "--version") or
            std.mem.eql(u8, text, "-h") or
            short_option_contains(text, 'h')) args.help_or_version = true;
        if (std.mem.eql(u8, text, "--hard")) args.hard_reset = true;
        if (std.mem.eql(u8, text, "--dry-run") or
            std.mem.eql(u8, text, "-n") or
            short_option_contains(text, 'n')) args.dry_run = true;
        if (std.mem.eql(u8, text, "--pathspec-from-file") and
            !std.mem.eql(u8, subcommand, "clean"))
        {
            const path = command_classification.nextCommandArgument(rest, offset, digits) orelse break;
            args.has_operand = true;
            offset = path.end;
            continue;
        }
        if (!std.mem.eql(u8, subcommand, "clean") and
            std.mem.startsWith(u8, text, "--pathspec-from-file=") and
            text.len > "--pathspec-from-file=".len)
        {
            args.has_operand = true;
            continue;
        }
        if (!std.mem.startsWith(u8, text, "-")) args.has_operand = true;
    }
    return args;
}

fn clean_exclude_short_index(option: []const u8) ?usize {
    if (option.len < 2 or option[0] != '-' or option[1] == '-') return null;
    const relative = std.mem.findScalar(u8, option[1..], 'e') orelse return null;
    return relative + 1;
}

fn short_option_contains(option: []const u8, needle: u8) bool {
    return option.len > 2 and
        option[0] == '-' and
        option[1] != '-' and
        std.mem.findScalar(u8, option[1..], needle) != null;
}

fn git_subcommand(rest: []const u8, digits: command_classification.RedirectDigits) ?command_classification.Token {
    var offset: usize = 0;
    while (command_classification.nextCommandArgument(rest, offset, digits)) |token| {
        var buffer: [max_joined_word_bytes]u8 = undefined;
        const text = command_classification.joinedWord(token.text, &buffer);
        if (std.mem.eql(u8, text, "--")) {
            return command_classification.nextCommandArgument(rest, token.end, digits);
        }
        if (!std.mem.startsWith(u8, text, "-")) return token;
        if (git_global_option_takes_value(text)) {
            const value = command_classification.nextCommandArgument(rest, token.end, digits) orelse return null;
            offset = value.end;
            continue;
        }
        if (git_global_option_has_inline_value(text) or
            git_global_flag(text))
        {
            offset = token.end;
            continue;
        }
        return null;
    }
    return null;
}

fn git_global_option_takes_value(option: []const u8) bool {
    return std.mem.eql(u8, option, "-C") or
        std.mem.eql(u8, option, "-c") or
        std.mem.eql(u8, option, "--git-dir") or
        std.mem.eql(u8, option, "--work-tree") or
        std.mem.eql(u8, option, "--namespace") or
        std.mem.eql(u8, option, "--config-env");
}

fn git_global_option_has_inline_value(option: []const u8) bool {
    if (std.mem.startsWith(u8, option, "-C") and option.len > 2) return true;
    if (std.mem.startsWith(u8, option, "-c") and option.len > 2) return true;
    for ([_][]const u8{
        "--git-dir=",
        "--work-tree=",
        "--namespace=",
        "--config-env=",
    }) |prefix| {
        if (std.mem.startsWith(u8, option, prefix) and option.len > prefix.len) {
            return true;
        }
    }
    return false;
}

fn git_global_flag(option: []const u8) bool {
    return std.mem.eql(u8, option, "--bare") or
        std.mem.eql(u8, option, "--no-replace-objects") or
        std.mem.eql(u8, option, "--literal-pathspecs") or
        std.mem.eql(u8, option, "--glob-pathspecs") or
        std.mem.eql(u8, option, "--noglob-pathspecs") or
        std.mem.eql(u8, option, "--icase-pathspecs") or
        std.mem.eql(u8, option, "--no-optional-locks") or
        std.mem.eql(u8, option, "--no-pager") or
        std.mem.eql(u8, option, "--paginate") or
        std.mem.eql(u8, option, "-p") or
        std.mem.eql(u8, option, "-P");
}

fn file_removal_effect(command_name: []const u8, rest: []const u8, digits: command_classification.RedirectDigits) ?DestructiveEffect {
    const executable = std.Io.Dir.path.basename(command_name);
    if (!(std.mem.eql(u8, executable, "rm") or
        std.mem.eql(u8, executable, "rmdir") or
        std.mem.eql(u8, executable, "unlink") or
        std.mem.eql(u8, executable, "shred"))) return null;
    return if (removal_has_operand(executable, rest, digits)) .remove_files else null;
}

fn removal_has_operand(executable: []const u8, rest: []const u8, digits: command_classification.RedirectDigits) bool {
    var offset: usize = 0;
    while (command_classification.nextCommandArgument(rest, offset, digits)) |token| {
        offset = token.end;
        var buffer: [max_joined_word_bytes]u8 = undefined;
        const text = command_classification.joinedWord(token.text, &buffer);
        if (std.mem.eql(u8, text, "--help") or
            std.mem.eql(u8, text, "--version")) return false;
        if (std.mem.eql(u8, text, "--")) {
            return command_classification.nextCommandArgument(rest, offset, digits) != null;
        }
        if (std.mem.eql(u8, executable, "shred") and
            shred_option_takes_value(text))
        {
            const value = command_classification.nextCommandArgument(rest, offset, digits) orelse return false;
            offset = value.end;
            continue;
        }
        if (std.mem.eql(u8, text, "-") or
            !std.mem.startsWith(u8, text, "-")) return true;
    }
    return false;
}

fn shred_option_takes_value(option: []const u8) bool {
    return std.mem.eql(u8, option, "-n") or
        std.mem.eql(u8, option, "-s") or
        std.mem.eql(u8, option, "--iterations") or
        std.mem.eql(u8, option, "--size") or
        std.mem.eql(u8, option, "--random-source");
}

fn is_pattern_matcher(command: []const u8) bool {
    return std.mem.eql(u8, command, "grep") or
        std.mem.eql(u8, command, "egrep") or
        std.mem.eql(u8, command, "fgrep") or
        std.mem.eql(u8, command, "rg") or
        std.mem.eql(u8, command, "ag");
}

fn has_shell_boundary(command: []const u8) bool {
    return std.mem.findScalar(u8, command, ';') != null or
        std.mem.findScalar(u8, command, '&') != null or
        std.mem.findScalar(u8, command, '|') != null or
        std.mem.findScalar(u8, command, '<') != null or
        std.mem.findScalar(u8, command, '>') != null or
        std.mem.findScalar(u8, command, '$') != null or
        std.mem.findScalar(u8, command, '`') != null or
        std.mem.findScalar(u8, command, '\n') != null;
}

const SmallStackNotes = struct {
    commands: []const []const u8,
    notes: [8]?[]const u8 = @splat(null),
    safer: [8]?[]const u8 = @splat(null),

    fn run(self: *SmallStackNotes) void {
        for (self.commands, 0..) |command, i| {
            self.notes[i] = command_risk_note_for(command);
            self.safer[i] = command_safer_alternative_for(command);
        }
    }
};
